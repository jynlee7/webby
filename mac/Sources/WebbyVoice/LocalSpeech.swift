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
    /// Incremented on each start attempt and on cancel; a start is valid only
    /// while this still equals the value it captured before its first await.
    private var startSequence = 0
    private var _onSegment: ((SpeechSegment) -> Void)?
    private var _onError: ((LocalSpeechError) -> Void)?

    /// Emitted when a non-empty final segment is produced.
    public var onSegment: ((SpeechSegment) -> Void)? {
        get {
            lock.withLock { _onSegment }
        }
        set {
            lock.withLock { _onSegment = newValue }
        }
    }

    /// Emitted for session errors and finish timeouts.
    public var onError: ((LocalSpeechError) -> Void)? {
        get {
            lock.withLock { _onError }
        }
        set {
            lock.withLock { _onError = newValue }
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
    /// recognition is required; cloud fallback is never attempted. If `cancel()`
    /// runs while this start is awaiting permission, or before activation, the
    /// start fails with `.recognitionFailed("cancelled")` and any session it
    /// created is cancelled rather than left active.
    public func start(generation: Int) async -> Result<Void, LocalSpeechError> {
        let requestToken: Int? = lock.withLock {
            guard active == nil else { return nil }
            startSequence += 1
            return startSequence
        }
        guard let requestToken else {
            return .failure(.alreadyRunning)
        }
        let cancelled = LocalSpeechError.recognitionFailed("cancelled")

        switch permission.microphoneStatus() {
        case .authorized:
            break
        case .notDetermined:
            let result = await permission.requestMicrophone()
            guard isCurrentStart(requestToken) else {
                return .failure(cancelled)
            }
            switch result {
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
            let result = await permission.requestSpeech()
            guard isCurrentStart(requestToken) else {
                return .failure(cancelled)
            }
            switch result {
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

        guard isCurrentStart(requestToken) else {
            return .failure(cancelled)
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

        guard isCurrentStart(requestToken) else {
            return .failure(cancelled)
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

        let activated = lock.withLock { () -> Bool in
            guard startSequence == requestToken, active == nil else {
                return false
            }
            active = ActiveSession(generation: generation, token: token, session: session)
            return true
        }
        guard activated else {
            session.cancel()
            return .failure(cancelled)
        }
        return .success(())
    }

    private func isCurrentStart(_ requestToken: Int) -> Bool {
        lock.withLock {
            startSequence == requestToken && active == nil
        }
    }

    /// Forwards one buffer to the active session.
    ///
    /// Returns `false` when no session is running or the session rejects the
    /// buffer. Buffers are forwarded as-is; no padded frames are emitted.
    public func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        let activeSession: (session: SpeechSession, token: UUID)? = lock.withLock {
            guard let current = active else {
                return nil
            }
            return (current.session, current.token)
        }
        guard let activeSession else {
            return false
        }
        let session = activeSession.session
        let token = activeSession.token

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

        let started: (generation: Int, token: UUID, session: SpeechSession)? = lock.withLock {
            guard var current = active else {
                return nil
            }
            current.waiter = waiter
            active = current
            return (current.generation, current.token, current.session)
        }
        guard let started else {
            return []
        }
        let generation = started.generation
        let token = started.token
        let session = started.session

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
            let segments: [SpeechSegment] = lock.withLock {
                if let current = active, current.token == token {
                    let segments = current.segments
                    active = nil
                    return segments
                }
                return []
            }
            return segments
        case .timedOut:
            let (segments, shouldReport, callback): ([SpeechSegment], Bool, ((LocalSpeechError) -> Void)?) = lock.withLock {
                var segments: [SpeechSegment] = []
                var shouldReport = false
                if let current = active, current.token == token {
                    segments = current.segments
                    active = nil
                    shouldReport = true
                }
                return (segments, shouldReport, _onError)
            }

            session.cancel()
            if shouldReport {
                callback?(.finishTimedOut)
            }
            return segments
        }
    }

    /// Cancels the active session, invalidates any pending start, and ignores
    /// any late callbacks.
    public func cancel() {
        let current = lock.withLock { () -> ActiveSession? in
            startSequence += 1
            let current = active
            active = nil
            if let waiter = current?.waiter {
                _ = waiter.resolve(.cancelled)
            }
            return current
        }
        current?.session.cancel()
    }

    private func resolveRecognizer() -> Result<SpeechRecognizerProviding, LocalSpeechError> {
        guard let recognizer = recognizerFactory(locale) else {
            return .failure(.unsupportedLocale)
        }
        return .success(recognizer)
    }

    private func handleFinalText(_ text: String, token: UUID) {
        let emission: (segment: SpeechSegment, callback: (SpeechSegment) -> Void)? = lock.withLock {
            guard var current = active, current.token == token else {
                return nil
            }
            if let waiter = current.waiter, waiter.isTimedOut {
                return nil
            }

            var emission: (segment: SpeechSegment, callback: (SpeechSegment) -> Void)?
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
                    if let callback = _onSegment {
                        emission = (newSegment, callback)
                    }
                }
            }

            if let waiter = current.waiter {
                _ = waiter.resolve(.completed)
            }
            active = current
            return emission
        }

        if let emission {
            emission.callback(emission.segment)
        }
    }

    private func handleError(_ error: LocalSpeechError, token: UUID) {
        let callback: ((LocalSpeechError) -> Void)? = lock.withLock {
            guard let current = active, current.token == token else {
                return nil
            }
            if let waiter = current.waiter {
                if waiter.isTimedOut {
                    return nil
                }
                _ = waiter.resolve(.completed)
            }
            return _onError
        }

        callback?(error)
    }

    private func resolveTimeout(
        generation: Int,
        token: UUID,
        waiter: FinishWaiter
    ) {
        lock.withLock {
            if let current = active,
               current.token == token,
               current.generation == generation,
               current.waiter === waiter
            {
                _ = waiter.resolve(.timedOut)
            } else {
                _ = waiter.resolve(.cancelled)
            }
        }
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
            let immediate: Outcome? = lock.withLock {
                if let outcome {
                    return outcome
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    @discardableResult
    func resolve(_ outcome: Outcome) -> Bool {
        let (didResolve, continuation): (Bool, CheckedContinuation<Outcome, Never>?) = lock.withLock {
            if self.outcome != nil {
                return (false, nil)
            }
            self.outcome = outcome
            let continuation = self.continuation
            self.continuation = nil
            return (true, continuation)
        }
        continuation?.resume(returning: outcome)
        return didResolve
    }

    var isTimedOut: Bool {
        lock.withLock {
            if case .timedOut = outcome {
                return true
            }
            return false
        }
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
        let active = lock.withLock { !ended && !cancelled }
        guard active else {
            return
        }
        request.append(buffer)
    }

    func finish() {
        let shouldEnd = lock.withLock { () -> Bool in
            if ended || cancelled {
                return false
            }
            ended = true
            return true
        }
        guard shouldEnd else {
            return
        }
        request.endAudio()
    }

    func cancel() {
        let (didCancel, task): (Bool, SFSpeechRecognitionTask?) = lock.withLock {
            if cancelled {
                return (false, nil)
            }
            cancelled = true
            return (true, self.task)
        }
        guard didCancel else {
            return
        }
        task?.cancel()
        request.endAudio()
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        let inactive = lock.withLock { cancelled || completed }
        if inactive {
            return
        }

        if let result, result.isFinal {
            let callback: ((String) -> Void)? = lock.withLock {
                if cancelled || completed {
                    return nil
                }
                completed = true
                return onFinalText
            }
            callback?(result.bestTranscription.formattedString)
            return
        }

        if let error {
            let callback: ((LocalSpeechError) -> Void)? = lock.withLock {
                if cancelled || completed {
                    return nil
                }
                completed = true
                return onError
            }
            callback?(.recognitionFailed(error.localizedDescription))
        }
    }
}
