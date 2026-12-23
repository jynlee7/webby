import AVFAudio
import Foundation
import Speech

/// Errors reported by local speech recognition.
public enum LocalSpeechError: Error, Equatable, Sendable {
    case microphoneDenied
    case speechDenied
    case restricted
    case unsupportedLocale
    case onDeviceUnavailable
    case recognizerUnavailable
    case alreadyRunning
    case notRunning
    case recognitionFailed(String)
    case finishTimedOut
}

/// Whether on-device recognition can currently run for the configured locale.
public enum SpeechCapability: Equatable, Sendable {
    case available
    case unavailable(LocalSpeechError)
}

/// One finalized piece of recognized text for a generation.
public struct SpeechSegment: Equatable, Sendable {
    public let generation: Int
    public let text: String

    public init(generation: Int, text: String) {
        self.generation = generation
        self.text = text
    }
}

/// One recognition session that accepts audio buffers and emits final text.
///
/// Callbacks may be invoked from any thread. Only final classified text should
/// be passed to `onFinalText`; it may be cumulative.
public protocol SpeechSession: AnyObject {
    var onFinalText: ((String) -> Void)? { get set }
    var onError: ((LocalSpeechError) -> Void)? { get set }

    func append(_ buffer: AVAudioPCMBuffer) throws
    func finish()
    func cancel()
}

/// Minimal recognizer abstraction used by `LocalSpeech` and its tests.
public protocol SpeechRecognizerProviding: AnyObject {
    var supportsOnDeviceRecognition: Bool { get }
    var isAvailable: Bool { get }

    func makeSession(
        generation: Int,
        onFinalText: @escaping (String) -> Void,
        onError: @escaping (LocalSpeechError) -> Void
    ) -> SpeechSession
}

/// On-device-only local speech recognition coordinator.
///
/// Recognition never falls back to server-based recognition. State is protected
/// by a lock; session callbacks may arrive on any thread, and all user callbacks
/// are invoked outside that lock. `finish()` waits for a final callback up to a
/// configurable timeout using an injected sleep closure so tests can run without
/// wall-clock waits.
public final class LocalSpeech: @unchecked Sendable {
    private struct ActiveSession {
        let generation: Int
        let token: UUID
        let session: SpeechSession
        var lastRawText: String = ""
        var segments: [SpeechSegment] = []
        var waiter: FinishWaiter?
    }

    private let locale: Locale
    private let permission: SpeechPermission
    private let recognizerFactory: @Sendable (Locale) -> SpeechRecognizerProviding?
    private let finishTimeout: TimeInterval
    private let timeoutSleep: @Sendable (TimeInterval) async -> Void

    private let lock = NSLock()
    private var active: ActiveSession?
    private var _onSegment: ((SpeechSegment) -> Void)?
    private var _onError: ((LocalSpeechError) -> Void)?

    /// Emitted when a non-empty final segment is produced.
    public var onSegment: ((SpeechSegment) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onSegment
        }
        set {
            lock.lock()
            _onSegment = newValue
            lock.unlock()
        }
    }

    /// Emitted for session errors and finish timeouts.
    public var onError: ((LocalSpeechError) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onError
        }
        set {
            lock.lock()
            _onError = newValue
            lock.unlock()
        }
    }

    /// Creates a local speech coordinator.
    ///
    /// - Parameters:
    ///   - locale: Locale used to select the on-device recognizer.
    ///   - permission: Injectable authorization adapter; defaults to the system.
    ///   - recognizerFactory: Returns a recognizer for the locale, or `nil` when
    ///     the locale is unsupported. Defaults to a live `SFSpeechRecognizer`.
    ///   - finishTimeout: Maximum wait for a final callback in `finish()`.
    ///   - timeoutSleep: Sleep used to implement `finishTimeout`; injectable so
    ///     tests do not wait on a real clock.
    ///   - onSegment: Optional initial segment callback.
    ///   - onError: Optional initial error callback.
    public init(
        locale: Locale = .current,
        permission: SpeechPermission = .live,
        recognizerFactory: (@Sendable (Locale) -> SpeechRecognizerProviding?)? = nil,
        finishTimeout: TimeInterval = 5,
        timeoutSleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            let clamped = max(0, min(seconds, 3_600))
            let nanoseconds = UInt64(clamped * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
        },
        onSegment: ((SpeechSegment) -> Void)? = nil,
        onError: ((LocalSpeechError) -> Void)? = nil
    ) {
        self.locale = locale
        self.permission = permission
        self.recognizerFactory = recognizerFactory ?? { locale in
            LiveSpeechRecognizer(locale: locale)
        }
        self.finishTimeout = max(0, finishTimeout)
        self.timeoutSleep = timeoutSleep
        self._onSegment = onSegment
        self._onError = onError
    }

    deinit {
        cancel()
    }

    /// Checks locale support, recognizer availability, and on-device support.
    public func capability() -> SpeechCapability {
        switch resolveRecognizer() {
        case .failure(let error):
            return .unavailable(error)
        case .success(let recognizer):
            if !recognizer.isAvailable {
                return .unavailable(.recognizerUnavailable)
            }
            if !recognizer.supportsOnDeviceRecognition {
                return .unavailable(.onDeviceUnavailable)
            }
            return .available
        }
    }

    /// Requests permission as needed, checks capability, and starts a session.
    ///
    /// Microphone permission is checked before speech permission. Requests are
    /// only made when the corresponding status is `.notDetermined`. On-device
    /// recognition is required; cloud fallback is never attempted.
    public func start(generation: Int) async -> Result<Void, LocalSpeechError> {
        lock.lock()
        let alreadyActive = active != nil
        lock.unlock()
        if alreadyActive {
            return .failure(.alreadyRunning)
        }

        switch permission.microphoneStatus() {
        case .authorized:
            break
        case .notDetermined:
            switch await permission.requestMicrophone() {
            case .authorized:
                break
            case .restricted:
                return .failure(.restricted)
            case .denied, .notDetermined:
                return .failure(.microphoneDenied)
            }
        case .denied:
            return .failure(.microphoneDenied)
        case .restricted:
            return .failure(.restricted)
        }

        switch permission.speechStatus() {
        case .authorized:
            break
        case .notDetermined:
            switch await permission.requestSpeech() {
            case .authorized:
                break
            case .restricted:
                return .failure(.restricted)
            case .denied, .notDetermined:
                return .failure(.speechDenied)
            }
        case .denied:
            return .failure(.speechDenied)
        case .restricted:
            return .failure(.restricted)
        }

        let recognizer: SpeechRecognizerProviding
        switch resolveRecognizer() {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            recognizer = value
        }
        guard recognizer.isAvailable else {
            return .failure(.recognizerUnavailable)
        }
        guard recognizer.supportsOnDeviceRecognition else {
            return .failure(.onDeviceUnavailable)
        }

        let token = UUID()
        let session = recognizer.makeSession(
            generation: generation,
            onFinalText: { [weak self] text in
                self?.handleFinalText(text, token: token)
            },
            onError: { [weak self] error in
                self?.handleError(error, token: token)
            }
        )

        lock.lock()
        if active != nil {
            lock.unlock()
            session.cancel()
            return .failure(.alreadyRunning)
        }
        active = ActiveSession(generation: generation, token: token, session: session)
        lock.unlock()
        return .success(())
    }

    /// Forwards one buffer to the active session.
    ///
    /// Returns `false` when no session is running or the session rejects the
    /// buffer. Buffers are forwarded as-is; no padded frames are emitted.
    public func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        lock.lock()
        guard let current = active else {
            lock.unlock()
            return false
        }
        let session = current.session
        let token = current.token
        lock.unlock()

        do {
            try session.append(buffer)
            return true
        } catch {
            handleError(.recognitionFailed(String(describing: error)), token: token)
            return false
        }
    }

    /// Ends audio input, waits for a final callback or timeout, and returns
    /// finalized segments accumulated for the active generation in order.
    ///
    /// On timeout, accumulated segments are returned and `.finishTimedOut` is
    /// reported through `onError`.
    public func finish() async -> [SpeechSegment] {
        let waiter = FinishWaiter()

        lock.lock()
        guard var current = active else {
            lock.unlock()
            return []
        }
        let generation = current.generation
        let token = current.token
        let session = current.session
        current.waiter = waiter
        active = current
        lock.unlock()

        session.finish()

        let timeout = finishTimeout
        let sleep = timeoutSleep
        let timeoutTask = Task { [weak self] in
            await sleep(timeout)
            self?.resolveTimeout(generation: generation, token: token, waiter: waiter)
        }

        let outcome = await waiter.wait()
        timeoutTask.cancel()

        switch outcome {
        case .cancelled:
            return []
        case .completed:
            lock.lock()
            let segments: [SpeechSegment]
            if let current = active, current.token == token {
                segments = current.segments
                active = nil
            } else {
                segments = []
            }
            lock.unlock()
            return segments
        case .timedOut:
            lock.lock()
            var segments: [SpeechSegment] = []
            var shouldReport = false
            if let current = active, current.token == token {
                segments = current.segments
                active = nil
                shouldReport = true
            }
            let callback = _onError
            lock.unlock()

            session.cancel()
            if shouldReport {
                callback?(.finishTimedOut)
            }
            return segments
        }
    }

    /// Cancels the active session and ignores any late callbacks.
    public func cancel() {
        lock.lock()
        let current = active
        active = nil
        if let waiter = current?.waiter {
            _ = waiter.resolve(.cancelled)
        }
        lock.unlock()
        current?.session.cancel()
    }

    private func resolveRecognizer() -> Result<SpeechRecognizerProviding, LocalSpeechError> {
        guard let recognizer = recognizerFactory(locale) else {
            return .failure(.unsupportedLocale)
        }
        return .success(recognizer)
    }

    private func handleFinalText(_ text: String, token: UUID) {
        var segment: SpeechSegment?
        var callback: ((SpeechSegment) -> Void)?

        lock.lock()
        guard var current = active, current.token == token else {
            lock.unlock()
            return
        }
        if let waiter = current.waiter, waiter.isTimedOut {
            lock.unlock()
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let emit: String?
            if current.lastRawText.isEmpty {
                emit = trimmed
            } else if trimmed == current.lastRawText {
                emit = nil
            } else if trimmed.hasPrefix(current.lastRawText) {
                let suffix = String(trimmed.dropFirst(current.lastRawText.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                emit = suffix.isEmpty ? nil : suffix
            } else {
                emit = trimmed
            }

            current.lastRawText = trimmed
            if let emit {
                let newSegment = SpeechSegment(
                    generation: current.generation,
                    text: emit
                )
                current.segments.append(newSegment)
                segment = newSegment
                callback = _onSegment
            }
        }

        if let waiter = current.waiter {
            _ = waiter.resolve(.completed)
        }
        active = current
        lock.unlock()

        if let segment, let callback {
            callback(segment)
        }
    }

    private func handleError(_ error: LocalSpeechError, token: UUID) {
        var callback: ((LocalSpeechError) -> Void)?

        lock.lock()
        guard let current = active, current.token == token else {
            lock.unlock()
            return
        }
        if let waiter = current.waiter {
            if waiter.isTimedOut {
                lock.unlock()
                return
            }
            _ = waiter.resolve(.completed)
        }
        callback = _onError
        lock.unlock()

        callback?(error)
    }

    private func resolveTimeout(
        generation: Int,
        token: UUID,
        waiter: FinishWaiter
    ) {
        lock.lock()
        if let current = active,
           current.token == token,
           current.generation == generation,
           current.waiter === waiter
        {
            _ = waiter.resolve(.timedOut)
        } else {
            _ = waiter.resolve(.cancelled)
        }
        lock.unlock()
    }
}

private final class FinishWaiter: @unchecked Sendable {
    enum Outcome: Sendable {
        case completed
        case timedOut
        case cancelled
    }

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?

    func wait() async -> Outcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(returning: outcome)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    @discardableResult
    func resolve(_ outcome: Outcome) -> Bool {
        lock.lock()
        if self.outcome != nil {
            lock.unlock()
            return false
        }
        self.outcome = outcome
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: outcome)
        return true
    }

    var isTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .timedOut = outcome {
            return true
        }
        return false
    }
}

private final class LiveSpeechRecognizer: SpeechRecognizerProviding, @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer

    init?(locale: Locale) {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            return nil
        }
        self.recognizer = recognizer
    }

    var supportsOnDeviceRecognition: Bool {
        recognizer.supportsOnDeviceRecognition
    }

    var isAvailable: Bool {
        recognizer.isAvailable
    }

    func makeSession(
        generation: Int,
        onFinalText: @escaping (String) -> Void,
        onError: @escaping (LocalSpeechError) -> Void
    ) -> SpeechSession {
        LiveSpeechSession(
            recognizer: recognizer,
            onFinalText: onFinalText,
            onError: onError
        )
    }
}

private final class LiveSpeechSession: SpeechSession, @unchecked Sendable {
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?

    private let request: SFSpeechAudioBufferRecognitionRequest
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private var ended = false
    private var cancelled = false
    private var completed = false

    init(
        recognizer: SFSpeechRecognizer,
        onFinalText: @escaping (String) -> Void,
        onError: @escaping (LocalSpeechError) -> Void
    ) {
        self.onFinalText = onFinalText
        self.onError = onError

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        self.request = request
        self.task = nil

        self.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result: result, error: error)
        }
    }

    deinit {
        task?.cancel()
        request.endAudio()
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        lock.lock()
        let active = !ended && !cancelled
        lock.unlock()
        guard active else {
            return
        }
        request.append(buffer)
    }

    func finish() {
        lock.lock()
        if ended || cancelled {
            lock.unlock()
            return
        }
        ended = true
        lock.unlock()
        request.endAudio()
    }

    func cancel() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
        request.endAudio()
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        lock.lock()
        let inactive = cancelled || completed
        lock.unlock()
        if inactive {
            return
        }

        if let result, result.isFinal {
            lock.lock()
            if cancelled || completed {
                lock.unlock()
                return
            }
            completed = true
            let callback = onFinalText
            lock.unlock()
            callback?(result.bestTranscription.formattedString)
            return
        }

        if let error {
            lock.lock()
            if cancelled || completed {
                lock.unlock()
                return
            }
            completed = true
            let callback = onError
            lock.unlock()
            callback?(.recognitionFailed(error.localizedDescription))
        }
    }
}
