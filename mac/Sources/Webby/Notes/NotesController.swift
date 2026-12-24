import AppKit
import OSLog
import WebbyCore

/// Where a Library-created note belongs.
enum LibraryDestination: Equatable, Sendable {
    case inbox
    case workspace(WorkspaceKey)
    case record(UUID)
}

/// The result of an applied import, for a future import UI.
struct ImportResult: Equatable, Sendable {
    let summary: ImportPlan.Summary
    let backupURL: URL?
    let generation: UInt64
}

/// The visible state of the Library import transaction. No UI renders it yet.
enum ImportState: Equatable, Sendable {
    case idle
    case importing
    case succeeded(ImportResult)
    case failed(String)
}

/// Optional retry surface implemented by the Cartesia-capable dictation controller.
@MainActor
protocol RetryableDictationControlling: AnyObject {
    var canRetryLocal: Bool { get }
    func retryWithLocal() async
    func dismissRetry()
}

extension DictationController: RetryableDictationControlling {}

/// Owns the notes: the store, the overlays for the current app, autosave with retry,
/// trash with Undo, and the quit flush.
///
/// Typing changes only the open note's draft. Drafts reach the store when the 500 ms
/// autosave fires, when a note loses focus, on Done, before any other action on the
/// note, and before quitting; each commit is one content revision.
@MainActor
final class NotesController {
    /// Notes older than this are purged from Trash once, when the app starts.
    static let trashRetentionPeriod: TimeInterval = 30 * 24 * 60 * 60

    let store: NoteStore
    /// The latest import state, for a future import UI. Nothing renders it yet.
    private(set) var importState: ImportState = .idle
    /// True while a serialized import transaction owns the store.
    private(set) var isImporting = false
    /// Set by the retained Library window so an import can commit its editor draft
    /// before the barrier, exactly as quit does.
    var commitLibraryDrafts: (@MainActor () -> Void)?
    /// Called when the save or read-only status changes.
    var onStatusChange: (@MainActor () -> Void)?
    /// Called after a note or workspace mutation, never for save-status changes alone.
    /// Kept for the existing app-level callback; Library consumers should register with
    /// `addLibraryObserver(_:)` so more than one can listen at a time.
    var onLibraryChange: (@MainActor () -> Void)?
    private var libraryObservers: [UUID: @MainActor () -> Void] = [:]
    /// Called with the IDs of notes removed from Trash for good (Empty Trash or the
    /// 30-day purge), so stored conversations can replace them with "note deleted".
    var onNotesPurged: (@MainActor ([UUID]) -> Void)?

    let monitor: ContextMonitor
    private let permission: AccessibilityPermission
    let now: @MainActor () -> Date
    private let skins: any NoteThemeSource
    private let assets: SkinAssetCache
    private let latestSave: LatestSave
    private let logger = Logger(subsystem: Webby.bundleID, category: "notes")
    private lazy var autosave = AutosaveDebouncer { [weak self] in self?.saveNow() }
    private(set) lazy var quit = makeQuitCoordinator()
    private var started = false

    private(set) var windows: [UUID: NoteWindowController] = [:]
    private var dictation: (any DictationControlling)?
    private var dictationTargetID: UUID?
    private weak var dictationTargetModel: NoteModel?
    private var dictationStartTask: Task<Void, Never>?
    /// Set by the app wiring; reports whether the current session uses Cartesia.
    var dictationIsUsingCartesia: (@MainActor () -> Bool)?
    private var toasts: [UUID: UndoToast] = [:]
    private let banner = StatusBanner()
    private var onboardingShown = false
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    /// "Just this tab" state; see NotesController+Tabs.swift.
    let tabs = TabTracking()

    private var savedGeneration: UInt64 = 0
    private var failedGeneration: UInt64?
    private var failureCount = 0
    private var retryTask: Task<Void, Never>?
    /// The latest save error, while saving keeps failing.
    private(set) var saveFailure: String?

    init(
        store: NoteStore,
        monitor: ContextMonitor,
        permission: AccessibilityPermission,
        skins: any NoteThemeSource,
        assets: SkinAssetCache,
        now: @escaping @MainActor () -> Date = { Date() },
        dictation: (any DictationControlling)? = nil
    ) {
        self.store = store
        self.monitor = monitor
        self.permission = permission
        self.skins = skins
        self.assets = assets
        self.now = now
        latestSave = LatestSave(store.saveRequest())
        if let dictation {
            attachDictation(dictation)
        }
    }

    /// One look for every note and no skin artwork, for callers without a skin library.
    convenience init(
        store: NoteStore,
        monitor: ContextMonitor,
        permission: AccessibilityPermission,
        themes: NoteThemes,
        now: @escaping @MainActor () -> Date = { Date() },
        dictation: (any DictationControlling)? = nil
    ) {
        self.init(
            store: store,
            monitor: monitor,
            permission: permission,
            skins: FixedNoteThemes(themes),
            assets: SkinAssetCache(folder: { _ in nil }),
            now: now,
            dictation: dictation
        )
    }

    // MARK: Dictation

    /// Attaches the app-wide dictation controller and routes its results to the
    /// active note. Safe to call once at launch or after construction in tests.
    func attachDictation(_ controller: any DictationControlling) {
        dictation = controller
        controller.onText = { [weak self] text in self?.receiveDictationText(text) }
        controller.onError = { [weak self] message in self?.receiveDictationError(message) }
        controller.onStateChange = { [weak self] state in self?.receiveDictationState(state) }
        for (id, window) in windows {
            let exists = store.note(id: id).map { $0.trashedAt == nil } ?? false
            let available = isWritable && !isImporting && window.model.isEditable && exists
            if window.model.dictationAvailable != available {
                window.model.dictationAvailable = available
            }
        }
    }

    /// The note currently receiving dictation, for the Cartesia keyterms provider.
    var dictationTargetNote: Note? {
        guard let id = dictationTargetID else { return nil }
        return store.note(id: id)
    }

    /// Receives a final dictation segment from the shared controller. The target
    /// note is revalidated before insertion so late results cannot resurrect a
    /// closed, trashed or read-only note.
    func receiveDictationText(_ text: String) {
        guard !text.isEmpty,
              !isImporting,
              isWritable,
              let id = dictationTargetID,
              let model = dictationTargetModel,
              let note = store.note(id: id), note.trashedAt == nil,
              let window = windows[id], window.model === model,
              model.isEditable
        else { return }
        model.insertDictation(text)
    }

    func receiveDictationError(_ message: String) {
        guard let model = dictationTargetModel else { return }
        model.dictationStatusMessage = message
    }

    /// Updates the active target's retry affordance. A failed Cartesia session keeps
    /// its target alive while buffered audio can be replayed on-device.
    func receiveDictationRetryState(_ canRetry: Bool) {
        guard let id = dictationTargetID,
              let model = dictationTargetModel,
              let note = store.note(id: id), note.trashedAt == nil,
              let window = windows[id], window.model === model
        else {
            dictationTargetModel?.dictationCanRetry = false
            return
        }
        model.dictationCanRetry = canRetry
    }

    func receiveDictationState(_ state: DictationController.State) {
        guard let id = dictationTargetID, let model = dictationTargetModel else { return }
        let usesCartesia = dictationIsUsingCartesia?() ?? false
        switch state {
        case .requestingPermission, .preparing:
            break
        case .recording:
            model.dictationState = .recording
            model.dictationStatusMessage = nil
            model.dictationCanRetry = false
            model.dictationShowsCartesiaNotice = usesCartesia
        case .stopping:
            model.dictationState = .stopping
            model.dictationStatusMessage = nil
            model.dictationCanRetry = false
            model.dictationShowsCartesiaNotice = usesCartesia
        case .unavailable(let error):
            let message = String(describing: error)
            model.dictationState = .unavailable(message)
            model.dictationStatusMessage = message
            model.dictationCanRetry = false
            model.dictationShowsCartesiaNotice = false
        case .failed(let message):
            model.dictationState = .failed(message)
            model.dictationStatusMessage = message
            model.dictationShowsCartesiaNotice = false
        case .idle:
            model.dictationState = .idle
            model.dictationStatusMessage = nil
            model.dictationShowsCartesiaNotice = false
            model.dictationCanRetry = false
            clearDictationTarget(if: id)
        }
    }

    /// Cancels any active dictation synchronously for quit. The controller's
    /// cancel stops capture hardware before returning.
    func cancelDictationForTermination() {
        cancelAllDictation()
    }

    private func startDictation(for id: UUID) {
        guard !isImporting,
              isWritable,
              let dictation,
              let window = windows[id],
              let note = store.note(id: id), note.trashedAt == nil,
              window.model.isEditable
        else { return }
        if let current = dictationTargetID, current != id {
            cancelDictation(for: current)
        }
        dictationStartTask?.cancel()
        dictationTargetID = id
        dictationTargetModel = window.model
        window.model.dictationStatusMessage = nil
        window.model.dictationShowsCartesiaNotice = false
        window.model.dictationCanRetry = false
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            guard self.dictationTargetID == id, let dictation = self.dictation else { return }
            await dictation.start()
        }
        dictationStartTask = task
    }

    private func stopDictation(for id: UUID) {
        guard dictationTargetID == id, let dictation else { return }
        Task { @MainActor [weak self] in
            await dictation.stop()
            guard let self else { return }
            guard self.dictationTargetID == id else { return }
            if case let .failed(message) = dictation.state {
                if let model = self.dictationTargetModel {
                    let retryable = dictation as? any RetryableDictationControlling
                    model.dictationState = .failed(message)
                    model.dictationStatusMessage = message
                    model.dictationCanRetry = retryable?.canRetryLocal ?? model.dictationCanRetry
                    model.dictationShowsCartesiaNotice = false
                }
                return
            }
            if let model = self.dictationTargetModel {
                model.dictationState = .idle
                model.dictationStatusMessage = nil
                model.dictationShowsCartesiaNotice = false
                model.dictationCanRetry = false
            }
            self.clearDictationTarget(if: id)
        }
    }

    private func cancelDictation(for id: UUID) {
        guard dictationTargetID == id else { return }
        let model = dictationTargetModel
        (dictation as? any RetryableDictationControlling)?.dismissRetry()
        dictation?.cancel()
        if dictationTargetID == id {
            clearDictationTarget(if: id)
        }
        model?.dictationState = .idle
        model?.dictationStatusMessage = nil
        model?.dictationShowsCartesiaNotice = false
        model?.dictationCanRetry = false
    }

    private func cancelAllDictation() {
        dictationStartTask?.cancel()
        dictationStartTask = nil
        let model = dictationTargetModel
        (dictation as? any RetryableDictationControlling)?.dismissRetry()
        dictation?.cancel()
        model?.dictationState = .idle
        model?.dictationStatusMessage = nil
        model?.dictationShowsCartesiaNotice = false
        model?.dictationCanRetry = false
        dictationTargetID = nil
        dictationTargetModel = nil
    }

    private func clearDictationTarget(if id: UUID? = nil) {
        if let id, dictationTargetID != id { return }
        dictationTargetModel?.dictationShowsCartesiaNotice = false
        dictationTargetModel?.dictationCanRetry = false
        dictationTargetID = nil
        dictationTargetModel = nil
        dictationStartTask?.cancel()
        dictationStartTask = nil
    }

    private func retryDictation(for id: UUID) {
        guard !isImporting,
              isWritable,
              dictationTargetID == id,
              let window = windows[id],
              let note = store.note(id: id), note.trashedAt == nil,
              let model = dictationTargetModel, window.model === model,
              model.dictationCanRetry,
              let retryable = dictation as? any RetryableDictationControlling
        else { return }
        model.dictationCanRetry = false
        model.dictationShowsCartesiaNotice = false
        Task { @MainActor in
            await retryable.retryWithLocal()
        }
    }

    private func dismissDictationRetry(for id: UUID) {
        guard dictationTargetID == id else { return }
        (dictation as? any RetryableDictationControlling)?.dismissRetry()
        dictationTargetModel?.dictationCanRetry = false
    }

    private func typeInstead(for id: UUID) {
        guard let model = windows[id]?.model else { return }
        if model.dictationCanRetry {
            dismissDictationRetry(for: id)
        }
        model.dictationStatusMessage = nil
        model.focusRequest += 1
    }

    /// Re-reads every open note's look after a skin, accessibility or workspace change.
    func refreshThemes() {
        for (id, controller) in windows {
            guard let note = store.note(id: id) else { continue }
            applyAppearance(of: note, to: controller)
        }
        layout()
    }

    private func applyAppearance(of note: Note, to controller: NoteWindowController) {
        let themes = skins.themes(for: note)
        controller.model.appearance = note.appearance
        guard themes != controller.model.themes else { return }
        controller.model.themes = themes
        controller.themesChanged()
    }

    /// Chooses a palette slot for one note, or the skin default with nil.
    private func setPaletteIndex(_ index: Int?, for id: UUID) {
        updateAppearance(id) { $0.paletteIndex = index }
    }

    private func setDecorationHidden(_ hidden: Bool, for id: UUID) {
        updateAppearance(id) { $0.hideDecoration = hidden }
    }

    private func updateAppearance(_ id: UUID, _ change: (inout NoteAppearance) -> Void) {
        guard !isImporting, let note = store.note(id: id) else { return }
        var appearance = note.appearance ?? NoteAppearance()
        change(&appearance)
        let stored: NoteAppearance? = appearance == NoteAppearance() ? nil : appearance
        commitDrafts()
        guard store.updateLayout(id: id, change: .appearance(stored)) else { return }
        didMutate()
        if let updated = store.note(id: id), let controller = windows[id] {
            applyAppearance(of: updated, to: controller)
        }
    }

    func start() {
        guard !started else { return }
        started = true
        monitor.onChange = { [weak self] in self?.layout() }
        permission.onChange { [weak self] in
            self?.monitor.permissionChanged()
            self?.onStatusChange?()
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
        _ = quit
        purgeExpiredTrash()
        startTabTracking()
        monitor.start()
        layout()
        if let problem = readOnlyProblem {
            showReadOnlyBanner(problem)
        } else if case let .recovered(backupURL) = store.outcome {
            showRecoveredBanner(backupURL)
        }
    }

    private func purgeExpiredTrash() {
        guard isWritable else { return }
        let cutoff = now().addingTimeInterval(-Self.trashRetentionPeriod)
        let candidates = store.notes.filter { ($0.trashedAt.map { $0 < cutoff } ?? false) && !$0.ephemeral }.map(\.id)
        guard store.purgeTrash(olderThan: cutoff, includingEphemeral: false) > 0 else { return }
        reportPurged(candidates)
        didMutate()
        onStatusChange?()
    }

    // MARK: State for the menu bar and Settings

    var isWritable: Bool { store.mode == .writable }

    var readOnlyProblem: String? {
        guard case .readOnly(let problem) = store.mode else { return nil }
        return NoteStore.StoreError.readOnly(problem).localizedDescription
    }

    var appName: String? { monitor.app?.name }

    var canCreateNote: Bool { isWritable && monitor.app != nil }

    /// The current app's notes, with open drafts committed so titles are current.
    func currentContextNotes() -> ContextNotes {
        commitDrafts()
        return OverlayPlanner.contextNotes(store.notes, context: monitor.context)
    }

    // MARK: Library bridge

    /// Registers a Library observer and returns its removal token. The callback runs
    /// after a note or workspace mutation, alongside the legacy `onLibraryChange`.
    @discardableResult
    func addLibraryObserver(_ observer: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        libraryObservers[token] = observer
        return token
    }

    func removeLibraryObserver(_ token: UUID) {
        libraryObservers.removeValue(forKey: token)
    }

    /// The number of currently registered Library observers, for tests and diagnostics.
    var libraryObserverCount: Int { libraryObservers.count }

    private func notifyLibraryChange() {
        onLibraryChange?()
        // Snapshot the callbacks so an observer may remove itself while being called.
        for observer in Array(libraryObservers.values) {
            observer()
        }
    }

    /// Read-only Library snapshots. Ephemeral notes are overlay-only until Step 7b.
    var libraryNotes: [Note] {
        store.notes.filter { !$0.ephemeral }
    }

    var libraryWorkspaces: [WorkspaceRecord] {
        store.workspaces
    }

    private func libraryNoteForMutation(id: UUID) -> Note? {
        guard !isImporting, isWritable, let note = store.note(id: id), !note.ephemeral else { return nil }
        return note
    }

    private func finishLibraryMutation(changed: Bool, draftsChanged: Bool, relayout: Bool = false) {
        guard changed || draftsChanged else { return }
        didMutate()
        if changed && relayout { layout() }
    }

    func updateLibraryText(id: UUID, text: String) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateContent(id: id, change: .text(text), now: now())
        if changed {
            // A stale overlay draft must not replace the Library's newer text.
            windows[id]?.model.setTextSilently(text)
            acknowledgeRestore(id)
        }
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged)
    }

    /// Replaces a note's anchor and clears any tab binding. A nil workspace clears the
    /// override so the anchor decides the workspace (Inbox only when there is no anchor);
    /// a workspace ID must already exist.
    func setLibraryAttachment(id: UUID, anchor: Anchor?, workspace: UUID?) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        if let workspace, !store.workspaces.contains(where: { $0.id == workspace }) { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateContent(
            id: id,
            changes: [
                .attachment(anchor: anchor, tab: nil),
                .workspaceOverride(workspace),
            ],
            now: now()
        )
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    /// Sets only a note's workspace override; the anchor and any tab binding stay. A nil
    /// workspace clears the override; a workspace ID must already exist.
    func setLibraryWorkspace(id: UUID, workspace: UUID?) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        if let workspace, !store.workspaces.contains(where: { $0.id == workspace }) { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateContent(id: id, change: .workspaceOverride(workspace), now: now())
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    /// Library demote: binds an anchored note to the last verified Chrome tab and keeps
    /// its anchor, so its workspace doesn't move. A content edit, like the overlay's.
    func attachLibraryNoteToLastTab(id: UUID) {
        guard let note = libraryNoteForMutation(id: id), note.trashedAt == nil, note.tab == nil, note.anchor != nil,
              let target = lastVerifiedLiveTab(),
              let binding = TabBindingReconciler.binding(for: target.ref, tab: target.tab) else { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateContent(id: id, change: .attachment(anchor: note.anchor, tab: binding), now: now())
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    /// Replaces page anchors in one mutation and one queued save, for converting notes
    /// off a query key. Returns the number of notes changed; nothing changes while the
    /// store is read-only or an import owns it.
    @discardableResult
    func applyAnchorRewrites(_ rewrites: [QueryRulesPane.AnchorRewrite]) -> Int {
        guard isWritable, !isImporting else { return 0 }
        let draftsChanged = commitDrafts()
        var changedCount = 0
        for rewrite in rewrites where libraryNoteForMutation(id: rewrite.noteID) != nil {
            if store.updateContent(id: rewrite.noteID, change: .anchor(rewrite.anchor), now: now()) {
                changedCount += 1
            }
        }
        finishLibraryMutation(changed: changedCount > 0, draftsChanged: draftsChanged, relayout: true)
        return changedCount
    }

    func setPinned(id: UUID, pinned: Bool) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateLayout(id: id, change: .pinnedAt(pinned ? now() : nil))
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged)
    }

    func setHidden(id: UUID, hidden: Bool) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        if hidden { cancelDictation(for: id) }
        let draftsChanged = commitDrafts()
        let changed = store.updateLayout(id: id, change: .hidden(hidden))
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    func setExcludedFromAgent(id: UUID, excluded: Bool) {
        guard libraryNoteForMutation(id: id) != nil else { return }
        let draftsChanged = commitDrafts()
        let changed = store.updateLayout(id: id, change: .excludedFromAgent(excluded))
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged)
    }

    /// Library Trash has no overlay panel, so it deliberately shows no Undo toast.
    /// The overlay menu keeps its existing 10-second Undo path.
    func trashLibraryNote(id: UUID) {
        guard let note = libraryNoteForMutation(id: id), note.trashedAt == nil else { return }
        cancelDictation(for: id)
        let draftsChanged = commitDrafts()
        let changed = store.trash(id: id, now: now())
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    func restoreLibraryNote(id: UUID) {
        guard let note = libraryNoteForMutation(id: id), note.trashedAt != nil else { return }
        let draftsChanged = commitDrafts()
        let changed = store.restore(id: id)
        finishLibraryMutation(changed: changed, draftsChanged: draftsChanged, relayout: true)
    }

    /// Permanently removes the given trashed non-ephemeral notes and returns the count.
    /// IDs that were restored or newly trashed after the confirmation are not included.
    @discardableResult
    func emptyTrash(ids: Set<UUID>) -> Int {
        guard isWritable, !isImporting else { return 0 }
        let draftsChanged = commitDrafts()
        let candidates = store.notes.filter { ids.contains($0.id) && $0.trashedAt != nil && !$0.ephemeral }.map(\.id)
        let removed = store.purgeTrash(ids: ids, includingEphemeral: false)
        if removed > 0 { reportPurged(candidates) }
        finishLibraryMutation(changed: removed > 0, draftsChanged: draftsChanged, relayout: removed > 0)
        return removed
    }

    private func reportPurged(_ candidates: [UUID]) {
        let purged = candidates.filter { store.note(id: $0) == nil }
        if !purged.isEmpty { onNotesPurged?(purged) }
    }

    /// Creates an anchorless, tabless note for the Inbox or a workspace. This does not
    /// require a current app context, unlike `newNote()`.
    func createLibraryNote(destination: LibraryDestination) -> UUID? {
        guard isWritable, !isImporting else { return nil }

        var newWorkspace: WorkspaceRecord?
        var workspaceOverride: UUID?
        switch destination {
        case .inbox:
            break
        case .record(let id):
            guard store.workspaces.contains(where: { $0.id == id }) else { return nil }
            workspaceOverride = id
        case .workspace(let key):
            if let existing = store.workspaces
                .filter({ $0.keys.contains(key) })
                .min(by: { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }) {
                workspaceOverride = existing.id
            } else {
                let record = WorkspaceRecord(keys: [key], createdAt: now())
                newWorkspace = record
                workspaceOverride = record.id
            }
        }

        let draftsChanged = commitDrafts()
        let createdAt = now()
        let note = Note(
            workspaceOverride: workspaceOverride,
            frame: NoteFrame(),
            placement: .screen,
            createdAt: createdAt,
            updatedAt: createdAt
        )
        guard store.add(note, workspace: newWorkspace) else {
            if draftsChanged { didMutate() }
            return nil
        }
        didMutate()
        return note.id
    }

    /// Builds and applies one workspace edit, saving once. Returns where a selection
    /// on the edited workspace should go, or nil if nothing was applied.
    func applyWorkspaceEdit(
        _ make: ([WorkspaceRecord], [Note], Date) throws -> WorkspaceEdit
    ) -> WorkspaceDestination? {
        guard isWritable, !isImporting else { return nil }
        let draftsChanged = commitDrafts()
        do {
            let date = now()
            let edit = try make(store.workspaces, store.notes, date)
            let before = store.mutationGeneration
            try store.apply(edit, now: date)
            finishLibraryMutation(
                changed: store.mutationGeneration != before,
                draftsChanged: draftsChanged
            )
            return edit.destination
        } catch {
            finishLibraryMutation(changed: false, draftsChanged: draftsChanged)
            return nil
        }
    }

    // MARK: Import

    /// Applies a validated import as one serialized transaction.
    ///
    /// Competing Library and overlay mutations are rejected while it runs. Drafts are
    /// committed first, the current state is flushed, and only then is a candidate built
    /// from the freshly captured notes/workspaces and generation. The gate creates the
    /// pre-import backup and writes the candidate on its serial queue; memory is
    /// published only for the exact acknowledgement. A failure leaves memory and the
    /// existing notes file untouched, and an edit that lands before the barrier stays in
    /// the candidate rather than being dropped.
    @discardableResult
    func importNotes(_ plan: ImportPlan) async throws -> ImportPlan.Summary {
        if case .readOnly(let problem) = store.mode {
            let error = NoteStore.StoreError.readOnly(problem)
            importState = .failed(error.localizedDescription)
            throw error
        }
        guard !isImporting else {
            throw NoteStore.StoreError.staleImportGeneration(
                expected: store.committedGeneration,
                found: store.mutationGeneration
            )
        }

        // Dictation is blocked while the import owns the store, and any active
        // session is cancelled synchronously before the first suspension point.
        cancelAllDictation()

        // The Library keeps its own editor draft; commit it before the freeze, since
        // Library mutations are rejected once the import starts.
        commitLibraryDrafts?()

        isImporting = true
        importState = .importing
        // Layout requests dropped while importing are replayed on every exit. The
        // success path ends the import itself before refreshing.
        defer {
            if isImporting {
                isImporting = false
                cancelAllDictation()
                layout()
                replayDeferredTabWork()
            }
        }

        do {
            // Overlay drafts are committed in the same step as the quit path, then the
            // editors are frozen: layout() cannot refresh them while importing.
            _ = commitDrafts(force: true)
            for controller in windows.values {
                controller.model.isEditable = false
                controller.model.dictationAvailable = false
            }

            let barrier = store.saveRequest()
            _ = try await barrier.flush()
            saveSucceeded(barrier.generation)

            // Capture after the barrier so the candidate includes everything durable.
            let request = store.prepareImport(plan)
            let receipt = try await request.commit()
            guard receipt.generation == request.generation,
                  receipt.generation == store.committedGeneration,
                  store.publishImport(receipt) else {
                throw NoteStore.StoreError.staleImportGeneration(
                    expected: request.generation,
                    found: store.committedGeneration
                )
            }

            let result = ImportResult(
                summary: plan.summary,
                backupURL: receipt.backupURL,
                generation: receipt.generation
            )
            // Refresh quit, status and latest-save bookkeeping for the new generation.
            saveSucceeded(receipt.generation)
            quit.noteMutation(generation: store.mutationGeneration)
            _ = currentSaveRequest()
            autosave.schedule()
            isImporting = false
            layout()
            replayDeferredTabWork()
            notifyLibraryChange()
            onStatusChange?()
            importState = .succeeded(result)
            return plan.summary
        } catch {
            importState = .failed(error.localizedDescription)
            throw error
        }
    }

    // MARK: Note actions

    func newNote() {
        guard !isImporting else { return }
        guard isWritable else {
            NSSound.beep()
            if let problem = readOnlyProblem { showReadOnlyBanner(problem) }
            return
        }
        guard let app = monitor.app else {
            NSSound.beep()
            return
        }
        commitDrafts()

        let window = monitor.windowFrame
        let screens = Self.visibleScreens(preferring: window.map { CGPoint(x: $0.midX, y: $0.midY) } ?? Self.mouseLocation)
        let occupied = windows.values.map { Geometry.topLeftRect(fromAppKit: $0.visualFrame, primaryScreenHeight: Self.primaryScreenHeight) }
        let absolute = OverlayPlanner.newNoteFrame(window: window, screens: screens, occupied: occupied)
        let placement = OverlayPlanner.placement(window: window)
        // A known Chrome page defaults to "This page", a Chrome tab without a page
        // identity to "Just this tab"; everywhere else, "This app".
        let first = monitor.context.flatMap { NoteScope.choices(for: $0).first }
        var anchor = first?.anchor
        var tab: TabBinding?
        if first?.choice == .thisTab { tab = currentTabBinding() }
        if anchor == nil, tab == nil { anchor = .app(bundleID: app.bundleID) }
        let note = Note(
            anchor: anchor,
            tab: tab,
            // The creation page decides a tab note's workspace (decision 27: local only).
            source: tab.map { NoteSource(url: $0.lastURL, title: $0.lastTitle) },
            frame: Geometry.storedFrame(absolute: absolute, placement: placement, window: window),
            placement: placement
        )
        guard store.add(note) else { return }
        didMutate()
        layout()

        guard let controller = windows[note.id] else { return }
        controller.model.dictationAvailable = isWritable && dictation != nil
        controller.focus()
        if !permission.isTrusted, !onboardingShown {
            onboardingShown = true
            permission.showOnboarding(near: controller.visualFrame)
        }
    }

    /// Shows a note from the menu bar: unhides and expands it, then focuses it.
    func show(_ id: UUID) {
        guard !isImporting else { return }
        commitDrafts()
        var changed = store.updateLayout(id: id, change: .hidden(false))
        changed = store.updateLayout(id: id, change: .collapsed(false)) || changed
        if changed { didMutate() }
        layout()
        windows[id]?.focus()
    }

    func showAllHidden() {
        guard !isImporting else { return }
        var changed = false
        for note in currentContextNotes().hidden {
            changed = store.updateLayout(id: note.id, change: .hidden(false)) || changed
        }
        if changed { didMutate() }
        layout()
    }

    private func toggleCollapsed(_ id: UUID) {
        guard !isImporting else { return }
        commitDrafts()
        guard let note = store.note(id: id),
              store.updateLayout(id: id, change: .collapsed(!note.collapsed)) else { return }
        didMutate()
        layout()
    }

    private func hideHere(_ id: UUID) {
        guard !isImporting else { return }
        cancelDictation(for: id)
        commitDrafts()
        guard store.updateLayout(id: id, change: .hidden(true)) else { return }
        didMutate()
        layout()
    }

    private func trash(_ id: UUID) {
        guard !isImporting else { return }
        cancelDictation(for: id)
        commitDrafts()
        let frame = windows[id]?.visualFrame
        guard store.trash(id: id) else { return }
        didMutate()
        layout()
        toasts[id]?.close()
        toasts[id] = UndoToast(
            at: frame.map { NSPoint(x: $0.minX, y: $0.maxY) },
            undo: { [weak self] in self?.undoTrash(id) },
            closed: { [weak self] in self?.toasts[id] = nil }
        )
    }

    private func undoTrash(_ id: UUID) {
        guard !isImporting else { return }
        toasts.removeValue(forKey: id)?.close()
        guard store.restore(id: id) else { return }
        didMutate()
        layout()
    }

    /// ⌘Return or Esc: save now and give the keyboard back to the app.
    private func done(_ id: UUID) {
        autosave.cancel()
        saveNow()
        windows[id]?.panel.makeFirstResponder(nil)
        if let pid = monitor.app?.pid {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
    }

    /// Promote (tab to anchor) and demote (anchor to this tab) are content edits, so
    /// they add one revision. Demoting keeps the anchor, so the workspace doesn't move.
    private func changeScope(_ id: UUID, to choice: NoteScope.Choice) {
        guard !isImporting, isWritable, let note = store.note(id: id) else { return }
        commitDrafts()
        let change: NoteStore.ContentChange
        switch choice {
        case .anchor(let anchor):
            change = note.tab == nil ? .anchor(anchor) : .attachment(anchor: anchor, tab: nil)
        case .thisTab:
            guard note.tab == nil, let binding = currentTabBinding() else { return }
            change = .attachment(anchor: note.anchor, tab: binding)
        }
        guard store.updateContent(id: id, change: change, now: now()) else { return }
        didMutate()
        layout()
    }

    private func userLaidOut(_ id: UUID) {
        guard !isImporting else { return }
        guard let controller = windows[id], let note = store.note(id: id) else { return }
        let panel = Geometry.topLeftRect(fromAppKit: controller.visualFrame, primaryScreenHeight: Self.primaryScreenHeight)
        let frame = OverlayPlanner.storedFrame(forPanel: panel, note: note, window: monitor.windowFrame)
        guard store.updateLayout(id: id, change: .frame(frame)) else { return }
        didMutate()
    }

    // MARK: Overlays

    /// Shows the current app's notes where the planner puts them and closes the rest.
    func layout() {
        // Importing freezes the editor surfaces; closing or re-planning overlay
        // windows here would discard drafts that cannot be committed yet.
        guard !isImporting else { return }
        let window = monitor.windowFrame
        let context = monitor.context
        if let tab = context?.tab { tabs.lastVerifiedTab = tab }
        let scopes = context.map(NoteScope.choices(for:)) ?? []
        let screens = Self.visibleScreens(preferring: window.map { CGPoint(x: $0.midX, y: $0.midY) })
        let plans = OverlayPlanner.plan(
            notes: store.notes,
            context: context,
            window: window,
            screens: screens,
            collapsedHeight: collapsedHeight
        )

        let planned = Set(plans.map(\.noteID))
        let leaving = windows.keys.filter { !planned.contains($0) }
        if !leaving.isEmpty {
            for id in leaving { cancelDictation(for: id) }
            if commitDrafts() { autosave.schedule() }
            for id in leaving {
                windows.removeValue(forKey: id)?.close()
            }
        }

        for plan in plans {
            guard let note = store.note(id: plan.noteID) else { continue }
            let controller = overlayController(for: note)
            // A reused overlay may show a note that moved to a workspace with another skin.
            applyAppearance(of: note, to: controller)
            controller.model.collapsed = plan.collapsed
            controller.model.isEditable = isWritable && !isImporting
            controller.model.dictationAvailable = isWritable && !isImporting && dictation != nil
            let selected = NoteScope.index(of: note, in: scopes)
            if controller.model.scopes != scopes { controller.model.scopes = scopes }
            if controller.model.selectedScope != selected { controller.model.selectedScope = selected }
            let restored = TabBindingReconciler.isRestored(note.tab)
            if controller.model.restored != restored { controller.model.restored = restored }
            controller.apply(frame: Geometry.appKitRect(fromTopLeft: plan.frame, primaryScreenHeight: Self.primaryScreenHeight))
            controller.show()
        }
    }

    /// The tallest collapsed bar among all notes' skins, so the planner's bar height
    /// fits whichever skin a note uses.
    private var collapsedHeight: Double {
        store.notes.reduce(skins.themes().collapsedHeight) { max($0, skins.themes(for: $1).collapsedHeight) }
    }

    /// The overlay controller for a note, created on demand. The overlay layout uses
    /// this, and tests use it to verify that a Library edit syncs an open draft.
    func overlayController(for note: Note) -> NoteWindowController {
        windows[note.id] ?? makeWindow(for: note)
    }

    private func makeWindow(for note: Note) -> NoteWindowController {
        let id = note.id
        let model = NoteModel(id: id, text: note.text, collapsed: note.collapsed, isEditable: isWritable, themes: skins.themes(for: note))
        model.appearance = note.appearance
        model.onTextChange = { [weak self] in self?.autosave.schedule() }
        model.onToggleCollapsed = { [weak self] in self?.toggleCollapsed(id) }
        model.onHide = { [weak self] in self?.hideHere(id) }
        model.onTrash = { [weak self] in self?.trash(id) }
        model.onDone = { [weak self] in self?.done(id) }
        model.onSelectPalette = { [weak self] index in self?.setPaletteIndex(index, for: id) }
        model.onSetDecorationHidden = { [weak self] hidden in self?.setDecorationHidden(hidden, for: id) }
        model.onResizeEnded = { [weak self] in self?.userLaidOut(id) }
        model.onScope = { [weak self] choice in self?.changeScope(id, to: choice) }
        model.onKeepRestored = { [weak self] in self?.keepRestoredTab(id) }
        model.onMoveToClosedTabs = { [weak self] in self?.moveToClosedTabs(id) }
        model.dictationAvailable = isWritable && !isImporting && dictation != nil && model.isEditable
        model.startDictation = { [weak self] in self?.startDictation(for: id) }
        model.stopDictation = { [weak self] in self?.stopDictation(for: id) }
        model.cancelDictation = { [weak self] in self?.cancelDictation(for: id) }
        model.typeInstead = { [weak self] in self?.typeInstead(for: id) }
        model.retryDictation = { [weak self] in self?.retryDictation(for: id) }
        model.dismissRetry = { [weak self] in self?.dismissDictationRetry(for: id) }

        let controller = NoteWindowController(model: model, assets: assets)
        controller.onUserLayout = { [weak self] in self?.userLaidOut(id) }
        // Autosave on blur.
        controller.onResignKey = { [weak self] in self?.autosave.fireNow() }
        windows[id] = controller
        return controller
    }

    // MARK: Saving

    /// Commits drafts that differ from the store. Returns true if any did.
    /// Competing drafts stay in their editors while an import owns the store.
    @discardableResult
    private func commitDrafts(force: Bool = false) -> Bool {
        if isImporting, !force { return false }
        guard force || !isImporting else { return false }
        var changed = false
        for (id, controller) in windows where store.note(id: id)?.text != controller.model.text {
            if store.updateContent(id: id, change: .text(controller.model.text)) {
                changed = true
                // Editing a restored note accepts the restore.
                acknowledgeRestore(id)
            }
        }
        if changed {
            quit.noteMutation(generation: store.mutationGeneration)
            // An overlay edit becomes visible to an open Library as soon as it commits.
            notifyLibraryChange()
        }
        return changed
    }

    /// A workspace record changed outside the controller; save it like any other edit.
    func workspacesMutated() {
        didMutate()
    }

    func didMutate() {
        quit.noteMutation(generation: store.mutationGeneration)
        autosave.schedule()
        notifyLibraryChange()
    }

    private func currentSaveRequest() -> NoteStore.SaveRequest {
        let request = store.saveRequest()
        latestSave.request = request
        return request
    }

    /// Commits drafts and writes the newest state in the background.
    private func saveNow() {
        guard !isImporting else { return }
        commitDrafts()
        guard isWritable, store.hasUnsavedChanges else { return }
        let request = currentSaveRequest()
        Task { [weak self] in
            do {
                let generation = try await request.flush()
                self?.saveSucceeded(generation)
            } catch {
                self?.saveFailed(error, generation: request.generation)
            }
        }
    }

    func retrySave() {
        retryTask?.cancel()
        retryTask = nil
        saveNow()
    }

    private func saveSucceeded(_ generation: UInt64) {
        savedGeneration = max(savedGeneration, generation)
        quit.noteCommitted(generation: generation)
        guard let failed = failedGeneration, generation >= failed else { return }
        failedGeneration = nil
        failureCount = 0
        retryTask?.cancel()
        retryTask = nil
        saveFailure = nil
        banner.hide()
        onStatusChange?()
    }

    private func saveFailed(_ error: any Error, generation: UInt64) {
        // A newer state already reached the disk, so this failure is moot.
        guard generation > savedGeneration else { return }
        failureCount += 1
        failedGeneration = max(failedGeneration ?? 0, generation)
        let message = error.localizedDescription
        logger.error("Saving notes failed (attempt \(self.failureCount)): \(message, privacy: .public)")
        if saveFailure == nil {
            banner.show(
                title: "Webby couldn't save your notes",
                message: "\(message) Your notes are kept in memory and Webby keeps trying.",
                actions: [StatusBanner.Action(title: "Retry") { [weak self] in self?.retrySave() }]
            )
        }
        saveFailure = message
        onStatusChange?()

        retryTask?.cancel()
        let delay = SaveRetryBackoff.delay(afterFailures: failureCount)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// The store kept a copy of an unreadable file before starting empty. Say so
    /// instead of silently appearing to have lost the notes.
    private func showRecoveredBanner(_ backupURL: URL) {
        banner.show(
            title: "Webby couldn't read notes.json",
            message: "The unreadable file was kept. Webby started with an empty note list.",
            actions: [StatusBanner.Action(title: "Show Backup in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([backupURL])
            }]
        )
    }

    private func showReadOnlyBanner(_ problem: String) {
        let fileURL = store.fileURL
        banner.show(
            title: "Notes are read-only",
            message: "\(problem) New notes and editing are off until this is fixed.",
            actions: [StatusBanner.Action(title: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }]
        )
    }

    // MARK: Quit

    /// Answers `applicationShouldTerminate(_:)`: waits for the newest state to reach the
    /// disk, with the coordinator's 3 s synchronous fallback.
    ///
    /// Nothing after this point may wait for the main actor. While termination is
    /// pending AppKit runs a nested run loop, and when `terminate(_:)` was called from a
    /// main-queue block or main-actor job, the main queue can't drain until it returns.
    /// So drafts are committed here, the flush runs detached on the request captured
    /// now, and the reply is scheduled on the run loop, which the nested loop services.
    func terminationReply() -> NSApplication.TerminateReply {
        autosave.cancel()
        retryTask?.cancel()
        cancelAllDictation()
        commitDrafts()
        _ = currentSaveRequest()
        guard quit.plan().shouldWait else { return .terminateNow }

        let quit = quit
        Task.detached { [weak self] in
            let flushed = await quit.handleTermination()
            RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                MainActor.assumeIsolated {
                    var mayQuit = flushed
                    if !mayQuit, let self {
                        mayQuit = self.confirmQuitWithoutSaving()
                        if !mayQuit { self.retrySave() }
                    }
                    NSApp.reply(toApplicationShouldTerminate: mayQuit)
                }
            }
        }
        return .terminateLater
    }

    private func confirmQuitWithoutSaving() -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Webby couldn't save your latest changes"
        alert.informativeText = "If you quit now, changes since the last save are lost."
            + (saveFailure.map { "\n\n\($0)" } ?? "")
        alert.addButton(withTitle: "Keep Webby Open")
        let quitButton = alert.addButton(withTitle: "Quit Anyway")
        quitButton.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func makeQuitCoordinator() -> QuitFlushCoordinator {
        let latestSave = latestSave
        let readOnly = !isWritable
        let logger = logger
        // Every closure reads the request captured at termination; see `terminationReply()`.
        return QuitFlushCoordinator(
            flush: { try await latestSave.request.flush() },
            fallback: { try latestSave.request.commitNow() },
            isReadOnly: { readOnly },
            hasUnsavedChanges: { latestSave.request.isUnsaved },
            suddenTermination: { disable in
                if disable {
                    ProcessInfo.processInfo.disableSuddenTermination()
                } else {
                    ProcessInfo.processInfo.enableSuddenTermination()
                }
            },
            onOutcome: { outcome in
                logger.info("Quit flush: \(String(describing: outcome), privacy: .public)")
            }
        )
    }

    // MARK: Screens

    private static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    private static var mouseLocation: CGPoint {
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Visible screen frames in top-left coordinates, with the screen containing
    /// `point` first.
    private static func visibleScreens(preferring point: CGPoint?) -> [CGRect] {
        let frames = NSScreen.screens.map {
            Geometry.topLeftRect(fromAppKit: $0.visibleFrame, primaryScreenHeight: primaryScreenHeight)
        }
        guard let point, let index = frames.firstIndex(where: { $0.contains(point) }) else { return frames }
        var ordered = frames
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }
}

/// The newest save request, which the quit coordinator reads off the main thread.
private final class LatestSave: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NoteStore.SaveRequest

    init(_ request: NoteStore.SaveRequest) {
        value = request
    }

    var request: NoteStore.SaveRequest {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}
