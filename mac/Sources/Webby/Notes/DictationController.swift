import Foundation
import AVFAudio
import WebbyVoice

/// Audio capture owned by a dictation session.
@MainActor
protocol DictationCapturing: AnyObject {
    var isRunning: Bool { get }
    func startCapture() throws
    func stopCapture()
}

extension AudioEngineHost: DictationCapturing {}

/// On-device speech recognition owned by a dictation session.
@MainActor
protocol DictationRecognizing: AnyObject {
    var onFinalText: ((String) -> Void)? { get set }
    var onError: ((LocalSpeechError) -> Void)? { get set }
    func capability() -> SpeechCapability
    func start(generation: Int) async -> Result<Void, LocalSpeechError>
    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool
    func finish() async -> [SpeechSegment]
    func cancel()
}

/// The app-wide dictation session, as used by `NotesController`.
@MainActor
protocol DictationControlling: AnyObject {
    var state: DictationController.State { get }
    var onText: ((String) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    var onStateChange: (@MainActor (DictationController.State) -> Void)? { get set }
    func start() async
    func stop() async
    func cancel()
}

/// App-side dictation state machine.
///
/// All state changes happen on the main actor. Every suspension is followed by
/// a session-token check so callbacks and results from a cancelled or failed
/// session cannot mutate a later one.
@MainActor
final class DictationController: DictationControlling {
    enum State: Equatable, Sendable {
        case idle
        case requestingPermission
        case preparing
        case recording
        case stopping
        case unavailable(LocalSpeechError)
        case failed(String)
    }

    private let capture: any DictationCapturing
    private let recognizer: any DictationRecognizing
    private let ingress: AudioIngress?
    private let nextChunk: @MainActor () -> AudioIngress.Chunk?
    private let hasAudioSource: Bool
    private let maxDuration: Duration
    private let sleep: @Sendable (Duration) async -> Void

    private(set) var state: State = .idle
    var isRecording: Bool { state == .recording }

    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?

    /// Invalidates callbacks and in-flight work. Incremented on start, cancel
    /// and terminal failures.
    private var token = 0
    /// The recognition generation passed to the recognizer. Incremented only
    /// when a new recognition session starts.
    private var generation = 0
    private var limitTask: Task<Void, Never>?
    private var pumpTask: Task<Void, Never>?
    /// Final segments already delivered live through `onFinalText`, so a stop
    /// does not deliver them a second time when `finish()` returns all of them.
    private var deliveredSegmentCount = 0

    init(
        capture: any DictationCapturing,
        recognizer: any DictationRecognizing,
        ingress: AudioIngress? = nil,
        nextChunk: (@MainActor () -> AudioIngress.Chunk?)? = nil,
        maxDuration: Duration = .seconds(120),
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            _ = try? await Task.sleep(for: duration)
        },
        onText: @escaping (String) -> Void = { _ in },
        onError: ((String) -> Void)? = nil,
        onStateChange: (@MainActor (State) -> Void)? = nil
    ) {
        self.capture = capture
        self.recognizer = recognizer
        self.ingress = ingress
        if let nextChunk {
            self.nextChunk = nextChunk
            self.hasAudioSource = true
        } else if let ingress {
            self.nextChunk = { ingress.next() }
            self.hasAudioSource = true
        } else {
            self.nextChunk = { nil }
            self.hasAudioSource = false
        }
        self.maxDuration = maxDuration
        self.sleep = sleep
        self.onText = onText
        self.onError = onError
        self.onStateChange = onStateChange
    }

    private func setState(_ newState: State) {
        state = newState
        onStateChange?(newState)
    }

    /// Starts a dictation session from an idle or terminal state.
    func start() async {
        switch state {
        case .idle, .unavailable, .failed:
            break
        case .requestingPermission, .preparing, .recording, .stopping:
            return
        }

        token += 1
        let activeToken = token
        deliveredSegmentCount = 0
        cancelPump()
        limitTask?.cancel()
        limitTask = nil
        setState(.requestingPermission)

        switch recognizer.capability() {
        case .available:
            break
        case .unavailable(let error):
            guard token == activeToken, state == .requestingPermission else { return }
            setState(.unavailable(error))
            onError?(Self.message(for: error))
            return
        }

        generation += 1
        let activeGeneration = generation
        let startResult = await recognizer.start(generation: activeGeneration)
        guard token == activeToken, state == .requestingPermission else { return }
        switch startResult {
        case .success:
            break
        case .failure(let error):
            setState(Self.failureState(for: error))
            onError?(Self.message(for: error))
            return
        }

        ingress?.reset()
        setState(.preparing)
        do {
            try capture.startCapture()
        } catch {
            guard token == activeToken, state == .preparing else {
                if token == activeToken, capture.isRunning {
                    capture.stopCapture()
                }
                return
            }
            recognizer.cancel()
            if capture.isRunning {
                capture.stopCapture()
            }
            let message = String(describing: error)
            setState(.failed(message))
            onError?(message)
            return
        }
        guard token == activeToken, state == .preparing else {
            if capture.isRunning {
                capture.stopCapture()
            }
            return
        }

        setState(.recording)
        bindCallbacks(for: activeToken)
        scheduleLimit(for: activeToken)
        startPump(for: activeToken)
    }

    /// Stops recording, finalizes recognition, delivers any remaining final
    /// segments in order, and returns to idle.
    func stop() async {
        guard state == .recording else { return }
        let activeToken = token

        // Turn the hardware off before draining the ingress and waiting for
        // recognition to finalize.
        capture.stopCapture()
        let pump = pumpTask
        pumpTask = nil
        pump?.cancel()
        _ = await pump?.value
        guard token == activeToken, state == .recording else { return }

        setState(.stopping)
        limitTask?.cancel()
        limitTask = nil

        if hasAudioSource {
            while token == activeToken, state == .stopping, let chunk = nextChunk() {
                switch consumeChunk(chunk, activeToken: activeToken, expectedState: .stopping) {
                case .appended, .skipped:
                    continue
                case .stale:
                    return
                case .failed(let message):
                    handleFailure(.recognitionFailed(message))
                    return
                }
            }
        }
        guard token == activeToken, state == .stopping else { return }
        ingress?.removeAll()

        let segments = await recognizer.finish()
        guard token == activeToken, state == .stopping else { return }

        recognizer.onFinalText = nil
        recognizer.onError = nil

        let skip = min(deliveredSegmentCount, segments.count)
        let pending = segments.dropFirst(skip)
        for segment in pending {
            guard token == activeToken, state == .stopping else { return }
            onText?(segment.text)
        }
        guard token == activeToken, state == .stopping else { return }
        deliveredSegmentCount = 0
        setState(.idle)
    }

    /// Cancels the current session and discards pending finalization. Text
    /// already delivered through `onText` stays with the caller.
    func cancel() {
        guard state != .idle else { return }
        token += 1
        cancelPump()
        ingress?.removeAll()
        setState(.idle)
        limitTask?.cancel()
        limitTask = nil
        if capture.isRunning {
            capture.stopCapture()
        }
        recognizer.cancel()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
    }

    /// Handles a recognition failure for the active session.
    func handleFailure(_ error: LocalSpeechError) {
        guard state == .recording || state == .stopping else { return }
        token += 1
        cancelPump()
        ingress?.removeAll()
        setState(Self.failureState(for: error))
        limitTask?.cancel()
        limitTask = nil
        capture.stopCapture()
        recognizer.cancel()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
        onError?(Self.message(for: error))
    }

    private enum ChunkResult {
        case appended
        case skipped
        case stale
        case failed(String)
    }

    private func consumeChunk(
        _ chunk: AudioIngress.Chunk,
        activeToken: Int,
        expectedState: State
    ) -> ChunkResult {
        guard token == activeToken, state == expectedState else {
            return .stale
        }
        guard chunk.frames >= 0 else {
            return .failed("invalid audio chunk")
        }
        guard chunk.frames > 0 else {
            return .skipped
        }
        guard let buffer = Self.makeBuffer(from: chunk) else {
            return .failed("invalid audio chunk")
        }
        guard token == activeToken, state == expectedState else {
            return .stale
        }
        if !recognizer.append(buffer) {
            guard token == activeToken, state == expectedState else {
                return .stale
            }
            return .failed("recognizer rejected audio")
        }
        return .appended
    }

    private func startPump(for activeToken: Int) {
        guard hasAudioSource else { return }
        pumpTask?.cancel()
        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.token == activeToken, self.state == .recording else { return }
                if let ingress = self.ingress, let failure = ingress.failure {
                    self.handleFailure(.recognitionFailed("audio ingress: \(failure)"))
                    return
                }
                guard let chunk = self.nextChunk() else {
                    do {
                        try await Task.sleep(for: .milliseconds(5))
                    } catch {
                        return
                    }
                    continue
                }
                guard !Task.isCancelled else { return }
                switch self.consumeChunk(chunk, activeToken: activeToken, expectedState: .recording) {
                case .appended, .skipped:
                    continue
                case .stale:
                    return
                case .failed(let message):
                    self.handleFailure(.recognitionFailed(message))
                    return
                }
            }
        }
    }

    private func cancelPump() {
        pumpTask?.cancel()
        pumpTask = nil
    }

    private static func makeBuffer(from chunk: AudioIngress.Chunk) -> AVAudioPCMBuffer? {
        guard chunk.sampleRate.isFinite,
              chunk.sampleRate > 0,
              !chunk.channels.isEmpty,
              chunk.frames <= Int(UInt32.max),
              chunk.channels.count <= Int(UInt32.max),
              chunk.channels.allSatisfy({ $0.count >= chunk.frames }),
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: chunk.sampleRate,
                  channels: AVAudioChannelCount(chunk.channels.count),
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(chunk.frames)
              ),
              let destination = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(chunk.frames)
        for (channelIndex, samples) in chunk.channels.enumerated() {
            let destinationChannel = destination[channelIndex]
            samples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    destinationChannel.update(from: base, count: chunk.frames)
                }
            }
        }
        return buffer
    }

    private func bindCallbacks(for activeToken: Int) {
        recognizer.onFinalText = { [weak self] text in
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            self.deliveredSegmentCount += 1
            self.onText?(text)
        }
        recognizer.onError = { [weak self] error in
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            self.handleFailure(error)
        }
    }

    private func scheduleLimit(for activeToken: Int) {
        let maxDuration = self.maxDuration
        let sleep = self.sleep
        limitTask?.cancel()
        limitTask = Task { @MainActor [weak self] in
            await sleep(maxDuration)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            await self.stop()
        }
    }

    private static func failureState(for error: LocalSpeechError) -> State {
        switch error {
        case .microphoneDenied, .speechDenied, .restricted,
             .unsupportedLocale, .onDeviceUnavailable, .recognizerUnavailable:
            return .unavailable(error)
        case .alreadyRunning, .notRunning, .recognitionFailed, .finishTimedOut:
            return .failed(message(for: error))
        }
    }

    private static func message(for error: LocalSpeechError) -> String {
        String(describing: error)
    }
}

/// Live `DictationRecognizing` adapter around `LocalSpeech`.
///
/// `LocalSpeech` may invoke its callbacks on any thread; the adapter hops to
/// the main actor before calling the controller-facing callbacks.
@MainActor
final class LocalSpeechRecognizerAdapter: DictationRecognizing {
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?

    private let speech: LocalSpeech

    init(speech: LocalSpeech = LocalSpeech()) {
        self.speech = speech
        speech.onSegment = { [weak self] segment in
            Task { @MainActor [weak self] in
                self?.onFinalText?(segment.text)
            }
        }
        speech.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.onError?(error)
            }
        }
    }

    func capability() -> SpeechCapability {
        speech.capability()
    }

    func start(generation: Int) async -> Result<Void, LocalSpeechError> {
        await speech.start(generation: generation)
    }

    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        speech.append(buffer)
    }

    func finish() async -> [SpeechSegment] {
        await speech.finish()
    }

    func cancel() {
        speech.cancel()
    }
}
