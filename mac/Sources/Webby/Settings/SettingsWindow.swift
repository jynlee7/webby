import AppKit
import SwiftUI
import WebbyCore

enum CartesiaSettingsText {
    static let saveKey = "Save & Validate"
    static let sendKeyterms = "Send keyterms"
    static let reviewConsent = "Review consent"

    static func saveKeyTitle(isValidating: Bool) -> String {
        isValidating ? "Validating…" : saveKey
    }

    static func consentStatus(accepted: Bool) -> String {
        accepted ? "Consent accepted" : "Consent not accepted"
    }
}

/// The Settings window: a toolbar of panes. Step 3b has General; later steps add theirs
/// as further tab items.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Called when the window closes, so the app the user came from can take focus back.
    var onClose: (@MainActor () -> Void)?
    /// Called with the rules in force after they change, so caches can refresh.
    var onQueryRulesChange: (@MainActor ([QueryRule]) -> Void)?

    private let settings: SettingsStore
    private let hotkeys: Hotkeys
    private let permission: AccessibilityPermission
    private let general: GeneralSettingsModel
    private let chrome: ChromeSettingsModel
    private let notes: NotesController
    private let skins: SkinStore
    private let queryRules = QueryRulesSettingsModel()
    private let agent = AgentSettingsModel()
    private let voice: VoiceSettingsModel
    private let consent: CartesiaConsentModel
    private let presentConsent: @MainActor () -> Void
    private let credentials: KeychainCredentialStore
    private var keyMonitor: Any?
    /// True while the recorder is for the agent shortcut rather than New Note.
    private var recordingAgent = false

    init(
        settings: SettingsStore,
        notes: NotesController,
        skins: SkinStore,
        importSkin: @escaping @MainActor () -> Void,
        hotkeys: Hotkeys,
        permission: AccessibilityPermission,
        chrome: ChromeSettingsModel,
        storedShortcutProblem: String?,
        voice: VoiceSettingsModel,
        consent: CartesiaConsentModel,
        presentConsent: @escaping @MainActor () -> Void = {},
        credentials: KeychainCredentialStore = KeychainCredentialStore()
    ) {
        self.settings = settings
        self.chrome = chrome
        self.voice = voice
        self.consent = consent
        self.presentConsent = presentConsent
        self.credentials = credentials
        self.notes = notes
        self.skins = skins
        self.hotkeys = hotkeys
        self.permission = permission
        general = GeneralSettingsModel(
            shortcut: Self.shortcut(from: settings.settings),
            storedShortcutProblem: storedShortcutProblem
        )

        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let hosting = NSHostingController(rootView: GeneralSettingsView(model: general))
        hosting.sizingOptions = [.preferredContentSize]
        let item = NSTabViewItem(viewController: hosting)
        item.label = "General"
        item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        tabs.addTabViewItem(item)

        let appearance = NSHostingController(rootView: AppearanceSettingsView(store: skins, importSkin: importSkin))
        appearance.sizingOptions = [.preferredContentSize]
        let appearanceItem = NSTabViewItem(viewController: appearance)
        appearanceItem.label = "Appearance"
        appearanceItem.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        tabs.addTabViewItem(appearanceItem)

        let queryHosting = NSHostingController(rootView: QueryRulesSettingsView(model: queryRules))
        queryHosting.sizingOptions = [.preferredContentSize]
        let queryItem = NSTabViewItem(viewController: queryHosting)
        queryItem.label = "Pages"
        queryItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        tabs.addTabViewItem(queryItem)

        let chromeHosting = NSHostingController(rootView: ChromeSettingsView(model: chrome))
        chromeHosting.sizingOptions = [.preferredContentSize]
        let chromeItem = NSTabViewItem(viewController: chromeHosting)
        chromeItem.label = "Chrome"
        chromeItem.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
        tabs.addTabViewItem(chromeItem)

        let agentHosting = NSHostingController(rootView: AgentSettingsView(
            model: agent,
            voice: voice,
            consent: consent,
            presentConsent: presentConsent
        ))
        agentHosting.sizingOptions = [.preferredContentSize]
        let agentItem = NSTabViewItem(viewController: agentHosting)
        agentItem.label = "Voice & AI"
        agentItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        tabs.addTabViewItem(agentItem)

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: window)
        window.delegate = self
        window.center()

        general.startRecording = { [weak self] in self?.startRecording() }
        general.stopRecording = { [weak self] in self?.stopRecording() }
        general.resetShortcut = { [weak self] in self?.save(.defaultNewNote) }
        general.allowAccessibility = { [weak self] in self?.permission.requestAccess() }
        general.openAccessibilitySettings = { [weak self] in self?.permission.openSystemSettings() }
        permission.onChange { [weak self] in self?.refresh() }
        agent.saveKey = { [weak self] in self?.saveKey() }
        agent.removeKey = { [weak self] in self?.removeKey() }
        agent.saveModel = { [weak self] in self?.saveModel() }
        agent.useDefaultModel = { [weak self] in
            self?.agent.modelDraft = ""
            self?.saveModel()
        }
        agent.modelDraft = settings.settings.agentModel
        agent.shortcut = Self.agentShortcut(from: settings.settings)
        agent.startRecording = { [weak self] in self?.startRecording(agent: true) }
        agent.stopRecording = { [weak self] in self?.stopRecording() }
        agent.resetShortcut = { [weak self] in self?.saveAgent(.defaultAgent) }
        refreshKey()
        queryRules.add = { [weak self] in self?.addQueryRule() }
        queryRules.remove = { [weak self] row in self?.removeQueryRule(row) }
        queryRules.convert = { [weak self] row in self?.convertQueryRule(row) }
        chrome.copyPath = { [weak self] in
            guard let folder = self?.chrome.extensionFolder else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(folder.path, forType: .string)
        }
        chrome.revealFolder = { [weak self] in
            guard let folder = self?.chrome.extensionFolder else { return }
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
        // The window lives as long as the app, so the observer is never removed.
        notes.addLibraryObserver { [weak self] in self?.refreshQueryRules() }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The New Note shortcut stored in settings, or the default when the stored text
    /// isn't a usable global shortcut.
    static func shortcut(from settings: WebbyCore.Settings) -> KeyCombo {
        guard let combo = KeyCombo(settings.newNoteHotkey), combo.isUsableGlobally else { return .defaultNewNote }
        return combo
    }

    /// The agent shortcut stored in settings, or ⌃⌥A when the stored text isn't usable.
    static func agentShortcut(from settings: WebbyCore.Settings) -> KeyCombo {
        guard let combo = KeyCombo(settings.agentHotkey), combo.isUsableGlobally else { return .defaultAgent }
        return combo
    }

    func present() {
        refresh()
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Re-reads the hotkey, permission and storage state.
    func refresh() {
        let status = hotkeys.newNoteStatus
        if status != .paused {
            general.hotkeyMessage = status.message
            general.hotkeyFailed = status.isFailure
        }
        let agentStatus = hotkeys.agentStatus
        if agentStatus != .paused {
            agent.hotkeyMessage = agentStatus.agentMessage
            agent.hotkeyFailed = agentStatus.isFailure
        }
        general.accessibilityTrusted = permission.isTrusted
        if case .readOnly(let problem) = settings.mode {
            general.storageProblem = SettingsError.readOnly(problem).localizedDescription
        } else {
            general.storageProblem = nil
        }
        queryRules.storageProblem = general.storageProblem
        refreshQueryRules()
        chrome.refresh()
        voice.refresh()
        consent.refresh()
    }

    // MARK: AI

    private func refreshKey() {
        do {
            agent.hasKey = try credentials.storedValue(for: .anthropicAPIKey) != nil
        } catch {
            agent.hasKey = false
            agent.keyMessage = "Webby couldn't read the Keychain. The agent is unavailable until it can."
        }
    }

    private func saveKey() {
        do {
            try credentials.save(agent.keyDraft, for: .anthropicAPIKey)
            agent.keyDraft = ""
            agent.keyMessage = "Saved in your Keychain."
            agent.keyFailed = false
        } catch {
            agent.keyMessage = "The key wasn't saved. Paste the whole key, with no spaces inside."
            agent.keyFailed = true
        }
        refreshKey()
    }

    private func removeKey() {
        do {
            try credentials.remove(.anthropicAPIKey)
            agent.keyMessage = "Removed. The agent is unavailable until you add a key."
            agent.keyFailed = false
        } catch {
            agent.keyMessage = "The key couldn't be removed from the Keychain."
            agent.keyFailed = true
        }
        refreshKey()
    }

    private func saveModel() {
        if let problem = AgentModelSetting.problem(with: agent.modelDraft) {
            agent.modelMessage = problem
            return
        }
        var updated = settings.settings
        updated.agentModel = agent.modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try settings.replace(updated)
            agent.modelDraft = updated.agentModel
            agent.modelMessage = nil
        } catch {
            agent.modelMessage = error.localizedDescription
        }
    }

    // MARK: Pages that differ by query

    private func refreshQueryRules() {
        queryRules.pane = QueryRulesPane(settings: settings.settings, notes: notes.libraryNotes)
    }

    /// Persists changed rules, then refreshes the pane and whatever caches the rules.
    private func saveQueryRules(_ updated: WebbyCore.Settings) -> Bool {
        do {
            try settings.replace(updated)
        } catch {
            queryRules.message = error.localizedDescription
            return false
        }
        onQueryRulesChange?(settings.settings.enabledQueryRules)
        refreshQueryRules()
        return true
    }

    private func addQueryRule() {
        do {
            let updated = try QueryRulesPane.adding(host: queryRules.newHost, key: queryRules.newKey, to: settings.settings)
            guard saveQueryRules(updated) else { return }
            queryRules.newHost = ""
            queryRules.newKey = ""
            queryRules.message = nil
        } catch {
            queryRules.message = error.localizedDescription
        }
    }

    private func removeQueryRule(_ row: QueryRulesPane.Row) {
        guard saveQueryRules(QueryRulesPane.removing(host: row.host, key: row.key, from: settings.settings)) else { return }
        queryRules.message = nil
    }

    private func convertQueryRule(_ row: QueryRulesPane.Row) {
        guard let plan = queryRules.pane.convertPlan(host: row.host, key: row.key) else { return }
        guard notes.isWritable else {
            queryRules.message = "Notes are read-only, so nothing was changed."
            return
        }
        let alert = NSAlert()
        alert.messageText = plan.confirmationTitle
        alert.informativeText = plan.confirmationMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Convert")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let changed = notes.applyAnchorRewrites(plan.rewrites)
        queryRules.message = changed == plan.rewrites.count ? nil : "Some notes could not be converted."
        refreshQueryRules()
    }

    func windowWillClose(_ notification: Notification) {
        stopRecording()
        onClose?()
    }

    // MARK: Recording a shortcut

    private func startRecording(agent forAgent: Bool = false) {
        guard keyMonitor == nil else { return }
        hotkeys.pause()
        recordingAgent = forAgent
        if forAgent {
            agent.isRecording = true
            agent.recordingMessage = nil
        } else {
            general.isRecording = true
            general.recordingMessage = nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.record(event) ?? false }
            return handled ? nil : event
        }
    }

    /// Returns true when the key press was used, so no view receives it.
    private func record(_ event: NSEvent) -> Bool {
        if event.keyCode == 0x35 {  // Escape
            stopRecording()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: KeyCombo.Modifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }

        guard let combo = KeyCombo(keyCode: event.keyCode, modifiers: modifiers) else {
            setRecordingMessage("That key can't be used. Try a letter, number or function key.")
            return true
        }
        guard combo.isUsableGlobally else {
            setRecordingMessage("Include ⌃, ⌥ or ⌘ so the shortcut doesn't get in the way of typing.")
            return true
        }
        if recordingAgent { saveAgent(combo) } else { save(combo) }
        return true
    }

    private func setRecordingMessage(_ message: String) {
        if recordingAgent { agent.recordingMessage = message } else { general.recordingMessage = message }
    }

    /// Why `combo` can't be used for one action, given the other action's shortcut.
    /// Recording and Reset both go through this, so the two never collide.
    static func shortcutConflict(_ combo: KeyCombo, forAgent: Bool, other: KeyCombo) -> String? {
        guard combo == other else { return nil }
        return forAgent
            ? "\(combo.displayString) already creates a note. Change the New Note shortcut first."
            : "\(combo.displayString) already opens the agent panel. Change the agent shortcut first."
    }

    private func saveAgent(_ combo: KeyCombo) {
        if let conflict = Self.shortcutConflict(combo, forAgent: true, other: general.shortcut) {
            agent.recordingMessage = conflict
            return
        }
        var updated = settings.settings
        updated.agentHotkey = combo.storageString
        do {
            try settings.replace(updated)
            agent.shortcut = combo
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            agent.isRecording = false
            agent.recordingMessage = nil
            recordingAgent = false
            hotkeys.resume()
            hotkeys.registerAgent(combo)
        } catch {
            agent.recordingMessage = error.localizedDescription
            stopRecording()
        }
        refresh()
    }

    private func stopRecording() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if agent.isRecording {
            agent.isRecording = false
            agent.recordingMessage = nil
            recordingAgent = false
            hotkeys.resume()
            refresh()
            return
        }
        guard general.isRecording else { return }
        general.isRecording = false
        general.recordingMessage = nil
        hotkeys.resume()
        refresh()
    }

    private func save(_ combo: KeyCombo) {
        if let conflict = Self.shortcutConflict(combo, forAgent: false, other: agent.shortcut) {
            general.recordingMessage = conflict
            return
        }
        var updated = settings.settings
        updated.newNoteHotkey = combo.storageString
        do {
            try settings.replace(updated)
            general.shortcut = combo
            general.storedShortcutProblem = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            general.isRecording = false
            general.recordingMessage = nil
            // Recording paused both shortcuts; bring the agent's back too.
            hotkeys.resume()
            hotkeys.registerNewNote(combo)
        } catch {
            general.recordingMessage = error.localizedDescription
            stopRecording()
        }
        refresh()
    }
}

@MainActor @Observable
final class GeneralSettingsModel {
    var shortcut: KeyCombo
    var isRecording = false
    var recordingMessage: String?
    var hotkeyMessage = ""
    var hotkeyFailed = false
    var storedShortcutProblem: String?
    var storageProblem: String?
    var accessibilityTrusted = false
    @ObservationIgnored var startRecording: @MainActor () -> Void = {}
    @ObservationIgnored var stopRecording: @MainActor () -> Void = {}
    @ObservationIgnored var resetShortcut: @MainActor () -> Void = {}
    @ObservationIgnored var allowAccessibility: @MainActor () -> Void = {}
    @ObservationIgnored var openAccessibilitySettings: @MainActor () -> Void = {}

    init(shortcut: KeyCombo, storedShortcutProblem: String?) {
        self.shortcut = shortcut
        self.storedShortcutProblem = storedShortcutProblem
    }
}

private struct GeneralSettingsView: View {
    let model: GeneralSettingsModel

    var body: some View {
        Form {
            Section("New Note") {
                LabeledContent("Shortcut") {
                    HStack {
                        Button(model.isRecording ? "Press a shortcut…" : model.shortcut.displayString) {
                            if model.isRecording { model.stopRecording() } else { model.startRecording() }
                        }
                        .frame(minWidth: 140)
                        .accessibilityHint(model.isRecording ? "Press Escape to cancel" : "Records a new shortcut")
                        Button("Reset to ⌃⌥N") { model.resetShortcut() }
                            .disabled(model.shortcut == .defaultNewNote || model.isRecording)
                    }
                }
                if let message = model.recordingMessage {
                    note(message, failure: true)
                } else if !model.isRecording, !model.hotkeyMessage.isEmpty {
                    note(model.hotkeyMessage, failure: model.hotkeyFailed)
                }
                if let problem = model.storedShortcutProblem {
                    note(problem, failure: true)
                }
            }

            Section("Accessibility") {
                LabeledContent("Notes follow their window") {
                    Text(model.accessibilityTrusted ? "On" : "Off")
                }
                note(model.accessibilityTrusted
                     ? "Webby reads only where the front window is, so a note stays in the same place on it."
                     : "Without Accessibility access, notes stay at fixed places on the screen.",
                     failure: false)
                if !model.accessibilityTrusted {
                    HStack {
                        Button("Allow Accessibility…") { model.allowAccessibility() }
                        Button("Open System Settings") { model.openAccessibilitySettings() }
                    }
                }
            }

            if let problem = model.storageProblem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String, failure: Bool) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(failure ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor @Observable
final class QueryRulesSettingsModel {
    var pane = QueryRulesPane(settings: .default, notes: [])
    var newHost = ""
    var newKey = ""
    var message: String?
    var storageProblem: String?

    @ObservationIgnored var add: @MainActor () -> Void = {}
    @ObservationIgnored var remove: @MainActor (QueryRulesPane.Row) -> Void = { _ in }
    @ObservationIgnored var convert: @MainActor (QueryRulesPane.Row) -> Void = { _ in }
}

private struct QueryRulesSettingsView: View {
    @Bindable var model: QueryRulesSettingsModel

    var body: some View {
        Form {
            Section("Pages that differ by query") {
                Text("Pages on these sites are told apart by the listed address parameter, so each video or item gets its own notes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.pane.rows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(row.host) · \(row.key)")
                            if row.isBuiltIn {
                                Text("Built-in").font(.caption).foregroundStyle(.secondary)
                            }
                            if let status = row.status {
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if row.isEnabled {
                            Button("Remove") { model.remove(row) }
                                .accessibilityLabel("Remove \(row.host) \(row.key)")
                        } else {
                            Button("Convert…") { model.convert(row) }
                                .accessibilityLabel("Convert notes using \(row.key) on \(row.host)")
                        }
                    }
                }
            }

            Section("Add") {
                TextField("Website", text: $model.newHost, prompt: Text("youtube.com"))
                TextField("Parameter", text: $model.newKey, prompt: Text("v"))
                    .onSubmit { model.add() }
                Button("Add") { model.add() }
                    .disabled(model.newHost.isEmpty || model.newKey.isEmpty)
                if let message = model.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let problem = model.storageProblem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor @Observable
final class AgentSettingsModel {
    var hasKey = false
    var keyDraft = ""
    var keyMessage: String?
    var keyFailed = false
    var modelDraft = ""
    var modelMessage: String?
    var shortcut: KeyCombo = .defaultAgent
    var isRecording = false
    var recordingMessage: String?
    var hotkeyMessage = ""
    var hotkeyFailed = false

    @ObservationIgnored var startRecording: @MainActor () -> Void = {}
    @ObservationIgnored var stopRecording: @MainActor () -> Void = {}
    @ObservationIgnored var resetShortcut: @MainActor () -> Void = {}

    @ObservationIgnored var saveKey: @MainActor () -> Void = {}
    @ObservationIgnored var removeKey: @MainActor () -> Void = {}
    @ObservationIgnored var saveModel: @MainActor () -> Void = {}
    @ObservationIgnored var useDefaultModel: @MainActor () -> Void = {}
}

private struct AgentSettingsView: View {
    @Bindable var model: AgentSettingsModel
    @Bindable var voice: VoiceSettingsModel
    let consent: CartesiaConsentModel
    let presentConsent: @MainActor () -> Void

    var body: some View {
        Form {
            Section("Anthropic key") {
                LabeledContent("Status") {
                    Text(model.hasKey ? "Saved in your Keychain" : "No key")
                }
                SecureField("API key", text: $model.keyDraft, prompt: Text("Paste your key"))
                    .onSubmit { model.saveKey() }
                HStack {
                    Button(model.hasKey ? "Replace Key" : "Save Key") { model.saveKey() }
                        .disabled(model.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove Key", role: .destructive) { model.removeKey() }
                        .disabled(!model.hasKey)
                }
                if let message = model.keyMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(model.keyFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
                Text("The key stays in the macOS Keychain. When you ask a question, it is sent only to Anthropic, with the question, the notes in scope (never notes kept away from AI) and the page you asked from.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Cartesia dictation") {
                LabeledContent("Status") {
                    Text(voice.hasKey ? "Saved in your Keychain" : "No key")
                }
                SecureField("API key", text: $voice.keyDraft, prompt: Text("Paste your key"))
                    .onSubmit {
                        Task { @MainActor in await voice.saveKey() }
                    }
                HStack {
                    Button(CartesiaSettingsText.saveKeyTitle(isValidating: voice.isValidating)) {
                        Task { @MainActor in await voice.saveKey() }
                    }
                    .disabled(voice.isValidating || voice.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if voice.isValidating {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Validating Cartesia key")
                    }
                    Button("Remove Key", role: .destructive) { voice.removeKey() }
                        .disabled(!voice.hasKey || voice.isValidating)
                }
                if let message = voice.keyMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(voice.keyFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(CartesiaSettingsText.sendKeyterms, isOn: Binding(
                    get: { voice.keytermsEnabled },
                    set: { voice.setKeytermsEnabled($0) }
                ))
                Text(CartesiaConsent.keytermsNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem = voice.settingsProblem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("Consent") {
                    Text(CartesiaSettingsText.consentStatus(accepted: consent.hasAcceptedConsent))
                }
                Button(CartesiaSettingsText.reviewConsent) { presentConsent() }
                Text("Without a key or consent, dictation stays on this Mac. With both, audio is sent to Cartesia for transcription.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Agent shortcut") {
                LabeledContent("Shortcut") {
                    HStack {
                        Button(model.isRecording ? "Press a shortcut…" : model.shortcut.displayString) {
                            if model.isRecording { model.stopRecording() } else { model.startRecording() }
                        }
                        .frame(minWidth: 140)
                        .accessibilityHint(model.isRecording ? "Press Escape to cancel" : "Records a new shortcut")
                        Button("Reset to ⌃⌥A") { model.resetShortcut() }
                            .disabled(model.shortcut == .defaultAgent || model.isRecording)
                    }
                }
                if let message = model.recordingMessage {
                    Text(message).font(.callout).foregroundStyle(.red)
                } else if !model.isRecording, !model.hotkeyMessage.isEmpty {
                    Text(model.hotkeyMessage)
                        .font(.callout)
                        .foregroundStyle(model.hotkeyFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
            }

            Section("Model") {
                TextField("Model ID", text: $model.modelDraft, prompt: Text(AgentModelSetting.pinnedDefault))
                    .onSubmit { model.saveModel() }
                HStack {
                    Button("Save Model") { model.saveModel() }
                    Button("Use Default (\(AgentModelSetting.pinnedDefault))") { model.useDefaultModel() }
                        .disabled(model.modelDraft.isEmpty)
                }
                if let message = model.modelMessage {
                    Text(message).font(.callout).foregroundStyle(.red)
                }
                Text("New conversations use this model. A conversation keeps its model, so its cached notes stay valid.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
