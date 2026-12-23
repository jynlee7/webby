import Foundation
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
    func finish() async -> [SpeechSegment]
    func cancel()
}

/// App-side dictation state machine.
///
/// All state changes happen on the main actor. Every suspension is followed by
/// a session-token check so callbacks and results from a cancelled or failed
/// session cannot mutate a later one.
@MainActor
final class DictationController {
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
    private let maxDuration: Duration
    private let sleep: @Sendable (Duration) async -> Void

    private(set) var state: State = .idle
    var isRecording: Bool { state == .recording }

    var onText: (String) -> Void
    var onError: ((String) -> Void)?

    /// Invalidates callbacks and in-flight work. Incremented on start, cancel
    /// and terminal failures.
    private var token = 0
    /// The recognition generation passed to the recognizer. Incremented only
    /// when a new recognition session starts.
    private var generation = 0
    private var limitTask: Task<Void, Never>?
    /// Final segments already delivered live through `onFinalText`, so a stop
    /// does not deliver them a second time when `finish()` returns all of them.
    private var deliveredSegmentCount = 0

    init(
        capture: any DictationCapturing,
        recognizer: any DictationRecognizing,
        maxDuration: Duration = .seconds(120),
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            _ = try? await Task.sleep(for: duration)
        },
        onText: @escaping (String) -> Void = { _ in },
        onError: ((String) -> Void)? = nil
    ) {
        self.capture = capture
        self.recognizer = recognizer
        self.maxDuration = maxDuration
        self.sleep = sleep
        self.onText = onText
        self.onError = onError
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
        generation += 1
        let activeToken = token
        let activeGeneration = generation
        deliveredSegmentCount = 0
        limitTask?.cancel()
        limitTask = nil
        state = .requestingPermission

        switch recognizer.capability() {
        case .available:
            break
        case .unavailable(let error):
            guard token == activeToken, state == .requestingPermission else { return }
            state = .unavailable(error)
            onError?(Self.message(for: error))
            return
        }

        let startResult = await recognizer.start(generation: activeGeneration)
        guard token == activeToken, state == .requestingPermission else { return }
        switch startResult {
        case .success:
            break
        case .failure(let error):
            state = Self.failureState(for: error)
            onError?(Self.message(for: error))
            return
        }

        state = .preparing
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
            state = .failed(message)
            onError?(message)
            return
        }
        guard token == activeToken, state == .preparing else {
            if capture.isRunning {
                capture.stopCapture()
            }
            return
        }

        state = .recording
        bindCallbacks(for: activeToken)
        scheduleLimit(for: activeToken)
    }

    /// Stops recording, finalizes recognition, delivers any remaining final
    /// segments in order, and returns to idle.
    func stop() async {
        guard state == .recording else { return }
        let activeToken = token

        // Turn the hardware off before waiting for recognition to finalize.
        capture.stopCapture()
        guard token == activeToken, state == .recording else { return }

        state = .stopping
        limitTask?.cancel()
        limitTask = nil

        let segments = await recognizer.finish()
        guard token == activeToken, state == .stopping else { return }

        recognizer.onFinalText = nil
        recognizer.onError = nil

        let skip = min(deliveredSegmentCount, segments.count)
        let pending = segments.dropFirst(skip)
        for segment in pending {
            guard token == activeToken, state == .stopping else { return }
            onText(segment.text)
        }
        guard token == activeToken, state == .stopping else { return }
        deliveredSegmentCount = 0
        state = .idle
    }

    /// Cancels the current session and discards pending finalization. Text
    /// already delivered through `onText` stays with the caller.
    func cancel() {
        guard state != .idle else { return }
        token += 1
        state = .idle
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
        state = Self.failureState(for: error)
        limitTask?.cancel()
        limitTask = nil
        capture.stopCapture()
        recognizer.cancel()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
        onError?(Self.message(for: error))
    }

    private func bindCallbacks(for activeToken: Int) {
        recognizer.onFinalText = { [weak self] text in
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            self.deliveredSegmentCount += 1
            self.onText(text)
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

    func finish() async -> [SpeechSegment] {
        await speech.finish()
    }

    func cancel() {
        speech.cancel()
    }
}
