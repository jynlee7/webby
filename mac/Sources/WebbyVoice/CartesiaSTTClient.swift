import Foundation

/// Which speech-to-text endpoint contract the client speaks.
public enum STTMode: Equatable, Sendable {
    case manual
    case turns
}

/// Errors reported by `CartesiaSTTClient`.
///
/// Messages are sanitized before being stored: the API key never appears.
public enum STTClientError: Error, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case missingCredential
    case alreadyClosed
    case notConnected
    case invalidAudioFrame
    case wrongMode
    case invalidEndpoint
    case transportError(String)

    public var description: String {
        switch self {
        case .missingCredential:
            return "Missing Cartesia API key"
        case .alreadyClosed:
            return "STT client is already closed"
        case .notConnected:
            return "STT client is not connected"
        case .invalidAudioFrame:
            return "Invalid audio frame"
        case .wrongMode:
            return "STT mode does not support this operation"
        case .invalidEndpoint:
            return "Invalid STT endpoint URL"
        case let .transportError(message):
            return "STT transport error: \(message)"
        }
    }

    public var debugDescription: String {
        description
    }
}

/// Cartesia streaming speech-to-text client (transport/protocol layer only).
///
/// All request/event shapes and endpoint/query parameters are plan-derived and
/// unverified against live Cartesia documentation; they are centralized in
/// `makeURL(mode:language:keyterms:)`, `requestHeaders(apiKey:)` and
/// `STTEvents.swift`.
public final class CartesiaSTTClient: @unchecked Sendable {
    private enum State {
        case idle
        case connecting
        case connected
        case closed
    }

    public let mode: STTMode
    private let apiKey: String?
    private let language: String?
    private let keyterms: [String]
    private let transport: any WebSocketTransport
    private let lock = NSLock()
    private var state: State = .idle

    /// - Parameters:
    ///   - mode: Manual (finalize/flush) or turns endpoint.
    ///   - apiKey: Cartesia API key; `nil` or empty disables the client.
    ///   - transport: Injected WebSocket transport.
    ///   - language: Optional manual-mode language override.
    ///   - keyterms: Optional keyterms (capped at 100 terms / 1,200 chars).
    public init(
        mode: STTMode,
        apiKey: String?,
        transport: any WebSocketTransport,
        language: String? = nil,
        keyterms: [String] = []
    ) {
        self.mode = mode
        self.apiKey = apiKey
        self.transport = transport
        self.language = language
        self.keyterms = keyterms
    }

    /// Builds the endpoint URL, never including the API key.
    ///
    /// Query shape (unverified against Cartesia docs):
    /// - common: `encoding=pcm_s16le`, `sample_rate=16000`,
    ///   `cartesia_version=2026-08-14`, `model=ink-2`
    /// - manual with a language: `model=ink-whisper-2025-06-04` and
    ///   `language=<code>`
    /// - turns: always `model=ink-2`
    /// - keyterms: repeated `keyterm` parameters, non-empty trimmed terms only,
    ///   capped at 100 terms and 1,200 total characters (comma-joined measure).
    ///   The exact serialization is unverified.
    public static func makeURL(
        mode: STTMode,
        language: String? = nil,
        keyterms: [String] = []
    ) -> URL? {
        let base: String
        switch mode {
        case .manual:
            base = "wss://api.cartesia.ai/stt/websocket"
        case .turns:
            base = "wss://api.cartesia.ai/stt/turns/websocket"
        }
        guard var components = URLComponents(string: base) else {
            return nil
        }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "cartesia_version", value: "2026-08-14"),
        ]

        let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .manual:
            if let code = trimmedLanguage, !code.isEmpty {
                items.append(URLQueryItem(name: "model", value: "ink-whisper-2025-06-04"))
                items.append(URLQueryItem(name: "language", value: code))
            } else {
                items.append(URLQueryItem(name: "model", value: "ink-2"))
            }
        case .turns:
            items.append(URLQueryItem(name: "model", value: "ink-2"))
        }

        let cappedTerms = cappedKeyterms(keyterms)
        for term in cappedTerms {
            items.append(URLQueryItem(name: "keyterm", value: term))
        }

        components.queryItems = items
        return components.url
    }

    /// Request headers for the API key; the key is sent only as a header.
    public static func requestHeaders(apiKey: String) -> [String: String] {
        ["X-API-Key": apiKey]
    }

    /// The endpoint URL for this client, without the API key.
    public var requestURL: URL? {
        Self.makeURL(mode: mode, language: language, keyterms: keyterms)
    }

    /// Creates an idle-close controller for `window` whose timeout closes this
    /// client through a weak reference. Callers may instead construct
    /// `CartesiaIdleCloseController` directly with their own timeout callback.
    public func makeIdleCloseController(
        window: STTIdleWindow,
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        }
    ) -> CartesiaIdleCloseController {
        let controller = CartesiaIdleCloseController(sleep: sleep) { [weak self] in
            Task {
                guard let self else { return }
                await self.close()
            }
        }
        controller.arm(window)
        return controller
    }

    /// Connects the transport.
    ///
    /// Missing/empty API key throws `.missingCredential` without touching the
    /// transport. A duplicate call while connected is a documented no-op; after
    /// `close()` it throws `.alreadyClosed`.
    public func connect() async throws {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else {
            throw STTClientError.missingCredential
        }
        guard let url = requestURL else {
            throw STTClientError.invalidEndpoint
        }

        let action: (proceed: Bool, state: State) = lock.withLock {
            switch state {
            case .idle:
                state = .connecting
                return (true, .idle)
            case .connecting:
                return (false, .connecting)
            case .connected:
                return (false, .connected)
            case .closed:
                return (false, .closed)
            }
        }
        if !action.proceed {
            if action.state == .closed {
                throw STTClientError.alreadyClosed
            }
            return
        }

        do {
            try await transport.connect(
                url: url,
                headers: Self.requestHeaders(apiKey: key)
            )
        } catch let error as STTTransportError {
            lock.withLock {
                if state == .connecting {
                    state = .idle
                }
            }
            throw STTClientError.transportError(sanitize(error.reason, apiKey: key))
        } catch {
            lock.withLock {
                if state == .connecting {
                    state = .idle
                }
            }
            throw STTClientError.transportError("connection failed")
        }

        let connected: Bool = lock.withLock {
            if state == .connecting {
                state = .connected
                return true
            }
            return false
        }
        if !connected {
            await transport.close()
            throw STTClientError.alreadyClosed
        }
    }

    /// Sends one full (unpadded) PCM frame as a binary message.
    public func sendAudio(_ frame: PCMFrame) async throws {
        try requireConnected()
        guard !frame.isPadded else {
            throw STTClientError.invalidAudioFrame
        }
        try await sendData(frame.bytes)
    }

    /// Receives and parses one event. Returns `nil` on clean EOF.
    public func nextEvent() async throws -> STTEvent? {
        try requireConnected()
        guard let frame = try await receiveFrame() else {
            return nil
        }
        return STTEventParser.parse(frame)
    }

    /// Ends a manual session: `finalize` -> wait `flush_done` -> `close` ->
    /// wait `done` -> drain to EOF. Returns accumulated final transcript text.
    public func stopManual() async throws -> String {
        guard mode == .manual else {
            throw STTClientError.wrongMode
        }
        try requireConnected()

        try await sendText("finalize")

        var accumulator = ManualTranscriptAccumulator()
        var sawFlushDone = false
        while !sawFlushDone {
            guard let frame = try await receiveFrame() else {
                throw STTClientError.transportError("connection closed before flush_done")
            }
            let event = STTEventParser.parse(frame)
            if case let .error(message) = event {
                throw STTClientError.transportError(sanitize(message, apiKey: currentKey()))
            }
            if event == .flushDone {
                sawFlushDone = true
            } else {
                accumulator.apply(event)
            }
        }

        try await sendText("close")

        var sawDone = false
        while !sawDone {
            guard let frame = try await receiveFrame() else {
                throw STTClientError.transportError("connection closed before done")
            }
            let event = STTEventParser.parse(frame)
            if case let .error(message) = event {
                throw STTClientError.transportError(sanitize(message, apiKey: currentKey()))
            }
            if event == .done {
                sawDone = true
            } else {
                accumulator.apply(event)
            }
        }

        while let frame = try await receiveFrame() {
            let event = STTEventParser.parse(frame)
            if case let .error(message) = event {
                throw STTClientError.transportError(sanitize(message, apiKey: currentKey()))
            }
            accumulator.apply(event)
        }
        await close()
        return accumulator.text
    }

    /// Ends a turns session by sending `{"type":"close"}` and draining until
    /// EOF. Returns ended turn transcripts joined with single spaces. The caller
    /// decides when to call this (it does not wait for a turn end first).
    public func finishTurns() async throws -> String {
        guard mode == .turns else {
            throw STTClientError.wrongMode
        }
        try requireConnected()

        // Compact, stable close message (unverified field shape).
        try await sendText("{\"type\":\"close\"}")

        var accumulator = TurnsTranscriptAccumulator()
        while let frame = try await receiveFrame() {
            let event = STTEventParser.parse(frame)
            if case let .error(message) = event {
                throw STTClientError.transportError(sanitize(message, apiKey: currentKey()))
            }
            accumulator.apply(event)
        }
        await close()
        return accumulator.questionText
    }

    /// Closes the transport. Idempotent; later operations throw `.alreadyClosed`.
    public func close() async {
        let shouldClose: Bool = lock.withLock {
            if state == .closed {
                return false
            }
            state = .closed
            return true
        }
        guard shouldClose else {
            return
        }
        await transport.close()
    }

    private func requireConnected() throws {
        let current: State = lock.withLock { state }
        switch current {
        case .closed:
            throw STTClientError.alreadyClosed
        case .connected:
            return
        case .idle, .connecting:
            throw STTClientError.notConnected
        }
    }

    private func currentKey() -> String? {
        apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendText(_ text: String) async throws {
        do {
            try await transport.send(text)
        } catch let error as STTTransportError {
            throw STTClientError.transportError(sanitize(error.reason, apiKey: currentKey()))
        } catch {
            throw STTClientError.transportError("send failed")
        }
    }

    private func sendData(_ data: Data) async throws {
        do {
            try await transport.send(data)
        } catch let error as STTTransportError {
            throw STTClientError.transportError(sanitize(error.reason, apiKey: currentKey()))
        } catch {
            throw STTClientError.transportError("send failed")
        }
    }

    private func receiveFrame() async throws -> STTFrame? {
        do {
            return try await transport.receive()
        } catch let error as STTTransportError {
            throw STTClientError.transportError(sanitize(error.reason, apiKey: currentKey()))
        } catch {
            throw STTClientError.transportError("receive failed")
        }
    }

    private func sanitize(_ message: String, apiKey: String?) -> String {
        guard let apiKey, !apiKey.isEmpty else {
            return message
        }
        return message.replacingOccurrences(of: apiKey, with: "[redacted]")
    }

    private static func cappedKeyterms(_ terms: [String]) -> [String] {
        let maxTerms = 100
        let maxCharacters = 1_200
        var result: [String] = []
        var characters = 0
        for raw in terms {
            if result.count >= maxTerms {
                break
            }
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if term.isEmpty {
                continue
            }
            let addition = result.isEmpty ? term.count : term.count + 1
            if characters + addition > maxCharacters {
                break
            }
            characters += addition
            result.append(term)
        }
        return result
    }
}

/// Idle windows used to close an otherwise idle Cartesia STT session.
public enum STTIdleWindow: Equatable, Sendable {
    case firstListen
    case followUp

    public var duration: Duration {
        switch self {
        case .firstListen:
            return .seconds(20)
        case .followUp:
            return .seconds(8)
        }
    }
}

/// Tracks one idle-close timer and invokes `onTimeout` only for the current arm.
///
/// Every arm or disarm advances a generation counter under a lock. A sleeping
/// task checks that generation (and cancellation) before firing, so a stale or
/// cancelled timer can never invoke `onTimeout`; `onTimeout` runs outside the
/// lock. The sleep is injected so tests never wait on a real clock.
public final class CartesiaIdleCloseController: @unchecked Sendable {
    private let sleep: @Sendable (Duration) async -> Void
    private let onTimeout: @Sendable () -> Void
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var armed = false
    private var currentDuration: Duration?
    private var task: Task<Void, Never>?

    public init(
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        },
        onTimeout: @escaping @Sendable () -> Void
    ) {
        self.sleep = sleep
        self.onTimeout = onTimeout
    }

    public var isArmed: Bool {
        lock.withLock { armed }
    }

    public var armedDuration: Duration? {
        lock.withLock { currentDuration }
    }

    /// Starts a fresh idle timer for `window`, replacing any previous timer.
    public func arm(_ window: STTIdleWindow) {
        let duration = window.duration
        lock.lock()
        generation &+= 1
        let token = generation
        task?.cancel()
        armed = true
        currentDuration = duration
        task = Task { [weak self, sleep] in
            await sleep(duration)
            guard !Task.isCancelled else { return }
            self?.fire(ifGeneration: token)
        }
        lock.unlock()
    }

    /// Stops any current timer. Safe to call repeatedly or before arming.
    public func disarm() {
        lock.withLock {
            generation &+= 1
            task?.cancel()
            task = nil
            armed = false
            currentDuration = nil
        }
    }

    /// A turn start cancels the current idle timer; all other events leave it run.
    public func handle(_ event: STTEvent) {
        if event == .turnStart {
            disarm()
        }
    }

    deinit {
        task?.cancel()
    }

    private func fire(ifGeneration token: UInt64) {
        let shouldFire: Bool = lock.withLock {
            guard armed, generation == token else {
                return false
            }
            armed = false
            currentDuration = nil
            task = nil
            return true
        }
        if shouldFire {
            onTimeout()
        }
    }
}
