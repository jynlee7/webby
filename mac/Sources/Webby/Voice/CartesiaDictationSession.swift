import Foundation
import WebbyCore
import WebbyVoice

/// Minimal surface of `CartesiaSTTClient` used by the dictation session.
///
/// Tests inject a fake conformer; production wraps `CartesiaSTTClient`.
protocol CartesiaSTTConnecting: AnyObject, Sendable {
    func connect() async throws
    func sendAudio(_ frame: PCMFrame) async throws
    func nextEvent() async throws -> STTEvent?
    func stopManual() async throws -> String
    func close() async
}

extension CartesiaSTTClient: CartesiaSTTConnecting {}

/// Orchestrates one Cartesia manual-mode dictation session.
///
/// A missing key falls back to on-device recognition without requiring
/// consent. When a key exists, consent is checked before a client is created,
/// connected or any audio is accepted. Final transcript chunks are delivered
/// live so text committed before a midstream failure stays in the note. Failed
/// sessions keep a bounded, memory-only copy of the sent frames for explicit
/// replay on the on-device recognizer; nothing is uploaded again automatically.
@MainActor
final class CartesiaDictationSession {
    enum FallbackReason: Equatable, Sendable {
        case noKey
        case keychainUnavailable
        case invalidKey
        case unreachable
        case connectFailed
    }

    enum BeginOutcome: Equatable, Sendable {
        case ready
        case consentRequired
        case fallback(FallbackReason)
    }

    enum FinishResult: Equatable, Sendable {
        case success(String)
        case failure(message: String, committedText: String, canRetry: Bool)
    }

    typealias ClientFactory = @MainActor (String, [String]) -> any CartesiaSTTConnecting

    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private enum Phase: Equatable {
        case idle
        case active
        case finishing
        case failed
        case finished
        case cancelled
    }

    private let hasConsent: @MainActor () -> Bool
    private let keyLookup: @MainActor () throws -> CredentialValue?
    private let keytermsProvider: @MainActor () -> [String]
    private let clientFactory: ClientFactory
    private let now: @MainActor () -> Date
    private let retryLifetime: TimeInterval
    private let maxRetryBytes: Int

    private var phase: Phase = .idle
    private var token = 0
    private var client: (any CartesiaSTTConnecting)?
    private var eventTask: Task<Void, Never>?
    private var accumulator = ManualTranscriptAccumulator()

    private var retryFrames: [PCMFrame] = []
    private var retryFrameBytes = 0
    private var failureDate: Date?

    private(set) var deliveredText = ""
    private(set) var failureMessage: String?
    private(set) var requiresConsent = false

    init(
        hasConsent: @escaping @MainActor () -> Bool,
        keyLookup: @escaping @MainActor () throws -> CredentialValue?,
        keyterms: @escaping @MainActor () -> [String] = { [] },
        clientFactory: @escaping ClientFactory = { apiKey, keyterms in
            CartesiaSTTClient(
                mode: .manual,
                apiKey: apiKey,
                transport: URLSessionWebSocketTransport(),
                keyterms: keyterms
            )
        },
        now: @escaping @MainActor () -> Date = { Date() },
        retryLifetime: TimeInterval = 120,
        maxRetryBytes: Int = PCMRingBuffer.defaultCapacityBytes
    ) {
        self.hasConsent = hasConsent
        self.keyLookup = keyLookup
        self.keytermsProvider = keyterms
        self.clientFactory = clientFactory
        self.now = now
        self.retryLifetime = max(0, retryLifetime)
        self.maxRetryBytes = max(0, maxRetryBytes)
    }

    /// Resolves whether a key exists, then checks consent and connects in
    /// manual mode.
    ///
    /// A missing or keychain-unavailable key falls back without requiring
    /// consent. No client creation, connection or audio happens before consent
    /// is recorded. Key or connection failures become fallbacks so the caller
    /// can use on-device recognition.
    func begin() async -> BeginOutcome {
        token += 1
        let activeToken = token
        phase = .idle

        let oldTask = eventTask
        eventTask = nil
        oldTask?.cancel()
        let oldClient = client
        client = nil
        clearTranscriptAndRetry()

        let credential: CredentialValue?
        do {
            credential = try keyLookup()
        } catch {
            await finishPrevious(task: oldTask, client: oldClient)
            guard token == activeToken else {
                return .fallback(.connectFailed)
            }
            return .fallback(.keychainUnavailable)
        }
        guard let credential else {
            await finishPrevious(task: oldTask, client: oldClient)
            guard token == activeToken else {
                return .fallback(.connectFailed)
            }
            return .fallback(.noKey)
        }
        let apiKey = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            await finishPrevious(task: oldTask, client: oldClient)
            guard token == activeToken else {
                return .fallback(.connectFailed)
            }
            return .fallback(.invalidKey)
        }

        guard hasConsent() else {
            requiresConsent = true
            await finishPrevious(task: oldTask, client: oldClient)
            guard token == activeToken else {
                return .fallback(.connectFailed)
            }
            return .consentRequired
        }

        await finishPrevious(task: oldTask, client: oldClient)
        guard token == activeToken else {
            return .fallback(.connectFailed)
        }

        let keyterms = keytermsProvider()
        let candidate = clientFactory(apiKey, keyterms)
        do {
            try await candidate.connect()
        } catch {
            await candidate.close()
            guard token == activeToken else {
                return .fallback(.connectFailed)
            }
            return .fallback(Self.fallbackReason(for: error))
        }
        guard token == activeToken else {
            await candidate.close()
            return .fallback(.connectFailed)
        }

        client = candidate
        phase = .active
        startEventLoop(client: candidate, activeToken: activeToken)
        return .ready
    }

    private func finishPrevious(
        task: Task<Void, Never>?,
        client: (any CartesiaSTTConnecting)?
    ) async {
        await task?.value
        if let client {
            await client.close()
        }
    }

    /// Sends one complete (never padded) audio frame and keeps it for retry.
    @discardableResult
    func send(_ frame: PCMFrame) async -> Bool {
        guard phase == .active, let client else { return false }
        guard !frame.isPadded else { return false }

        appendRetryFrame(frame)
        let activeToken = token
        do {
            try await client.sendAudio(frame)
            return true
        } catch {
            guard token == activeToken, phase == .active else { return false }
            await fail(Self.message(for: error), activeToken: activeToken, client: client)
            return false
        }
    }

    /// Ends the manual session and drains the final transcript.
    ///
    /// Success releases the retry buffer and returns the complete transcript.
    /// Failure keeps committed text and (when audio was buffered) the retry
    /// buffer for explicit on-device replay.
    func finish() async -> FinishResult {
        expireRetryIfNeeded()
        switch phase {
        case .failed:
            return failureResult()
        case .finished:
            return .success(deliveredText)
        case .cancelled, .idle:
            return .failure(message: "cancelled", committedText: deliveredText, canRetry: false)
        case .finishing:
            return failureResult()
        case .active:
            break
        }

        guard let client else {
            return failureResult()
        }
        let activeToken = token
        phase = .finishing

        let task = eventTask
        eventTask = nil
        task?.cancel()
        await task?.value
        guard token == activeToken else {
            return .failure(message: "cancelled", committedText: deliveredText, canRetry: false)
        }
        guard phase == .finishing else {
            return failureResult()
        }

        do {
            let stopText = try await client.stopManual()
            guard token == activeToken, phase == .finishing else {
                return .failure(message: "cancelled", committedText: deliveredText, canRetry: false)
            }
            if !stopText.isEmpty {
                accumulator.apply(.transcript(text: stopText, isFinal: true))
                deliveredText = accumulator.text
                onText?(stopText)
            }
            self.client = nil
            phase = .finished
            failureMessage = nil
            failureDate = nil
            clearRetryBuffer()
            await client.close()
            return .success(deliveredText)
        } catch {
            guard token == activeToken, phase == .finishing else {
                return .failure(message: "cancelled", committedText: deliveredText, canRetry: false)
            }
            let message = Self.message(for: error)
            self.client = nil
            phase = .failed
            failureMessage = message
            failureDate = now()
            await client.close()
            guard token == activeToken else {
                return .failure(message: "cancelled", committedText: deliveredText, canRetry: false)
            }
            onFailure?(message)
            return failureResult()
        }
    }

    /// Cancels the session, closes the connection, and discards retry state.
    func cancel() async {
        let (task, activeClient) = invalidate()
        await task?.value
        if let activeClient {
            await activeClient.close()
        }
    }

    /// Invalidates the session synchronously for a synchronous UI cancel, then
    /// finishes closing the old task and connection in the background.
    func cancelImmediately() {
        let (task, activeClient) = invalidate()
        guard task != nil || activeClient != nil else { return }
        Task { @MainActor in
            await task?.value
            if let activeClient {
                await activeClient.close()
            }
        }
    }

    private func invalidate() -> (Task<Void, Never>?, (any CartesiaSTTConnecting)?) {
        token += 1
        phase = .cancelled
        let task = eventTask
        eventTask = nil
        task?.cancel()
        let activeClient = client
        client = nil
        onText = nil
        onFailure = nil
        clearTranscriptAndRetry()
        return (task, activeClient)
    }

    /// True while a failed session holds unexpired audio for explicit replay.
    var canRetry: Bool {
        expireRetryIfNeeded()
        return phase == .failed && !retryFrames.isEmpty
    }

    /// Returns the buffered retry frames once and releases the buffer.
    func takeRetryFrames() -> [PCMFrame] {
        expireRetryIfNeeded()
        guard phase == .failed, !retryFrames.isEmpty else {
            return []
        }
        let frames = retryFrames
        clearRetryBuffer()
        failureDate = nil
        return frames
    }

    /// Discards any buffered retry audio.
    func dismissRetry() {
        clearRetryBuffer()
        failureDate = nil
        if phase == .failed {
            failureMessage = nil
        }
    }

    /// Drops the retry buffer once its bounded lifetime has elapsed.
    func expireRetryIfNeeded() {
        guard let failureDate else { return }
        guard now().timeIntervalSince(failureDate) >= retryLifetime else { return }
        clearRetryBuffer()
        self.failureDate = nil
    }

    private func failureResult() -> FinishResult {
        let message = failureMessage ?? "Cartesia dictation failed"
        return .failure(message: message, committedText: deliveredText, canRetry: canRetry)
    }

    private func clearTranscriptAndRetry() {
        accumulator = ManualTranscriptAccumulator()
        deliveredText = ""
        failureMessage = nil
        failureDate = nil
        requiresConsent = false
        clearRetryBuffer()
    }

    private func clearRetryBuffer() {
        retryFrames.removeAll(keepingCapacity: true)
        retryFrameBytes = 0
    }

    private func appendRetryFrame(_ frame: PCMFrame) {
        guard maxRetryBytes > 0, frame.bytes.count <= maxRetryBytes else { return }
        retryFrames.append(frame)
        retryFrameBytes += frame.bytes.count
        while retryFrameBytes > maxRetryBytes, !retryFrames.isEmpty {
            let removed = retryFrames.removeFirst()
            retryFrameBytes -= removed.bytes.count
        }
    }

    private func startEventLoop(client: any CartesiaSTTConnecting, activeToken: Int) {
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.token == activeToken, self.phase == .active else { return }
                do {
                    guard let event = try await client.nextEvent() else {
                        guard !Task.isCancelled else { return }
                        await self.fail(
                            "Cartesia connection closed",
                            activeToken: activeToken,
                            client: client
                        )
                        return
                    }
                    guard !Task.isCancelled,
                          self.token == activeToken,
                          self.phase == .active
                    else { return }
                    switch event {
                    case let .transcript(text, isFinal):
                        guard isFinal else { continue }
                        self.accumulator.apply(event)
                        self.deliveredText = self.accumulator.text
                        if !text.isEmpty {
                            self.onText?(text)
                        }
                    case let .error(message):
                        await self.fail(message, activeToken: activeToken, client: client)
                        return
                    case .connected, .turnStart, .turnUpdate, .turnEagerEnd,
                         .turnEnd, .flushDone, .done, .unknown:
                        continue
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    await self.fail(
                        Self.message(for: error),
                        activeToken: activeToken,
                        client: client
                    )
                    return
                }
            }
        }
    }

    private func fail(
        _ message: String,
        activeToken: Int,
        client: any CartesiaSTTConnecting
    ) async {
        guard token == activeToken, phase == .active else { return }
        phase = .failed
        failureMessage = message
        failureDate = now()
        eventTask?.cancel()
        eventTask = nil
        self.client = nil
        await client.close()
        guard token == activeToken, phase == .failed else { return }
        onFailure?(message)
    }

    private static func message(for error: Error) -> String {
        if let clientError = error as? STTClientError {
            return clientError.description
        }
        return String(describing: error)
    }

    private static func fallbackReason(for error: Error) -> FallbackReason {
        if let clientError = error as? STTClientError {
            switch clientError {
            case .missingCredential:
                return .invalidKey
            case .transportError(let message):
                return classify(message)
            case .alreadyClosed, .notConnected, .invalidAudioFrame, .wrongMode, .invalidEndpoint:
                return .connectFailed
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .timedOut, .cannotFindHost, .dnsLookupFailed,
                 .networkConnectionLost, .cannotConnectToHost:
                return .unreachable
            default:
                return .connectFailed
            }
        }
        return classify(String(describing: error))
    }

    private static func classify(_ message: String) -> FallbackReason {
        let lower = message.lowercased()
        if lower.contains("401")
            || lower.contains("403")
            || lower.contains("unauthorized")
            || lower.contains("forbidden")
            || lower.contains("invalid api key")
            || lower.contains("invalid key")
        {
            return .invalidKey
        }
        if lower.contains("unreachable")
            || lower.contains("offline")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("not connected")
            || lower.contains("no internet")
            || lower.contains("network")
            || lower.contains("cannot find host")
            || lower.contains("dns")
        {
            return .unreachable
        }
        return .connectFailed
    }
}
