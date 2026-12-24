import AppKit
import OSLog
import SwiftUI
import WebbyAgent
import WebbyCore
import WebbyVoice

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let chromeBridge = ChromeBridge()
    private let openTabs = OpenTabsFeed()
    private let browser = BrowserMonitor()
    private var notes: NotesController!
    private var statusMenu: StatusMenu!
    private var hotkeys: Hotkeys!
    private var settingsStore: SettingsStore!
    private var settingsWindow: SettingsWindowController?
    private var libraryWindow: LibraryWindowController?
    private var agentPanel: AgentPanelController?
    private var agent: AgentController!
    private let linkRouter = NoteLinkRouter()
    private var isShowingMissingNoteAlert = false
    private var permission: AccessibilityPermission!
    private var monitor: ContextMonitor!
    private var storedShortcutProblem: String?
    private var chromeSettings: ChromeSettingsModel!
    private var skins: SkinStore!
    private var skinImporter: SkinImporter!
    private var dictationController: DictationController?
    private let credentials = KeychainCredentialStore()
    private let cartesiaActivity = CartesiaActivity()
    private var voiceSettings: VoiceSettingsModel!
    private var consentModel: CartesiaConsentModel!
    private var consentWindow: NSWindow?
    private var pendingSkinURLs: [URL] = []
    private var accessibilityObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: Webby.bundleID, category: "app")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()

        permission = AccessibilityPermission()
        monitor = ContextMonitor(permission: permission, browser: browser)
        settingsStore = SettingsStore()
        voiceSettings = VoiceSettingsModel(settings: settingsStore, credentials: credentials)
        consentModel = CartesiaConsentModel(settings: settingsStore)
        let noteStore = NoteStore()
        skins = SkinStore(
            userRoot: Self.userSkinsRoot,
            builtInDirectory: NoteThemes.bundledSkinsDirectory,
            settings: settingsStore,
            noteStore: noteStore
        )
        if skins.rows.filter({ !$0.isUserSkin && $0.isAccepted }).count < NoteThemes.builtInIDs.count {
            logger.error("Fewer than \(NoteThemes.builtInIDs.count) built-in skins loaded; notes use the fallback look")
        }
        if let notice = skins.notice { logger.notice("\(notice, privacy: .public)") }
        let assets = SkinAssetCache(folder: skins.assetFolderProvider)
        skins.assetCache = assets
        notes = NotesController(store: noteStore, monitor: monitor, permission: permission, skins: skins, assets: assets)
        notes.dictationIsUsingCartesia = { [weak self] in self?.cartesiaActivity.isActive ?? false }
        if let ingress = try? AudioIngress() {
            let capture = AudioEngineHost(ingress: ingress)
            let speech = LocalSpeech()
            let recognizer = LocalSpeechRecognizerAdapter(speech: speech)
            let cartesia = CartesiaDictationSession(
                hasConsent: { [weak self] in
                    guard let self else { return false }
                    return CartesiaConsent.isAccepted(in: self.settingsStore.settings)
                },
                keyLookup: { [weak self] in
                    guard let self else { return nil }
                    return try self.credentials.storedValue(for: .cartesiaAPIKey)
                },
                keyterms: { [weak self] in
                    guard let self, let target = self.notes.dictationTargetNote else { return [] }
                    return CartesiaKeyterms.extract(
                        targetNote: target,
                        notes: self.notes.libraryNotes,
                        workspaces: self.notes.libraryWorkspaces,
                        enabled: self.settingsStore.settings.cartesiaKeytermsEnabled
                    )
                },
                clientFactory: { [cartesiaActivity] apiKey, keyterms in
                    let client = CartesiaSTTClient(
                        mode: .manual,
                        apiKey: apiKey,
                        transport: URLSessionWebSocketTransport(),
                        keyterms: keyterms
                    )
                    return TrackingCartesiaClient(client: client, activity: cartesiaActivity)
                }
            )
            let dictation = DictationController(
                capture: capture,
                recognizer: recognizer,
                ingress: ingress,
                onText: { [weak self] text in self?.notes.receiveDictationText(text) },
                onError: { [weak self] message in self?.notes.receiveDictationError(message) },
                onStateChange: { [weak self] state in self?.notes.receiveDictationState(state) },
                cartesia: cartesia,
                onRequiresConsent: { [weak self] in self?.presentCartesiaConsent() },
                onRetryStateChange: { [weak self] canRetry in
                    guard let self else { return }
                    if !canRetry { self.cartesiaActivity.clear() }
                    self.notes.receiveDictationRetryState(canRetry)
                }
            )
            dictationController = dictation
            notes.attachDictation(dictation)
        } else {
            logger.error("Could not allocate the audio ingress; dictation is unavailable")
        }
        skinImporter = SkinImporter(store: skins)
        skins.onThemesChanged = { [weak self] in
            guard let self else { return }
            self.notes.refreshThemes()
            self.agentPanel?.updateThemes(self.skins.themes())
        }
        skins.onNotesMutated = { [weak self] in self?.notes.workspacesMutated() }
        browser.queryRules = { [weak self] in
            guard let self else { return QueryRules.builtIns }
            return QueryRules.effective(
                rules: self.settingsStore.settings.enabledQueryRules,
                anchors: self.notes.store.notes.lazy.filter { $0.trashedAt == nil }.compactMap(\.anchor)
            )
        }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.skins.accessibilityChanged()
            }
        }

        hotkeys = Hotkeys { [weak self] in self?.notes.newNote() }
        chromeSettings = ChromeSettingsModel(
            bundledVersion: { [weak self] in self?.chromeBridge.bundledExtensionVersion() },
            installedVersion: { [weak self] in self?.chromeBridge.installedExtensionVersion() },
            extensionOutcome: { [weak self] in self?.chromeBridge.extensionInstall },
            hostInspection: { [weak self] in self?.chromeBridge.inspectHost() ?? .missing },
            incognitoAccess: { [weak self] in self?.browser.incognitoAccess ?? [:] }
        )
        chromeSettings.repairExtension = { [weak self] in
            guard let self else { return }
            self.chromeBridge.repairExtension()
            self.chromeSettings.refresh()
        }
        chromeSettings.reRegisterHost = { [weak self] in
            guard let self else { return }
            let result = Result { try self.chromeBridge.reRegisterHost() }
            self.chromeSettings.refresh()
            self.chromeSettings.reRegistered(result)
        }
        let shortcut = SettingsWindowController.shortcut(from: settingsStore.settings)
        if shortcut.storageString != KeyCombo(settingsStore.settings.newNoteHotkey)?.storageString {
            storedShortcutProblem = "The saved shortcut “\(settingsStore.settings.newNoteHotkey)” can't be used, so \(shortcut.displayString) is used instead."
        }
        statusMenu = StatusMenu(
            notes: notes,
            openLibrary: { [weak self] in self?.showLibrary() },
            openSettings: { [weak self] in self?.showSettings() },
            openAgent: { [weak self] in self?.showAgent() },
            importSkin: { [weak self] in self?.skinImporter.chooseFiles() },
            revealSkinsFolder: { [weak self] in self?.revealSkinsFolder() },
            showMoveToApplications: { [weak self] in self?.showMoveToApplications() }
        )
        hotkeys.onStatusChange = { [weak self] in self?.hotkeyStatusChanged() }
        hotkeys.registerNewNote(shortcut)
        hotkeys.agent = { [weak self] in self?.showAgent(toggling: true) }
        hotkeys.registerAgent(SettingsWindowController.agentShortcut(from: settingsStore.settings))
        notes.onStatusChange = { [weak self] in self?.statusMenu.refreshIcon() }

        notes.tabs.chromeSession = { BrowserMonitor.runningChromeSession() }
        notes.tabs.openTabs = { [weak self] in self?.openTabs.inventory ?? LibraryInventory() }
        notes.tabs.liveTab = { [weak self] ref in self?.browser.tab(ref) }
        // Every consumer sees every event, in this order: Open Tabs lists tabs, the browser
        // monitor follows the focused window's page for web notes (and each profile's
        // incognito access), tab notes follow their tabs after open tabs and browser so
        // their inventory is current, and Chrome settings tracks connected profiles.
        chromeBridge.addEventHandler { [weak self] event in self?.openTabs.receive(event) }
        chromeBridge.addEventHandler { [weak self] event in self?.browser.receive(event) }
        chromeBridge.addEventHandler { [weak self] event in self?.notes.receiveBridgeEvent(event) }
        chromeBridge.addEventHandler { [weak self] event in self?.chromeSettings.receive(event) }
        chromeBridge.start()
        if chromeBridge.needsMoveToApplications {
            statusMenu.needsMoveToApplications = true
            DispatchQueue.main.async { self.showMoveToApplications() }
        }

        agent = makeAgent()
        notes.start()
        agent.purgeExpiredConversations(retentionDays: settingsStore.settings.conversationRetentionDays)

        // Files opened while launching arrive before this point.
        if !pendingSkinURLs.isEmpty {
            skinImporter.enqueue(pendingSkinURLs)
            pendingSkinURLs = []
        }

        linkRouter.onRoute = { [weak self] id in
            guard let self else { return false }
            self.ensureLibraryWindow()
            return self.libraryWindow?.showNote(id) ?? false
        }
        linkRouter.onUnroutable = { [weak self] _ in self?.showMissingNoteLinkAlert() }
        linkRouter.markReady()
    }

    /// Double-clicked or dropped `.webbyskin` files and external `webby://note/<uuid>`
    /// links. This is the only open entry point needed: AppKit prefers it to
    /// `application(_:openFile:)` when it exists. Links that arrive before launch
    /// finishes are queued by the router and flushed once `notes.start()` has completed.
    func application(_ application: NSApplication, open urls: [URL]) {
        let skinFiles = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "webbyskin" }
        if !skinFiles.isEmpty {
            if let skinImporter {
                skinImporter.enqueue(skinFiles)
            } else {
                pendingSkinURLs.append(contentsOf: skinFiles)
            }
        }
        for url in urls where !skinFiles.contains(url) {
            linkRouter.receive(url)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The Library keeps its own draft; commit it before quit captures the request.
        libraryWindow?.commitPendingEdits()
        return notes.terminationReply()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        skinImporter?.discardAll()
        skins.stop()
        notes?.cancelDictationForTermination()
        dictationController?.cancel()
        chromeBridge.stop()
        monitor.stop()
    }

    private static var userSkinsRoot: URL {
        SettingsStore.defaultFileURL.deletingLastPathComponent().appendingPathComponent("Skins", isDirectory: true)
    }

    private func showLibrary() {
        ensureLibraryWindow()
        libraryWindow?.present()
    }

    /// Creates the one retained Library without presenting it. Both the status menu
    /// and external URL routing use this so a link never waits for a menu action.
    private func ensureLibraryWindow() {
        if libraryWindow == nil {
            libraryWindow = LibraryWindowController(
                notes: notes,
                openTabs: openTabs,
                currentAppBundleID: { [weak self] in self?.monitor.app?.bundleID },
                currentContext: { [weak self] in self?.monitor.attachContext },
                enabledQueryRules: settingsStore.settings.enabledQueryRules
            )
            libraryWindow?.model.conversationImpact = { [weak self] ids in
                await self?.agent?.conversations(referencing: ids) ?? []
            }
            libraryWindow?.model.deleteConversations = { [weak self] ids in
                self?.agent?.deleteConversations(ids)
            }
        }
    }

    /// The agent's view model exists from launch, before notes start, so the 30-day
    /// Trash purge already redacts stored conversations. The key comes from the
    /// Keychain through #24's credential seam; without one the panel sends nothing.
    private func makeAgent() -> AgentController {
        let directory = SettingsStore.defaultFileURL.deletingLastPathComponent()
            .appendingPathComponent(ConversationStore.directoryName, isDirectory: true)
        let controller = AgentController(
            notes: notes,
            dependencies: AgentController.Dependencies(
                credentials: credentials,
                currentContext: { [weak self] in self?.monitor.context },
                model: { [weak self] in AgentModelSetting.resolve(self?.settingsStore.settings.agentModel ?? "") },
                queryRules: { [weak self] in self?.settingsStore.settings.enabledQueryRules ?? QueryRules.builtIns },
                conversations: ConversationStore(directory: directory)
            )
        )
        controller.openNote = { [weak self] id in
            guard let self else { return }
            self.ensureLibraryWindow()
            self.libraryWindow?.showNote(id)
        }
        controller.openSettings = { [weak self] in self?.showSettings() }
        notes.onNotesPurged = { [weak controller] ids in controller?.notesPurged(ids) }
        return controller
    }

    private func showAgent(toggling: Bool = false) {
        if agentPanel == nil {
            agentPanel = AgentPanelController(controller: agent, themes: skins.themes())
        }
        if toggling { agentPanel?.toggle() } else { agentPanel?.show() }
    }

    private func showMissingNoteLinkAlert() {
        // runModal spins a nested loop; links arriving meanwhile are absorbed.
        guard !isShowingMissingNoteAlert else { return }
        isShowingMissingNoteAlert = true
        defer { isShowingMissingNoteAlert = false }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Note Not Found"
        alert.informativeText = "This link points to a note that is not in the Library anymore. Nothing was changed."
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func showSettings() {
        if settingsWindow == nil {
            let window = SettingsWindowController(
                settings: settingsStore,
                notes: notes,
                skins: skins,
                importSkin: { [weak self] in self?.skinImporter.chooseFiles() },
                hotkeys: hotkeys,
                permission: permission,
                chrome: chromeSettings,
                storedShortcutProblem: storedShortcutProblem,
                voice: voiceSettings,
                consent: consentModel,
                presentConsent: { [weak self] in self?.presentCartesiaConsent() },
                credentials: credentials
            )
            window.onClose = { [weak self] in self?.settingsClosed() }
            window.onQueryRulesChange = { [weak self] rules in
                self?.libraryWindow?.model.enabledQueryRules = rules
                // Page identity may have changed for the current Chrome tab.
                self?.notes.layout()
            }
            settingsWindow = window
        }
        settingsWindow?.present()
    }

    private func revealSkinsFolder() {
        do {
            NSWorkspace.shared.activateFileViewerSelecting([try skins.skinsFolderURL])
        } catch {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "Couldn't open the skins folder"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    /// The menu shows the shortcut only while it is registered.
    private func hotkeyStatusChanged() {
        switch hotkeys.newNoteStatus {
        case .registered(let combo): statusMenu.newNoteShortcut = combo
        case .failed: statusMenu.newNoteShortcut = nil
        case .paused: break
        }
        settingsWindow?.refresh()
    }

    private func settingsClosed() {
        // Hand the keyboard back to the app whose notes are showing.
        if let pid = monitor.app?.pid {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
    }

    // MARK: Cartesia consent

    /// Shows the first-use or review consent sheet. Nothing is captured or sent here;
    /// only accepting persists the consent version, and the next Dictate starts fresh.
    private func presentCartesiaConsent() {
        if consentModel.requiresConsent() {
            _ = consentModel.requestConsentIfNeeded()
        } else {
            consentModel.isPresented = true
            consentModel.problemMessage = nil
        }
        if let window = consentWindow {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = CartesiaConsentHost(model: consentModel) { [weak self] in
            self?.closeCartesiaConsent()
        }
        let hosting = NSHostingController(rootView: host)
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Cartesia Consent"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        window.center()
        consentWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func closeCartesiaConsent() {
        consentWindow?.orderOut(nil)
        consentWindow = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === consentWindow else { return }
        consentWindow = nil
        consentModel.cancel()
    }

    /// Webby is running from a temporary App Translocation mount, so Chrome can't be
    /// pointed at its bridge. Moving the app clears translocation.
    private func showMoveToApplications() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Move Webby to Applications"
        alert.informativeText = "Webby is running from a temporary location, so it can't connect to Chrome. Quit Webby, move it to your Applications folder, and open it again."
        alert.runModal()
    }

    /// Webby never shows a menu bar, but while Settings is open these key equivalents
    /// (⌘Q, ⌘W and editing) still apply.
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit Webby", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(submenu: appMenu, title: "Webby")

        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        main.addItem(submenu: edit, title: "Edit")

        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        main.addItem(submenu: window, title: "Window")
        return main
    }
}

private extension NSMenu {
    func addItem(submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}

private struct CartesiaConsentHost: View {
    let model: CartesiaConsentModel
    let onClose: @MainActor () -> Void

    var body: some View {
        CartesiaConsentView(model: model)
            .onChange(of: model.isPresented) { _, presented in
                if !presented { onClose() }
            }
    }
}

/// Thread-safe track of which Cartesia client currently holds the connection, so an
/// older session's asynchronous close cannot clear a newer session's notice state.
private final class CartesiaActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var activeToken: UUID?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeToken != nil
    }

    func connected(_ token: UUID) {
        lock.lock()
        activeToken = token
        lock.unlock()
    }

    func disconnected(_ token: UUID) {
        lock.lock()
        if activeToken == token { activeToken = nil }
        lock.unlock()
    }

    func clear() {
        lock.lock()
        activeToken = nil
        lock.unlock()
    }
}

private final class TrackingCartesiaClient: CartesiaSTTConnecting, @unchecked Sendable {
    private let base: CartesiaSTTClient
    private let activity: CartesiaActivity
    private let token = UUID()

    init(client: CartesiaSTTClient, activity: CartesiaActivity) {
        self.base = client
        self.activity = activity
    }

    func connect() async throws {
        do {
            try await base.connect()
            activity.connected(token)
        } catch {
            activity.disconnected(token)
            throw error
        }
    }

    func sendAudio(_ frame: PCMFrame) async throws {
        try await base.sendAudio(frame)
    }

    func nextEvent() async throws -> STTEvent? {
        try await base.nextEvent()
    }

    func stopManual() async throws -> String {
        try await base.stopManual()
    }

    func close() async {
        activity.disconnected(token)
        await base.close()
    }
}
