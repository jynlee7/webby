import Foundation
internal import AVFAudio
import Testing
@testable import Webby
import WebbyCore
import WebbyVoice

private let dictationNow = Date(timeIntervalSince1970: 1_800_000_000)
private let dictationAppBundleID = "com.example.DictationApp"

private func makeTempDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WebbyDictation-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeNote(
    text: String = "",
    anchor: Anchor? = .app(bundleID: dictationAppBundleID)
) -> Note {
    Note(
        anchor: anchor,
        text: text,
        frame: NoteFrame(),
        placement: .screen,
        createdAt: dictationNow,
        updatedAt: dictationNow
    )
}

@MainActor
private final class FakeDictationController: DictationControlling, RetryableDictationControlling {
    var state: DictationController.State = .idle
    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onStateChange: (@MainActor (DictationController.State) -> Void)?

    var startCount = 0
    var stopCount = 0
    var cancelCount = 0
    var emitsRecording = true
    var stopState: DictationController.State?
    var stopCanRetry = false
    var canRetryLocal = false
    var retryWithLocalCount = 0
    var dismissRetryCount = 0

    func start() async {
        startCount += 1
        if emitsRecording {
            state = .recording
            onStateChange?(.recording)
        }
    }

    func stop() async {
        stopCount += 1
        guard let stopState else { return }
        state = stopState
        switch stopState {
        case let .failed(message):
            canRetryLocal = stopCanRetry
            onStateChange?(stopState)
            onError?(message)
        default:
            canRetryLocal = false
            onStateChange?(stopState)
        }
    }

    func cancel() {
        cancelCount += 1
        state = .idle
    }

    func retryWithLocal() async {
        retryWithLocalCount += 1
    }

    func dismissRetry() {
        dismissRetryCount += 1
        canRetryLocal = false
    }

    func emitText(_ text: String) {
        onText?(text)
    }

    func emitState(_ state: DictationController.State) {
        self.state = state
        onStateChange?(state)
    }

    func emitError(_ message: String) {
        onError?(message)
    }
}

@MainActor
private final class ConsentCapture: DictationCapturing {
    var isRunning = false
    var startCount = 0
    var stopCount = 0

    func startCapture() throws {
        startCount += 1
        isRunning = true
    }

    func stopCapture() {
        stopCount += 1
        isRunning = false
    }
}

private final class UnusedCartesiaClient: CartesiaSTTConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _connectCalls = 0
    private var _closeCalls = 0
    private var _stopCalls = 0
    private var _sendCalls = 0

    var connectCalls: Int { lock.withLock { _connectCalls } }
    var closeCalls: Int { lock.withLock { _closeCalls } }
    var stopCalls: Int { lock.withLock { _stopCalls } }
    var sendCalls: Int { lock.withLock { _sendCalls } }

    func connect() async throws {
        lock.withLock { _connectCalls += 1 }
    }

    func sendAudio(_ frame: PCMFrame) async throws {
        lock.withLock { _sendCalls += 1 }
    }

    func nextEvent() async throws -> STTEvent? { nil }

    func stopManual() async throws -> String {
        lock.withLock { _stopCalls += 1 }
        return ""
    }

    func close() async {
        lock.withLock { _closeCalls += 1 }
    }
}

@MainActor
private final class ConsentLocalRecognizer: DictationRecognizing {
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?
    var appendedCount = 0
    var cancelCount = 0
    var finishSegments: [SpeechSegment] = []

    func capability() -> SpeechCapability { .available }
    func start(generation: Int) async -> Result<Void, LocalSpeechError> { .success(()) }

    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        appendedCount += 1
        return true
    }

    func finish() async -> [SpeechSegment] {
        finishSegments
    }

    func cancel() {
        cancelCount += 1
    }
}

@MainActor
private final class ConsentProbe {
    var consentRequests = 0
    var keyReads = 0
    var keytermsCalls = 0
    var factoryCalls = 0
    var texts: [String] = []
    var errors: [String] = []
}

private final class DictationTestSecretStorage: SecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func read(account: String) throws -> String? {
        lock.withLock { values[account] }
    }

    func write(_ secret: String, account: String) throws {
        lock.withLock { values[account] = secret }
    }

    func delete(account: String) throws {
        lock.withLock { values[account] = nil }
    }
}

@MainActor
private struct DictationHarness {
    let directory: URL
    let store: NoteStore
    let permission: AccessibilityPermission
    let monitor: ContextMonitor
    let controller: NotesController
    let dictation: FakeDictationController

    func close() {
        controller.windows.values.forEach { $0.close() }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private func makeHarness(
    notes: [Note] = [],
    appBundleID: String = dictationAppBundleID,
    atomicWrite: @escaping @Sendable (Data, URL) throws -> Void = {
        try $0.write(to: $1, options: .atomic)
    }
) throws -> DictationHarness {
    let directory = try makeTempDirectory()
    let store = NoteStore(
        fileURL: directory.appendingPathComponent("notes.json"),
        atomicWrite: atomicWrite
    )
    for note in notes {
        #expect(store.add(note))
    }
    let dictation = FakeDictationController()
    let permission = AccessibilityPermission()
    let monitor = ContextMonitor(permission: permission)
    monitor.app = ContextMonitor.FrontApp(bundleID: appBundleID, pid: 1, name: "Dictation Test")
    let controller = NotesController(
        store: store,
        monitor: monitor,
        permission: permission,
        themes: .fallback,
        now: { dictationNow },
        dictation: dictation
    )
    return DictationHarness(
        directory: directory,
        store: store,
        permission: permission,
        monitor: monitor,
        controller: controller,
        dictation: dictation
    )
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<1_000 {
        if condition() {
            return
        }
        await Task.yield()
    }
}

private final class ImportSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        lock.lock()
        guard !signaled else {
            lock.unlock()
            return
        }
        signaled = true
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

private final class ImportGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func wait() {
        semaphore.wait()
    }

    func signal() {
        semaphore.signal()
    }
}

@MainActor
@Suite struct NotesControllerDictationTests {
    @Test func newNoteAndExistingOverlayExposeDictationWhenControllerIsAttached() throws {
        let existing = makeNote(text: "existing")
        let h = try makeHarness(notes: [existing])
        defer { h.close() }

        h.controller.layout()
        let existingModel = try #require(h.controller.windows[existing.id]?.model)
        #expect(existingModel.dictationAvailable)

        h.controller.newNote()
        let created = try #require(h.store.notes.first { $0.id != existing.id })
        let createdModel = try #require(h.controller.windows[created.id]?.model)
        #expect(createdModel.dictationAvailable)
    }

    @Test func dictationIsUnavailableWithoutAControllerAndOnAReadOnlyStore() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = makeNote(text: "note")

        let writable = NoteStore(fileURL: directory.appendingPathComponent("writable.json"))
        #expect(writable.add(note))
        let permission = AccessibilityPermission()
        let monitor = ContextMonitor(permission: permission)
        monitor.app = ContextMonitor.FrontApp(bundleID: dictationAppBundleID, pid: 1, name: "Example")
        let withoutDictation = NotesController(
            store: writable,
            monitor: monitor,
            permission: permission,
            themes: .fallback,
            now: { dictationNow }
        )
        defer { withoutDictation.windows.values.forEach { $0.close() } }
        withoutDictation.layout()
        let unwiredModel = try #require(withoutDictation.windows[note.id]?.model)
        #expect(!unwiredModel.dictationAvailable)

        let readOnlyURL = directory.appendingPathComponent("read-only.json")
        try Data(#"{"version":99,"notes":[],"workspaces":[]}"#.utf8).write(to: readOnlyURL)
        let readOnlyStore = NoteStore(fileURL: readOnlyURL)
        #expect(readOnlyStore.mode != .writable)
        let readOnlyDictation = FakeDictationController()
        let readOnlyPermission = AccessibilityPermission()
        let readOnlyMonitor = ContextMonitor(permission: readOnlyPermission)
        readOnlyMonitor.app = ContextMonitor.FrontApp(bundleID: dictationAppBundleID, pid: 1, name: "Example")
        let readOnlyController = NotesController(
            store: readOnlyStore,
            monitor: readOnlyMonitor,
            permission: readOnlyPermission,
            themes: .fallback,
            now: { dictationNow },
            dictation: readOnlyDictation
        )
        defer { readOnlyController.windows.values.forEach { $0.close() } }
        let readOnlyModel = readOnlyController.overlayController(for: note).model
        #expect(!readOnlyModel.isEditable)
        #expect(!readOnlyModel.dictationAvailable)
        readOnlyModel.startDictation()
        #expect(readOnlyDictation.startCount == 0)
    }

    @Test func startingDictationTargetsTheNoteAndSetsRecordingState() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        #expect(h.dictation.startCount == 1)
        #expect(model.dictationState == .recording)
        #expect(model.dictationStatusMessage == nil)
    }

    @Test func stopAndCancelForwardToTheDictationController() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        model.stopDictation()
        await waitUntil { h.dictation.stopCount == 1 && model.dictationState == .idle }

        #expect(h.dictation.stopCount == 1)
        #expect(h.dictation.cancelCount == 0)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 2 && model.dictationState == .recording }

        model.cancelDictation()
        #expect(h.dictation.cancelCount == 1)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)
    }

    @Test func finalTextRoutesThroughTheNoteAndCommitsLikeTyping() async throws {
        let original = makeNote(text: "Hello")
        let h = try makeHarness(notes: [original])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[original.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        h.dictation.emitText(" world")
        #expect(model.text == "Hello world")
        #expect(h.store.note(id: original.id)?.text == "Hello")

        h.controller.show(original.id)
        let stored = try #require(h.store.note(id: original.id))
        #expect(stored.text == "Hello world")
        #expect(stored.revision == original.revision + 1)
    }

    @Test func finalTextIsIgnoredForTrashedAndReadOnlyTargets() async throws {
        let trashedNote = makeNote(text: "trashed")
        let readOnlyNote = makeNote(text: "editable")
        let h = try makeHarness(notes: [trashedNote, readOnlyNote])
        defer { h.close() }
        h.controller.layout()

        let trashedModel = try #require(h.controller.windows[trashedNote.id]?.model)
        trashedModel.startDictation()
        await waitUntil { h.dictation.startCount == 1 && trashedModel.dictationState == .recording }
        #expect(h.store.trash(id: trashedNote.id, now: dictationNow))
        h.dictation.emitText(" ignored")
        #expect(trashedModel.text == "trashed")

        let readOnlyModel = try #require(h.controller.windows[readOnlyNote.id]?.model)
        readOnlyModel.startDictation()
        await waitUntil { h.dictation.startCount == 2 && readOnlyModel.dictationState == .recording }
        readOnlyModel.isEditable = false
        h.dictation.emitText(" ignored")
        #expect(readOnlyModel.text == "editable")
    }

    @Test func finalTextIsIgnoredWithoutATarget() throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        h.controller.receiveDictationText(" ignored")

        #expect(model.text == "note")
    }

    @Test func hidingAndTrashingTheTargetCancelDictation() async throws {
        let hiddenNote = makeNote(text: "hide")
        let trashedNote = makeNote(text: "trash")
        let h = try makeHarness(notes: [hiddenNote, trashedNote])
        defer { h.close() }
        h.controller.layout()

        let hiddenModel = try #require(h.controller.windows[hiddenNote.id]?.model)
        hiddenModel.startDictation()
        await waitUntil { h.dictation.startCount == 1 && hiddenModel.dictationState == .recording }
        hiddenModel.onHide()
        #expect(h.dictation.cancelCount == 1)
        #expect(hiddenModel.dictationState == .idle)
        #expect(h.store.note(id: hiddenNote.id)?.hidden == true)

        let trashedModel = try #require(h.controller.windows[trashedNote.id]?.model)
        trashedModel.startDictation()
        await waitUntil { h.dictation.startCount == 2 && trashedModel.dictationState == .recording }
        trashedModel.onTrash()
        #expect(h.dictation.cancelCount == 2)
        #expect(trashedModel.dictationState == .idle)
        #expect(h.store.note(id: trashedNote.id)?.trashedAt != nil)
    }

    @Test func libraryHideAndTrashAlsoCancelDictation() async throws {
        let hiddenNote = makeNote(text: "hide")
        let trashedNote = makeNote(text: "trash")
        let h = try makeHarness(notes: [hiddenNote, trashedNote])
        defer { h.close() }
        h.controller.layout()

        let hiddenModel = try #require(h.controller.windows[hiddenNote.id]?.model)
        hiddenModel.startDictation()
        await waitUntil { h.dictation.startCount == 1 && hiddenModel.dictationState == .recording }
        h.controller.setHidden(id: hiddenNote.id, hidden: true)
        #expect(h.dictation.cancelCount == 1)
        #expect(hiddenModel.dictationState == .idle)
        #expect(h.store.note(id: hiddenNote.id)?.hidden == true)

        let trashedModel = try #require(h.controller.windows[trashedNote.id]?.model)
        trashedModel.startDictation()
        await waitUntil { h.dictation.startCount == 2 && trashedModel.dictationState == .recording }
        h.controller.trashLibraryNote(id: trashedNote.id)
        #expect(h.dictation.cancelCount == 2)
        #expect(trashedModel.dictationState == .idle)
        #expect(h.store.note(id: trashedNote.id)?.trashedAt != nil)
    }

    @Test func leavingTheContextCancelsDictationAndIgnoresLateText() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        h.monitor.app = ContextMonitor.FrontApp(bundleID: "com.example.OtherApp", pid: 2, name: "Other")
        h.controller.layout()

        #expect(h.controller.windows[note.id] == nil)
        #expect(h.dictation.cancelCount == 1)
        #expect(model.dictationState == .idle)
        h.dictation.emitText(" late")
        #expect(model.text == "note")
    }

    @Test func startingDictationOnASecondNoteCancelsTheFirstTarget() async throws {
        let first = makeNote(text: "first")
        let second = makeNote(text: "second")
        let h = try makeHarness(notes: [first, second])
        defer { h.close() }
        h.controller.layout()
        let firstModel = try #require(h.controller.windows[first.id]?.model)
        let secondModel = try #require(h.controller.windows[second.id]?.model)

        firstModel.startDictation()
        await waitUntil { h.dictation.startCount == 1 && firstModel.dictationState == .recording }

        secondModel.startDictation()
        #expect(h.dictation.cancelCount == 1)
        #expect(firstModel.dictationState == .idle)
        await waitUntil { h.dictation.startCount == 2 && secondModel.dictationState == .recording }

        h.dictation.emitText("!")
        #expect(secondModel.text == "second!")
        #expect(firstModel.text == "first")

        firstModel.cancelDictation()
        #expect(h.dictation.cancelCount == 1)
    }

    @Test func importCancelsActiveDictationBlocksStartsAndRestoresAvailability() async throws {
        let candidateStarted = ImportSignal()
        let releaseCandidate = ImportGate()
        let h = try makeHarness(notes: [], atomicWrite: { data, destination in
            let directory = destination.deletingLastPathComponent()
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            if names.contains(where: { $0.hasPrefix("notes.pre-import-") }) {
                candidateStarted.signal()
                releaseCandidate.wait()
            }
            try data.write(to: destination, options: .atomic)
        })
        defer { h.close() }

        let existing = makeNote(text: "existing")
        #expect(h.store.add(existing))
        try h.store.save()
        h.controller.layout()
        let model = try #require(h.controller.windows[existing.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        let imported = makeNote(text: "imported", anchor: nil)
        let plan = ImportPlan(notesToAdd: [imported], workspacesToAdd: [], workspaceUpdates: [])
        let task = Task { try await h.controller.importNotes(plan) }
        await candidateStarted.wait()

        #expect(h.controller.isImporting)
        #expect(h.dictation.cancelCount == 1)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)
        #expect(!model.isEditable)
        #expect(!model.dictationAvailable)

        model.startDictation()
        await Task.yield()
        #expect(h.dictation.startCount == 1)

        releaseCandidate.signal()
        _ = try await task.value

        #expect(!h.controller.isImporting)
        #expect(model.isEditable)
        #expect(model.dictationAvailable)
    }

    @Test func cancelDictationForTerminationCancelsSynchronouslyWithNoDirtyNotes() async throws {
        let note = makeNote(text: "saved")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        try h.store.save()
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }
        #expect(!h.store.hasUnsavedChanges)

        h.controller.cancelDictationForTermination()

        #expect(h.dictation.cancelCount == 1)
        #expect(h.dictation.dismissRetryCount == 1)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)
    }

    @Test func errorAndStateCallbacksUpdateTheTargetAndIdleClearsTheMessage() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        h.dictation.emitState(.unavailable(.microphoneDenied))
        #expect(model.dictationState == .unavailable("microphoneDenied"))
        #expect(model.dictationStatusMessage == "microphoneDenied")

        h.dictation.emitError("Please allow microphone access.")
        #expect(model.dictationStatusMessage == "Please allow microphone access.")

        h.dictation.emitState(.failed("recognition failed"))
        #expect(model.dictationState == .failed("recognition failed"))
        #expect(model.dictationStatusMessage == "recognition failed")

        h.dictation.emitState(.stopping)
        #expect(model.dictationState == .stopping)
        #expect(model.dictationStatusMessage == nil)

        h.dictation.emitState(.recording)
        #expect(model.dictationState == .recording)

        h.dictation.emitState(.idle)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)
        h.dictation.emitText(" late")
        #expect(model.text == "note")
    }

    @Test func blurAutosaveDoesNotCancelActiveDictation() async throws {
        let note = makeNote(text: "start")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }

        // Losing focus fires an autosave but must leave the session and audio alone.
        h.controller.windows[note.id]?.onResignKey?()

        #expect(h.dictation.cancelCount == 0)
        #expect(h.dictation.stopCount == 0)
        #expect(model.dictationState == .recording)

        // Final text still appends to the committed editor text after the blur.
        h.dictation.emitText(" more")
        #expect(model.text == "start more")
    }

    @Test func cartesiaNoticeShowsOnlyWhileCartesiaIsActive() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)
        var usesCartesia = true
        h.controller.dictationIsUsingCartesia = { usesCartesia }

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }
        #expect(model.dictationShowsCartesiaNotice)
        #expect(DictationNotice.showsCartesiaNotice(
            isActive: model.isDictationActive,
            usesCartesia: model.dictationShowsCartesiaNotice
        ))

        h.dictation.emitState(.stopping)
        #expect(model.dictationShowsCartesiaNotice)
        h.dictation.emitState(.idle)
        #expect(!model.dictationShowsCartesiaNotice)
        #expect(!model.dictationCanRetry)

        usesCartesia = false
        model.startDictation()
        await waitUntil { h.dictation.startCount == 2 && model.dictationState == .recording }
        #expect(!model.dictationShowsCartesiaNotice)
        #expect(!DictationNotice.showsCartesiaNotice(
            isActive: model.isDictationActive,
            usesCartesia: model.dictationShowsCartesiaNotice
        ))
    }

    @Test func cartesiaFailureSetsRetryAndExplicitRetryRunsOnce() async throws {
        let note = makeNote(text: "start")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)
        h.controller.dictationIsUsingCartesia = { true }

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }
        h.dictation.emitText(" kept")
        #expect(model.text == "start kept")
        #expect(model.dictationShowsCartesiaNotice)

        h.dictation.emitState(.failed("connection lost"))
        h.controller.receiveDictationRetryState(true)
        #expect(model.dictationState == .failed("connection lost"))
        #expect(model.dictationCanRetry)
        #expect(!model.dictationShowsCartesiaNotice)
        #expect(DictationNotice.showsRetryActions(canRetry: model.dictationCanRetry, state: model.dictationState))

        model.retryDictation()
        model.retryDictation()
        await waitUntil { h.dictation.retryWithLocalCount == 1 }
        #expect(h.dictation.retryWithLocalCount == 1)
        #expect(!model.dictationCanRetry)
        #expect(model.text == "start kept")

        h.controller.receiveDictationRetryState(true)
        #expect(model.dictationCanRetry)
        model.dismissRetry()
        #expect(h.dictation.dismissRetryCount == 1)
        #expect(!model.dictationCanRetry)

        h.controller.receiveDictationRetryState(true)
        let focusBefore = model.focusRequest
        model.typeInstead()
        #expect(h.dictation.dismissRetryCount == 2)
        #expect(!model.dictationCanRetry)
        #expect(model.focusRequest == focusBefore + 1)
        #expect(model.dictationStatusMessage == nil)
        #expect(model.text == "start kept")
    }

    @Test func retryStateClearsOnSuccessCancelAndTargetLoss() async throws {
        let note = makeNote(text: "note")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)
        h.controller.dictationIsUsingCartesia = { true }

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }
        h.dictation.emitState(.failed("boom"))
        h.controller.receiveDictationRetryState(true)
        #expect(model.dictationCanRetry)
        h.dictation.emitState(.idle)
        #expect(!model.dictationCanRetry)
        #expect(!model.dictationShowsCartesiaNotice)
        h.dictation.emitText(" late")
        #expect(model.text == "note")

        model.startDictation()
        await waitUntil { h.dictation.startCount == 2 && model.dictationState == .recording }
        h.dictation.emitState(.failed("boom"))
        h.controller.receiveDictationRetryState(true)
        model.cancelDictation()
        #expect(!model.dictationCanRetry)
        #expect(model.dictationState == .idle)

        model.startDictation()
        await waitUntil { h.dictation.startCount == 3 && model.dictationState == .recording }
        h.dictation.emitState(.failed("boom"))
        h.controller.receiveDictationRetryState(true)
        let dismissBefore = h.dictation.dismissRetryCount
        model.onHide()
        #expect(!model.dictationCanRetry)
        #expect(h.dictation.dismissRetryCount == dismissBefore + 1)
        #expect(h.controller.dictationTargetNote == nil)
    }

    @Test func consentRequiredOffersSheetAndStartsLocalWithoutConnectingCartesia() async throws {
        let client = UnusedCartesiaClient()
        let probe = ConsentProbe()
        let session = CartesiaDictationSession(
            hasConsent: { false },
            keyLookup: {
                probe.keyReads += 1
                return CredentialValue(secret: "test-key")
            },
            keyterms: {
                probe.keytermsCalls += 1
                return ["Inbox"]
            },
            clientFactory: { _, _ in
                probe.factoryCalls += 1
                return client
            }
        )
        let capture = ConsentCapture()
        let recognizer = ConsentLocalRecognizer()
        let controller = DictationController(
            capture: capture,
            recognizer: recognizer,
            onText: { probe.texts.append($0) },
            onError: { probe.errors.append($0) },
            cartesia: session,
            onRequiresConsent: { probe.consentRequests += 1 }
        )

        await controller.start()

        #expect(controller.state == .recording)
        #expect(probe.consentRequests == 1)
        #expect(probe.keyReads == 1)
        #expect(probe.keytermsCalls == 0)
        #expect(probe.factoryCalls == 0)
        #expect(client.connectCalls == 0)
        #expect(client.sendCalls == 0)
        #expect(capture.startCount == 1)
        #expect(recognizer.appendedCount == 0)
        #expect(probe.errors.isEmpty)

        recognizer.finishSegments = [SpeechSegment(generation: 1, text: "local")]
        await controller.stop()

        #expect(controller.state == .idle)
        #expect(capture.stopCount == 1)
        #expect(probe.texts == ["local"])
        #expect(client.stopCalls == 0)
        #expect(client.sendCalls == 0)
        #expect(client.closeCalls == 0)
    }

    @Test func failedCartesiaStopRetainsRetryStateAndTargetUntilResolved() async throws {
        let note = makeNote(text: "start")
        let h = try makeHarness(notes: [note])
        defer { h.close() }
        h.controller.layout()
        let model = try #require(h.controller.windows[note.id]?.model)
        h.controller.dictationIsUsingCartesia = { true }

        model.startDictation()
        await waitUntil { h.dictation.startCount == 1 && model.dictationState == .recording }
        h.dictation.stopState = .failed("connection lost")
        h.dictation.stopCanRetry = true
        model.stopDictation()
        await waitUntil {
            h.dictation.stopCount == 1 && model.dictationState == .failed("connection lost")
        }

        #expect(model.dictationState == .failed("connection lost"))
        #expect(model.dictationStatusMessage == "connection lost")
        #expect(model.dictationCanRetry)
        #expect(!model.dictationShowsCartesiaNotice)
        #expect(h.controller.dictationTargetNote?.id == note.id)

        model.retryDictation()
        await waitUntil { h.dictation.retryWithLocalCount == 1 }
        #expect(h.dictation.retryWithLocalCount == 1)
        #expect(!model.dictationCanRetry)

        // A successful retry ends in idle and releases the retained target.
        h.dictation.emitState(.idle)
        #expect(model.dictationState == .idle)
        #expect(h.controller.dictationTargetNote == nil)

        // A later failed stop keeps the target for dismiss/type instead.
        h.dictation.stopState = nil
        model.startDictation()
        await waitUntil { h.dictation.startCount == 2 && model.dictationState == .recording }
        h.dictation.stopState = .failed("again")
        h.dictation.stopCanRetry = true
        model.stopDictation()
        await waitUntil { h.dictation.stopCount == 2 && model.dictationState == .failed("again") }
        #expect(model.dictationCanRetry)
        #expect(h.controller.dictationTargetNote?.id == note.id)

        let dismissBefore = h.dictation.dismissRetryCount
        model.dismissRetry()
        #expect(h.dictation.dismissRetryCount == dismissBefore + 1)
        #expect(!model.dictationCanRetry)
        #expect(h.controller.dictationTargetNote?.id == note.id)

        // Cancel still clears the failed target and retry state.
        h.dictation.stopState = nil
        model.startDictation()
        await waitUntil { h.dictation.startCount == 3 && model.dictationState == .recording }
        h.dictation.stopState = .failed("third")
        h.dictation.stopCanRetry = true
        model.stopDictation()
        await waitUntil { h.dictation.stopCount == 3 && model.dictationState == .failed("third") }
        #expect(model.dictationCanRetry)

        model.cancelDictation()
        #expect(h.dictation.cancelCount >= 1)
        #expect(model.dictationState == .idle)
        #expect(!model.dictationCanRetry)
        #expect(h.controller.dictationTargetNote == nil)
    }


    @Test func cartesiaSettingsKeytermsValidationAndConsentReview() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let settings = SettingsStore(fileURL: fileURL)
        let storage = DictationTestSecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let validator = CartesiaKeyValidator(transport: { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        })
        let voice = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)
        let consent = CartesiaConsentModel(settings: settings)

        #expect(!voice.keytermsEnabled)
        voice.setKeytermsEnabled(true)
        #expect(voice.keytermsEnabled)
        #expect(settings.settings.cartesiaKeytermsEnabled)

        voice.keyDraft = "  sk-cartesia-test  \n"
        await voice.saveKey()
        #expect(voice.hasKey)
        #expect(voice.keyDraft.isEmpty)
        #expect(voice.keyMessage == "Saved in your Keychain.")
        #expect(!voice.keyFailed)
        #expect(CartesiaSettingsText.saveKeyTitle(isValidating: false) == "Save & Validate")
        #expect(CartesiaSettingsText.saveKeyTitle(isValidating: true) == "Validating…")

        #expect(!consent.hasAcceptedConsent)
        #expect(CartesiaSettingsText.consentStatus(accepted: consent.hasAcceptedConsent) == "Consent not accepted")
        #expect(!consent.requestConsentIfNeeded())
        #expect(consent.isPresented)
        #expect(consent.accept())
        #expect(consent.hasAcceptedConsent)
        #expect(CartesiaSettingsText.consentStatus(accepted: consent.hasAcceptedConsent) == "Consent accepted")
        #expect(consent.requestConsentIfNeeded())
        #expect(!consent.isPresented)

        // Review reopens the sheet even after acceptance without revoking consent.
        consent.isPresented = true
        consent.cancel()
        #expect(!consent.isPresented)
        #expect(consent.hasAcceptedConsent)
    }
}
