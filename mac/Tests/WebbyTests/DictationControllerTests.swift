import Foundation
internal import AVFAudio
import Testing
import WebbyCore
import WebbyVoice
@testable import Webby

@MainActor
private final class EventLog {
    var entries: [String] = []
}

private final class Output: @unchecked Sendable {
    var texts: [String] = []
    var errors: [String] = []
    var consentRequests = 0
    var retryStates: [Bool] = []
}

private enum TestCaptureFailure: Error {
    case boom
}

private func makeTestBuffer(
    sampleRate: Double = 16_000,
    frames: Int,
    base: Float
) throws -> AVAudioPCMBuffer {
    let format = try #require(
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )
    )
    let buffer = try #require(
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
    )
    buffer.frameLength = AVAudioFrameCount(frames)
    let data = try #require(buffer.floatChannelData)
    for frame in 0..<frames {
        data[0][frame] = base + Float(frame)
    }
    return buffer
}

@MainActor
private final class FakeCapture: DictationCapturing {
    let log: EventLog
    private(set) var isRunning = false
    var startCount = 0
    var stopCount = 0
    var startError: Error?
    var onStartCapture: (() -> Void)?

    init(log: EventLog) {
        self.log = log
    }

    func startCapture() throws {
        startCount += 1
        log.entries.append("capture.start")
        if let startError {
            throw startError
        }
        isRunning = true
        onStartCapture?()
    }

    func stopCapture() {
        stopCount += 1
        log.entries.append("capture.stop")
        isRunning = false
    }
}

@MainActor
private final class FakeRecognizer: DictationRecognizing {
    let log: EventLog
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?

    var capabilityValue: SpeechCapability = .available
    var startResult: Result<Void, LocalSpeechError> = .success(())
    var holdsStart = false
    var startContinuations: [CheckedContinuation<Result<Void, LocalSpeechError>, Never>] = []
    var generations: [Int] = []

    var finishSegments: [SpeechSegment] = []
    var holdsFinish = false
    var finishContinuations: [CheckedContinuation<[SpeechSegment], Never>] = []
    var finishCount = 0
    var appendedValues: [[Float]] = []
    var onAppend: (() -> Void)?

    var capabilityCount = 0
    var cancelCount = 0

    init(log: EventLog) {
        self.log = log
    }

    func capability() -> SpeechCapability {
        capabilityCount += 1
        log.entries.append("capability")
        return capabilityValue
    }

    func start(generation: Int) async -> Result<Void, LocalSpeechError> {
        generations.append(generation)
        log.entries.append("recognizer.start")
        if holdsStart {
            return await withCheckedContinuation { continuation in
                startContinuations.append(continuation)
            }
        }
        return startResult
    }

    func resumeStart(_ result: Result<Void, LocalSpeechError>, at index: Int = 0) {
        let continuation = startContinuations.remove(at: index)
        continuation.resume(returning: result)
    }

    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        log.entries.append("recognizer.append")
        let frames = Int(buffer.frameLength)
        if let data = buffer.floatChannelData, buffer.format.channelCount > 0 {
            appendedValues.append(Array(UnsafeBufferPointer(start: data[0], count: frames)))
        } else {
            appendedValues.append([])
        }
        onAppend?()
        return true
    }

    func finish() async -> [SpeechSegment] {
        finishCount += 1
        log.entries.append("recognizer.finish")
        if holdsFinish {
            return await withCheckedContinuation { continuation in
                finishContinuations.append(continuation)
            }
        }
        return finishSegments
    }

    func resumeFinish(_ segments: [SpeechSegment], at index: Int = 0) {
        let continuation = finishContinuations.remove(at: index)
        continuation.resume(returning: segments)
    }

    func cancel() {
        cancelCount += 1
        log.entries.append("recognizer.cancel")
    }

    func emitFinal(_ text: String) {
        onFinalText?(text)
    }

    func emitError(_ error: LocalSpeechError) {
        onError?(error)
    }
}

private final class FakeSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var recordedDurations: [Duration] = []

    var pendingCount: Int {
        lock.withLock { continuations.count }
    }

    var durations: [Duration] {
        lock.withLock { recordedDurations }
    }

    func sleep(_ duration: Duration) async {
        let id = UUID()
        lock.withLock { recordedDurations.append(duration) }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    continuations[id] = continuation
                    return false
                }
                if cancelled {
                    continuation.resume()
                }
            }
        } onCancel: { [self] in
            let continuation = lock.withLock { continuations.removeValue(forKey: id) }
            continuation?.resume()
        }
    }

    func resumeAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let values = Array(continuations.values)
            continuations.removeAll()
            return values
        }
        for continuation in pending {
            continuation.resume()
        }
    }
}

@MainActor
private final class ManualSleeper {
    var continuations: [CheckedContinuation<Void, Never>] = []

    func sleep() async {
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func resumeFirst() {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        continuation.resume()
    }
}

private final class ControllerFakeClient: CartesiaSTTConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _connectError: Error?
    private var _sendError: Error?
    private var _stopResult: Result<String, Error> = .success("")
    private var _connectCalls = 0
    private var _closeCalls = 0
    private var _stopCalls = 0
    private var _sentFrames: [PCMFrame] = []
    private var pending: [Result<STTEvent?, Error>] = []
    private var waiters: [(id: UUID, continuation: CheckedContinuation<STTEvent?, Error>)] = []

    var connectError: Error? {
        get { lock.withLock { _connectError } }
        set { lock.withLock { _connectError = newValue } }
    }

    var sendError: Error? {
        get { lock.withLock { _sendError } }
        set { lock.withLock { _sendError = newValue } }
    }

    var stopResult: Result<String, Error> {
        get { lock.withLock { _stopResult } }
        set { lock.withLock { _stopResult = newValue } }
    }

    var connectCalls: Int { lock.withLock { _connectCalls } }
    var closeCalls: Int { lock.withLock { _closeCalls } }
    var stopCalls: Int { lock.withLock { _stopCalls } }
    var sentFrames: [PCMFrame] { lock.withLock { _sentFrames } }

    func enqueue(_ event: STTEvent?) {
        let waiter: CheckedContinuation<STTEvent?, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst().continuation
            }
            pending.append(.success(event))
            return nil
        }
        waiter?.resume(returning: event)
    }

    func connect() async throws {
        let error: Error? = lock.withLock {
            _connectCalls += 1
            return _connectError
        }
        if let error {
            throw error
        }
    }

    func sendAudio(_ frame: PCMFrame) async throws {
        let error = lock.withLock { _sendError }
        if let error {
            throw error
        }
        lock.withLock { _sentFrames.append(frame) }
    }

    func nextEvent() async throws -> STTEvent? {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<STTEvent?, Error>) in
                var immediate: Result<STTEvent?, Error>?
                lock.lock()
                if Task.isCancelled {
                    immediate = .failure(CancellationError())
                } else if !pending.isEmpty {
                    immediate = pending.removeFirst()
                } else {
                    waiters.append((id, continuation))
                }
                lock.unlock()
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let waiter: CheckedContinuation<STTEvent?, Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func stopManual() async throws -> String {
        let result: Result<String, Error> = lock.withLock {
            _stopCalls += 1
            return _stopResult
        }
        return try result.get()
    }

    func close() async {
        lock.withLock { _closeCalls += 1 }
    }
}

@MainActor
private final class ControllerProbe {
    var keyReads = 0
    var factoryCalls = 0
}

@MainActor
private func makeControllerCartesiaSession(
    client: ControllerFakeClient,
    consent: Bool = true,
    key: Result<CredentialValue?, Error> = .success(CredentialValue(secret: "test-key")),
    probe: ControllerProbe = ControllerProbe()
) -> CartesiaDictationSession {
    CartesiaDictationSession(
        hasConsent: { consent },
        keyLookup: {
            probe.keyReads += 1
            return try key.get()
        },
        keyterms: { [] },
        clientFactory: { _, _ in
            probe.factoryCalls += 1
            return client
        }
    )
}

@MainActor
private final class Harness {
    let log: EventLog
    let capture: FakeCapture
    let recognizer: FakeRecognizer
    let sleeper: FakeSleeper
    let output: Output
    let cartesia: CartesiaDictationSession?
    let controller: DictationController

    init(
        maxDuration: Duration = .seconds(120),
        ingress: AudioIngress? = nil,
        nextChunk: (@MainActor () -> AudioIngress.Chunk?)? = nil,
        cartesia: CartesiaDictationSession? = nil
    ) {
        let log = EventLog()
        let capture = FakeCapture(log: log)
        let recognizer = FakeRecognizer(log: log)
        let sleeper = FakeSleeper()
        let output = Output()

        self.log = log
        self.capture = capture
        self.recognizer = recognizer
        self.sleeper = sleeper
        self.output = output
        self.cartesia = cartesia
        self.controller = DictationController(
            capture: capture,
            recognizer: recognizer,
            ingress: ingress,
            nextChunk: nextChunk,
            maxDuration: maxDuration,
            sleep: { duration in await sleeper.sleep(duration) },
            onText: { text in output.texts.append(text) },
            onError: { message in output.errors.append(message) },
            cartesia: cartesia,
            onRequiresConsent: { output.consentRequests += 1 },
            onRetryStateChange: { output.retryStates.append($0) }
        )
    }
}

@MainActor
@Suite struct DictationControllerTests {
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1_000 {
            if condition() {
                return
            }
            await Task.yield()
        }
    }

    private func waitUntilEventually(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func startMovesThroughStatesAndStartsCaptureOnce() async {
        let h = Harness()
        h.recognizer.holdsStart = true

        let task = Task { await h.controller.start() }
        await waitUntil { h.recognizer.startContinuations.count == 1 }
        #expect(h.controller.state == .requestingPermission)
        #expect(h.capture.startCount == 0)

        var stateDuringPrepare: DictationController.State?
        h.capture.onStartCapture = {
            stateDuringPrepare = h.controller.state
        }

        h.recognizer.resumeStart(.success(()))
        await task.value

        #expect(stateDuringPrepare == .preparing)
        #expect(h.controller.state == .recording)
        #expect(h.controller.isRecording)
        #expect(h.capture.startCount == 1)
        #expect(h.capture.isRunning)
        #expect(h.recognizer.generations == [1])
        await waitUntil { h.sleeper.pendingCount == 1 }
        #expect(h.sleeper.durations == [.seconds(120)])

        h.controller.cancel()
    }

    @Test func unavailableCapabilityDoesNotStartRecognizerOrCapture() async {
        for error in [
            LocalSpeechError.microphoneDenied,
            .speechDenied,
            .unsupportedLocale,
            .onDeviceUnavailable,
        ] {
            let h = Harness()
            h.recognizer.capabilityValue = .unavailable(error)

            await h.controller.start()

            #expect(h.controller.state == .unavailable(error))
            #expect(!h.controller.isRecording)
            #expect(h.recognizer.capabilityCount == 1)
            #expect(h.recognizer.generations.isEmpty)
            #expect(h.capture.startCount == 0)
            #expect(h.sleeper.durations.isEmpty)
            #expect(h.output.errors == [String(describing: error)])
        }
    }

    @Test func startFailuresMapPermissionToUnavailableAndOthersToFailed() async {
        let cases: [(LocalSpeechError, DictationController.State)] = [
            (.microphoneDenied, .unavailable(.microphoneDenied)),
            (.restricted, .unavailable(.restricted)),
            (.unsupportedLocale, .unavailable(.unsupportedLocale)),
            (.recognitionFailed("bad"), .failed("recognitionFailed(\"bad\")")),
            (.alreadyRunning, .failed("alreadyRunning")),
        ]

        for (error, expected) in cases {
            let h = Harness()
            h.recognizer.startResult = .failure(error)

            await h.controller.start()

            #expect(h.controller.state == expected)
            #expect(h.capture.startCount == 0)
            #expect(h.capture.stopCount == 0)
            #expect(h.recognizer.generations == [1])
            #expect(h.output.errors == [String(describing: error)])
        }
    }

    @Test func startFromTerminalStateStartsANewSession() async {
        let h = Harness()
        h.recognizer.capabilityValue = .unavailable(.microphoneDenied)
        await h.controller.start()
        #expect(h.controller.state == .unavailable(.microphoneDenied))

        h.recognizer.capabilityValue = .available
        await h.controller.start()
        #expect(h.controller.state == .recording)
        #expect(h.capture.startCount == 1)
        #expect(h.recognizer.generations == [1])

        h.controller.cancel()
    }

    @Test func captureStartFailureCancelsRecognizerAndFails() async {
        let h = Harness()
        h.capture.startError = TestCaptureFailure.boom

        await h.controller.start()

        #expect(h.controller.state == .failed("boom"))
        #expect(!h.controller.isRecording)
        #expect(h.capture.startCount == 1)
        #expect(!h.capture.isRunning)
        #expect(h.recognizer.cancelCount == 1)
        #expect(h.recognizer.finishCount == 0)
        #expect(h.output.errors == ["boom"])
        #expect(h.sleeper.durations.isEmpty)
    }

    @Test func cancelDuringPermissionAwaitDoesNotStartCaptureOrRecord() async {
        let h = Harness()
        h.recognizer.holdsStart = true

        let task = Task { await h.controller.start() }
        await waitUntil { h.recognizer.startContinuations.count == 1 }
        #expect(h.controller.state == .requestingPermission)

        h.controller.cancel()
        #expect(h.controller.state == .idle)
        #expect(h.capture.startCount == 0)

        h.recognizer.resumeStart(.success(()))
        await task.value

        #expect(h.controller.state == .idle)
        #expect(!h.controller.isRecording)
        #expect(h.capture.startCount == 0)
        #expect(h.capture.stopCount == 0)
        #expect(h.recognizer.cancelCount == 1)
    }

    @Test func cancelDuringPreparingStopsStartedCaptureAndDoesNotRecord() async {
        let h = Harness()
        h.capture.onStartCapture = { [weak controller = h.controller] in
            controller?.cancel()
        }

        await h.controller.start()

        #expect(h.controller.state == .idle)
        #expect(!h.controller.isRecording)
        #expect(h.capture.startCount == 1)
        #expect(h.capture.stopCount == 1)
        #expect(!h.capture.isRunning)
        #expect(h.recognizer.cancelCount == 1)
        #expect(h.sleeper.durations.isEmpty)
    }

    @Test func cancelDuringRecordingStopsHardwareAndIgnoresLateCallbacks() async {
        let h = Harness()
        await h.controller.start()
        #expect(h.controller.state == .recording)

        let staleFinal = h.recognizer.onFinalText
        let staleError = h.recognizer.onError

        h.controller.cancel()

        #expect(h.controller.state == .idle)
        #expect(!h.controller.isRecording)
        #expect(!h.capture.isRunning)
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.cancelCount == 1)
        #expect(h.recognizer.finishCount == 0)

        staleFinal?("late")
        staleError?(.recognitionFailed("late"))
        h.recognizer.emitFinal("late")
        h.controller.handleFailure(.recognitionFailed("late"))

        #expect(h.controller.state == .idle)
        #expect(h.output.texts.isEmpty)
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.finishCount == 0)

        h.controller.cancel()
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.cancelCount == 1)
    }

    @Test func stopStopsCaptureBeforeFinishAndDeliversSegmentsInOrder() async {
        let h = Harness()
        await h.controller.start()
        let generation = h.recognizer.generations.last ?? 0
        h.recognizer.finishSegments = [
            SpeechSegment(generation: generation, text: "hello"),
            SpeechSegment(generation: generation, text: " world"),
        ]

        await h.controller.stop()

        #expect(h.controller.state == .idle)
        #expect(!h.controller.isRecording)
        #expect(!h.capture.isRunning)
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.finishCount == 1)
        #expect(h.output.texts == ["hello", " world"])

        let stopIndex = h.log.entries.firstIndex(of: "capture.stop")
        let finishIndex = h.log.entries.firstIndex(of: "recognizer.finish")
        #expect(stopIndex != nil)
        #expect(finishIndex != nil)
        if let stopIndex, let finishIndex {
            #expect(stopIndex < finishIndex)
        }
    }

    @Test func stopDoesNotDeliverLiveSegmentsTwice() async {
        let h = Harness()
        await h.controller.start()
        let generation = h.recognizer.generations.last ?? 0

        h.recognizer.emitFinal("hello")
        #expect(h.output.texts == ["hello"])
        #expect(h.controller.state == .recording)

        h.recognizer.finishSegments = [
            SpeechSegment(generation: generation, text: "hello"),
            SpeechSegment(generation: generation, text: " world"),
        ]
        await h.controller.stop()

        #expect(h.output.texts == ["hello", " world"])
        #expect(h.controller.state == .idle)
    }

    @Test func stopWhenIdleIsNoOpAndDuplicateStopIsIdempotent() async {
        let h = Harness()
        await h.controller.stop()
        #expect(h.controller.state == .idle)
        #expect(h.capture.stopCount == 0)
        #expect(h.recognizer.finishCount == 0)
        #expect(h.output.texts.isEmpty)

        await h.controller.start()
        h.recognizer.holdsFinish = true

        let task = Task { await h.controller.stop() }
        await waitUntil { h.recognizer.finishContinuations.count == 1 }
        #expect(h.controller.state == .stopping)

        await h.controller.stop()
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.finishCount == 1)

        let generation = h.recognizer.generations.last ?? 0
        h.recognizer.resumeFinish([SpeechSegment(generation: generation, text: "once")])
        await task.value

        #expect(h.controller.state == .idle)
        #expect(h.output.texts == ["once"])

        await h.controller.stop()
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.finishCount == 1)
    }

    @Test func cancelWhileStoppingDiscardsPendingSegments() async {
        let h = Harness()
        await h.controller.start()
        h.recognizer.holdsFinish = true

        let task = Task { await h.controller.stop() }
        await waitUntil { h.recognizer.finishContinuations.count == 1 }
        #expect(h.controller.state == .stopping)

        h.controller.cancel()
        #expect(h.controller.state == .idle)
        #expect(h.recognizer.cancelCount == 1)

        let generation = h.recognizer.generations.last ?? 0
        h.recognizer.resumeFinish([SpeechSegment(generation: generation, text: "discard")])
        await task.value

        #expect(h.controller.state == .idle)
        #expect(h.output.texts.isEmpty)
    }

    @Test func maxDurationTriggersStopForCurrentSession() async {
        let h = Harness(maxDuration: .seconds(30))
        await h.controller.start()
        await waitUntil { h.sleeper.pendingCount == 1 }
        #expect(h.sleeper.durations == [.seconds(30)])

        let generation = h.recognizer.generations.last ?? 0
        h.recognizer.finishSegments = [SpeechSegment(generation: generation, text: "limit")]
        h.sleeper.resumeAll()
        await waitUntil { h.controller.state == .idle }

        #expect(h.controller.state == .idle)
        #expect(h.capture.stopCount == 1)
        #expect(h.recognizer.finishCount == 1)
        #expect(h.output.texts == ["limit"])
    }

    @Test func maxDurationOnlyStopsCurrentTokenAfterRestart() async {
        let log = EventLog()
        let capture = FakeCapture(log: log)
        let recognizer = FakeRecognizer(log: log)
        let output = Output()
        let sleeper = ManualSleeper()
        let controller = DictationController(
            capture: capture,
            recognizer: recognizer,
            maxDuration: .seconds(30),
            sleep: { _ in await sleeper.sleep() },
            onText: { output.texts.append($0) },
            onError: { output.errors.append($0) }
        )

        await controller.start()
        await waitUntil { sleeper.continuations.count == 1 }
        controller.cancel()
        #expect(capture.stopCount == 1)

        await controller.start()
        await waitUntil { sleeper.continuations.count == 2 }
        #expect(controller.state == .recording)

        // Resume the cancelled first session's sleep. It must not stop the new one.
        sleeper.resumeFirst()
        await Task.yield()
        await Task.yield()
        #expect(controller.state == .recording)
        #expect(capture.stopCount == 1)
        #expect(recognizer.finishCount == 0)
        #expect(output.texts.isEmpty)

        let generation = recognizer.generations.last ?? 0
        recognizer.finishSegments = [SpeechSegment(generation: generation, text: "new")]
        sleeper.resumeFirst()
        await waitUntil { controller.state == .idle }

        #expect(controller.state == .idle)
        #expect(capture.stopCount == 2)
        #expect(recognizer.finishCount == 1)
        #expect(output.texts == ["new"])
    }

    @Test func restartAfterCancelUsesNewGenerationAndIgnoresStaleCallbacks() async {
        let h = Harness()
        await h.controller.start()
        let firstGeneration = h.recognizer.generations[0]
        let staleFinal = h.recognizer.onFinalText
        let staleError = h.recognizer.onError

        h.controller.cancel()
        await h.controller.start()

        #expect(h.recognizer.generations.count == 2)
        #expect(h.recognizer.generations[1] > firstGeneration)
        #expect(h.controller.state == .recording)
        #expect(h.capture.isRunning)
        #expect(h.capture.stopCount == 1)

        staleFinal?("stale")
        staleError?(.recognitionFailed("stale"))
        #expect(h.output.texts.isEmpty)
        #expect(h.controller.state == .recording)

        h.recognizer.emitFinal("fresh")
        #expect(h.output.texts == ["fresh"])
        #expect(h.controller.state == .recording)

        h.controller.cancel()
        #expect(h.capture.stopCount == 2)
    }

    @Test func committedTextIsNotRevokedByCancel() async {
        let h = Harness()
        await h.controller.start()
        let generation = h.recognizer.generations.last ?? 0
        h.recognizer.finishSegments = [
            SpeechSegment(generation: generation, text: "committed")
        ]
        await h.controller.stop()
        #expect(h.output.texts == ["committed"])

        await h.controller.start()
        h.recognizer.emitFinal("live")
        #expect(h.output.texts == ["committed", "live"])

        h.controller.cancel()
        #expect(h.output.texts == ["committed", "live"])
        #expect(h.controller.state == .idle)
    }

    @Test func recognizerErrorWhileRecordingStopsCaptureAndFails() async {
        let h = Harness()
        await h.controller.start()
        h.recognizer.emitFinal("before")

        h.recognizer.emitError(.recognitionFailed("bad"))

        #expect(h.controller.state == .failed("recognitionFailed(\"bad\")"))
        #expect(!h.controller.isRecording)
        #expect(h.capture.stopCount == 1)
        #expect(!h.capture.isRunning)
        #expect(h.recognizer.cancelCount == 1)
        #expect(h.output.texts == ["before"])
        #expect(h.output.errors == ["recognitionFailed(\"bad\")"])

        h.recognizer.emitFinal("late")
        #expect(h.output.texts == ["before"])
        #expect(h.controller.state == .failed("recognitionFailed(\"bad\")"))
    }

    @Test func recognizerPermissionErrorBecomesUnavailable() async {
        let h = Harness()
        await h.controller.start()

        h.recognizer.emitError(.microphoneDenied)

        #expect(h.controller.state == .unavailable(.microphoneDenied))
        #expect(h.capture.stopCount == 1)
        #expect(!h.capture.isRunning)
        #expect(h.recognizer.cancelCount == 1)
        #expect(h.output.errors == ["microphoneDenied"])
    }

    @Test func startResetsLatchedFailureFromPreviousSession() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
        )
        let h = Harness(ingress: ingress)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        let stale = try makeTestBuffer(frames: 2, base: 10)
        #expect(ingress.publish(stale))
        #expect(ingress.publish(stale))
        #expect(!ingress.publish(stale))
        #expect(ingress.failure == .overflow)

        h.controller.cancel()
        #expect(h.controller.state == .idle)
        #expect(ingress.pendingCount == 0)
        #expect(ingress.failure == .overflow)

        await h.controller.start()

        #expect(h.controller.state == .recording)
        #expect(ingress.failure == nil)
        let fresh = try makeTestBuffer(frames: 2, base: 30)
        #expect(ingress.publish(fresh))
        await waitUntilEventually { h.recognizer.appendedValues.count == 1 }
        #expect(h.recognizer.appendedValues == [[30, 31]])
        #expect(h.controller.state == .recording)

        h.controller.cancel()
    }

    @Test func newSessionDropsAudioQueuedAfterPreviousSession() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 4, maxFrames: 8, maxChannels: 1)
        )
        let h = Harness(ingress: ingress)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        h.controller.cancel()
        #expect(h.controller.state == .idle)

        let stale = try makeTestBuffer(frames: 2, base: 10)
        #expect(ingress.publish(stale))
        #expect(ingress.pendingCount == 1)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        #expect(ingress.pendingCount == 0)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(h.recognizer.appendedValues.isEmpty)

        let fresh = try makeTestBuffer(frames: 2, base: 40)
        #expect(ingress.publish(fresh))
        await waitUntilEventually { h.recognizer.appendedValues.count == 1 }
        #expect(h.recognizer.appendedValues == [[40, 41]])
        #expect(h.controller.state == .recording)

        h.controller.cancel()
    }

    @Test func cancelDiscardsQueuedIngressAudioWithoutAppending() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 4, maxFrames: 8, maxChannels: 1)
        )
        let h = Harness(ingress: ingress)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        let stale = try makeTestBuffer(frames: 2, base: 7)
        #expect(ingress.publish(stale))

        h.controller.cancel()

        #expect(h.controller.state == .idle)
        #expect(ingress.pendingCount == 0)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(h.recognizer.appendedValues.isEmpty)
        #expect(h.recognizer.finishCount == 0)

        await h.controller.start()
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(h.recognizer.appendedValues.isEmpty)
        h.controller.cancel()
    }

    @Test func stopDrainsQueuedIngressChunksInOrderBeforeFinish() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 4, maxFrames: 8, maxChannels: 1)
        )
        let h = Harness(ingress: ingress)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        let first = try makeTestBuffer(frames: 3, base: 10)
        let second = try makeTestBuffer(frames: 2, base: 20)
        #expect(ingress.publish(first))
        #expect(ingress.publish(second))

        await h.controller.stop()

        #expect(h.controller.state == .idle)
        #expect(ingress.pendingCount == 0)
        #expect(h.recognizer.appendedValues == [[10, 11, 12], [20, 21]])
        #expect(h.recognizer.finishCount == 1)
        let lastAppend = h.log.entries.lastIndex(of: "recognizer.append")
        let finish = h.log.entries.firstIndex(of: "recognizer.finish")
        #expect(lastAppend != nil)
        #expect(finish != nil)
        if let lastAppend, let finish {
            #expect(lastAppend < finish)
        }
    }

    @Test func stopDrainStopsWhenSessionIsInvalidated() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 4, maxFrames: 8, maxChannels: 1)
        )
        let h = Harness(ingress: ingress)

        await h.controller.start()
        let first = try makeTestBuffer(frames: 2, base: 10)
        let second = try makeTestBuffer(frames: 2, base: 20)
        #expect(ingress.publish(first))
        #expect(ingress.publish(second))
        h.recognizer.onAppend = {
            h.controller.cancel()
        }

        await h.controller.stop()

        #expect(h.controller.state == .idle)
        #expect(h.recognizer.appendedValues == [[10, 11]])
        #expect(h.recognizer.finishCount == 0)
        #expect(h.recognizer.cancelCount == 1)
        #expect(ingress.pendingCount == 0)
    }

    @Test func cartesiaConsentRequiredOffersSheetAndStartsLocalRecognition() async {
        let client = ControllerFakeClient()
        let probe = ControllerProbe()
        let session = makeControllerCartesiaSession(
            client: client,
            consent: false,
            probe: probe
        )
        let h = Harness(cartesia: session)

        await h.controller.start()

        #expect(h.controller.state == .recording)
        #expect(h.capture.startCount == 1)
        #expect(h.recognizer.generations == [1])
        #expect(h.output.consentRequests == 1)
        #expect(h.output.errors.isEmpty)
        #expect(probe.keyReads == 1)
        #expect(probe.factoryCalls == 0)
        #expect(client.connectCalls == 0)
        #expect(client.sentFrames.isEmpty)

        h.recognizer.finishSegments = [
            SpeechSegment(generation: 1, text: "local after decline")
        ]
        await h.controller.stop()

        #expect(h.controller.state == .idle)
        #expect(h.recognizer.finishCount == 1)
        #expect(h.output.texts == ["local after decline"])
        #expect(client.stopCalls == 0)
        #expect(client.sentFrames.isEmpty)
        #expect(client.closeCalls == 0)
    }

    @Test func cartesiaFallbackStopsLocalRecognizerWithoutTouchingCartesia() async throws {
        let scenarios: [(Result<CredentialValue?, Error>, Error?)] = [
            (.success(nil), nil),
            (
                .success(CredentialValue(secret: "test-key")),
                STTClientError.transportError("HTTP 401")
            ),
        ]

        for (key, connectError) in scenarios {
            let ingress = try AudioIngress(
                configuration: .init(slots: 8, maxFrames: 8_192, maxChannels: 1)
            )
            let client = ControllerFakeClient()
            client.connectError = connectError
            let session = makeControllerCartesiaSession(client: client, key: key)
            let h = Harness(ingress: ingress, cartesia: session)

            await h.controller.start()
            #expect(h.controller.state == .recording)
            #expect(h.recognizer.generations == [1])
            #expect(h.capture.startCount == 1)

            let buffer = try makeTestBuffer(sampleRate: 16_000, frames: 1_600, base: 0.1)
            #expect(ingress.publish(buffer))
            await waitUntilEventually { h.recognizer.appendedValues.count == 1 }
            #expect(h.recognizer.appendedValues.count == 1)
            #expect(client.sentFrames.isEmpty)

            h.recognizer.finishSegments = [
                SpeechSegment(generation: 1, text: "local transcript")
            ]
            await h.controller.stop()

            #expect(h.controller.state == .idle)
            #expect(h.capture.stopCount == 1)
            #expect(h.recognizer.finishCount == 1)
            #expect(h.output.texts == ["local transcript"])
            #expect(client.stopCalls == 0)
            #expect(client.sentFrames.isEmpty)
            if connectError == nil {
                #expect(client.closeCalls == 0)
            } else {
                #expect(client.closeCalls == 1)
            }
        }
    }

    @Test func cartesiaFallbackContinuesWithLocalRecognition() async {
        let scenarios: [(Result<CredentialValue?, Error>, Error?)] = [
            (.success(nil), nil),
            (
                .success(CredentialValue(secret: "test-key")),
                STTClientError.transportError("HTTP 401")
            ),
            (
                .success(CredentialValue(secret: "test-key")),
                STTClientError.transportError("network unreachable")
            ),
        ]

        for (key, connectError) in scenarios {
            let client = ControllerFakeClient()
            client.connectError = connectError
            let session = makeControllerCartesiaSession(client: client, key: key)
            let h = Harness(cartesia: session)

            await h.controller.start()

            #expect(h.controller.state == .recording)
            #expect(h.capture.startCount == 1)
            #expect(h.recognizer.generations == [1])
            #expect(h.output.texts.isEmpty)
            #expect(h.output.errors.isEmpty)
            h.controller.cancel()
        }
    }

    @Test func cartesiaFallbackLocalUnavailableOrDeniedOffersTyping() async {
        let unavailableSession = makeControllerCartesiaSession(
            client: ControllerFakeClient(),
            key: .success(nil)
        )
        let unavailable = Harness(cartesia: unavailableSession)
        unavailable.recognizer.capabilityValue = .unavailable(.microphoneDenied)

        await unavailable.controller.start()

        #expect(unavailable.controller.state == .unavailable(.microphoneDenied))
        #expect(unavailable.capture.startCount == 0)
        #expect(unavailable.recognizer.generations.isEmpty)
        #expect(unavailable.output.errors == ["microphoneDenied"])

        let deniedSession = makeControllerCartesiaSession(
            client: ControllerFakeClient(),
            key: .success(nil)
        )
        let denied = Harness(cartesia: deniedSession)
        denied.recognizer.startResult = .failure(.microphoneDenied)

        await denied.controller.start()

        #expect(denied.controller.state == .unavailable(.microphoneDenied))
        #expect(denied.capture.startCount == 0)
        #expect(denied.recognizer.generations == [1])
        #expect(denied.output.errors == ["microphoneDenied"])
    }

    @Test func cartesiaReadyConvertsSendsDeliversAndStops() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 8, maxFrames: 8_192, maxChannels: 1)
        )
        let client = ControllerFakeClient()
        let session = makeControllerCartesiaSession(client: client)
        let h = Harness(ingress: ingress, cartesia: session)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        #expect(h.capture.startCount == 1)
        #expect(h.recognizer.generations.isEmpty)

        let buffer = try makeTestBuffer(sampleRate: 16_000, frames: 1_600, base: 0.1)
        #expect(ingress.publish(buffer))
        await waitUntilEventually { client.sentFrames.count == 1 }
        #expect(client.sentFrames.count == 1)
        if let frame = client.sentFrames.first {
            #expect(frame.bytes.count == PCMFrame.byteCount)
            #expect(!frame.isPadded)
            #expect(frame.sequence == 0)
        }

        client.enqueue(.transcript(text: "hello", isFinal: true))
        await waitUntilEventually { h.output.texts == ["hello"] }
        #expect(h.output.texts == ["hello"])

        client.stopResult = .success(" done")
        await h.controller.stop()

        #expect(h.controller.state == .idle)
        #expect(h.capture.stopCount == 1)
        #expect(h.output.texts == ["hello", " done"])
        #expect(client.stopCalls == 1)
        #expect(!h.controller.canRetryLocal)
    }

    @Test func cartesiaMidstreamFailureKeepsTextAndRetryReplaysLocallyOnce() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 8, maxFrames: 8_192, maxChannels: 1)
        )
        let client = ControllerFakeClient()
        let session = makeControllerCartesiaSession(client: client)
        let h = Harness(ingress: ingress, cartesia: session)

        await h.controller.start()
        let buffer = try makeTestBuffer(sampleRate: 16_000, frames: 1_600, base: 0.1)
        #expect(ingress.publish(buffer))
        await waitUntilEventually { client.sentFrames.count == 1 }
        #expect(client.sentFrames.count == 1)

        client.enqueue(.transcript(text: "kept", isFinal: true))
        await waitUntilEventually { h.output.texts == ["kept"] }
        #expect(h.output.texts == ["kept"])

        client.enqueue(.error("boom"))
        await waitUntilEventually { h.controller.state == .failed("boom") }
        #expect(h.controller.state == .failed("boom"))
        #expect(h.capture.stopCount == 1)
        #expect(!h.capture.isRunning)
        #expect(h.output.texts == ["kept"])
        #expect(h.controller.canRetryLocal)
        #expect(h.controller.retryAvailable)
        #expect(h.recognizer.appendedValues.isEmpty)
        #expect(h.recognizer.generations.isEmpty)

        h.recognizer.finishSegments = [
            SpeechSegment(generation: 1, text: "kept more")
        ]
        await h.controller.retryWithLocal()

        #expect(h.controller.state == .idle)
        #expect(h.recognizer.generations == [1])
        #expect(h.recognizer.appendedValues.count == 1)
        #expect(h.output.texts == ["kept", " more"])
        #expect(!h.controller.canRetryLocal)
        #expect(h.capture.startCount == 1)
        #expect(h.capture.stopCount == 1)
        #expect(h.output.retryStates.last == false)
    }

    @Test func cartesiaRetryUnavailableKeepsFailedStateForTyping() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 8, maxFrames: 8_192, maxChannels: 1)
        )
        let client = ControllerFakeClient()
        let session = makeControllerCartesiaSession(client: client)
        let h = Harness(ingress: ingress, cartesia: session)

        await h.controller.start()
        let buffer = try makeTestBuffer(sampleRate: 16_000, frames: 1_600, base: 0.1)
        #expect(ingress.publish(buffer))
        await waitUntilEventually { client.sentFrames.count == 1 }
        client.enqueue(.error("boom"))
        await waitUntilEventually { h.controller.state == .failed("boom") }
        #expect(h.controller.canRetryLocal)

        h.recognizer.capabilityValue = .unavailable(.microphoneDenied)
        await h.controller.retryWithLocal()

        #expect(h.controller.state == .failed("microphoneDenied"))
        #expect(h.recognizer.generations.isEmpty)
        #expect(h.recognizer.appendedValues.isEmpty)
        #expect(h.capture.startCount == 1)
        #expect(h.output.errors.last == "microphoneDenied")
        #expect(h.controller.canRetryLocal)
    }

    @Test func cartesiaCancelClearsRetryAndIgnoresLateCallbacks() async throws {
        let ingress = try AudioIngress(
            configuration: .init(slots: 8, maxFrames: 8_192, maxChannels: 1)
        )
        let client = ControllerFakeClient()
        let session = makeControllerCartesiaSession(client: client)
        let h = Harness(ingress: ingress, cartesia: session)

        await h.controller.start()
        let buffer = try makeTestBuffer(sampleRate: 16_000, frames: 1_600, base: 0.1)
        #expect(ingress.publish(buffer))
        await waitUntilEventually { client.sentFrames.count == 1 }
        client.enqueue(.transcript(text: "kept", isFinal: true))
        await waitUntilEventually { h.output.texts == ["kept"] }
        client.enqueue(.error("boom"))
        await waitUntilEventually { h.controller.state == .failed("boom") }
        #expect(h.controller.canRetryLocal)

        h.controller.cancel()
        #expect(h.controller.state == .idle)
        #expect(!h.controller.canRetryLocal)
        #expect(session.takeRetryFrames().isEmpty)
        #expect(h.output.texts == ["kept"])

        client.enqueue(.transcript(text: "late", isFinal: true))
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(h.output.texts == ["kept"])
        #expect(h.controller.state == .idle)
    }

    @Test func cartesiaRestartIgnoresStaleSessionEvents() async {
        let firstClient = ControllerFakeClient()
        let secondClient = ControllerFakeClient()
        var created = 0
        let session = CartesiaDictationSession(
            hasConsent: { true },
            keyLookup: { CredentialValue(secret: "test-key") },
            keyterms: { [] },
            clientFactory: { _, _ in
                if created == 0 {
                    created += 1
                    return firstClient
                }
                return secondClient
            }
        )
        let h = Harness(cartesia: session)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        firstClient.enqueue(.transcript(text: "first", isFinal: true))
        await waitUntilEventually { h.output.texts == ["first"] }

        h.controller.cancel()
        #expect(h.controller.state == .idle)

        await h.controller.start()
        #expect(h.controller.state == .recording)
        #expect(secondClient.connectCalls == 1)

        firstClient.enqueue(.transcript(text: "stale", isFinal: true))
        secondClient.enqueue(.transcript(text: "second", isFinal: true))
        await waitUntilEventually { h.output.texts.count >= 2 }
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(h.output.texts == ["first", "second"])
        h.controller.cancel()
    }
}
