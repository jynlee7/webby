import Foundation

/// One frame exchanged with the speech-to-text WebSocket.
public enum STTFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

/// Errors reported by the WebSocket transport.
///
/// Associated messages are deliberately sanitized: they never contain request
/// headers, API keys, or audio/text payloads.
public enum STTTransportError: Error, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case invalidURL
    case disconnected(String)
    case sendFailed(String)

    public var description: String {
        switch self {
        case .invalidURL:
            return "Invalid WebSocket URL"
        case let .disconnected(reason):
            return "WebSocket disconnected: \(reason)"
        case let .sendFailed(reason):
            return "WebSocket send failed: \(reason)"
        }
    }

    public var debugDescription: String {
        description
    }

    /// The sanitized reason carried by the error.
    var reason: String {
        switch self {
        case .invalidURL:
            return "invalid URL"
        case let .disconnected(reason), let .sendFailed(reason):
            return reason
        }
    }
}

/// Minimal transport used by `CartesiaSTTClient`; tests substitute a fake.
///
/// `receive()` returns `nil` when the peer closed cleanly (EOF).
public protocol WebSocketTransport: AnyObject, Sendable {
    func connect(url: URL, headers: [String: String]) async throws
    func send(_ text: String) async throws
    func send(_ data: Data) async throws
    func receive() async throws -> STTFrame?
    func close() async
}

/// Testable one-shot handshake latch shared by the transport and its session
/// delegate callbacks. The first outcome wins; later or stale resolutions are
/// ignored and can never resume a continuation twice.
final class WebSocketHandshakeGate: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case opened
        case failed(STTTransportError)
        case cancelled
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Void, Error>?

    var isResolved: Bool {
        lock.withLock { outcome != nil }
    }

    var resolvedOutcome: Outcome? {
        lock.withLock { outcome }
    }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: Outcome? = lock.withLock {
                    if let outcome {
                        return outcome
                    }
                    if Task.isCancelled {
                        let cancelled = Outcome.cancelled
                        self.outcome = cancelled
                        return cancelled
                    }
                    guard self.continuation == nil else {
                        return .cancelled
                    }
                    self.continuation = continuation
                    return nil
                }
                if let immediate {
                    Self.resume(continuation, with: immediate)
                }
            }
        } onCancel: {
            self.resolve(.cancelled)
        }
    }

    func resolve(_ newOutcome: Outcome) {
        let waiting: CheckedContinuation<Void, Error>? = lock.withLock {
            guard outcome == nil else { return nil }
            outcome = newOutcome
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let waiting {
            Self.resume(waiting, with: newOutcome)
        }
    }

    private static func resume(
        _ continuation: CheckedContinuation<Void, Error>,
        with outcome: Outcome
    ) {
        switch outcome {
        case .opened:
            continuation.resume()
        case .failed(let error):
            continuation.resume(throwing: error)
        case .cancelled:
            continuation.resume(throwing: CancellationError())
        }
    }
}

/// Routes URLSession WebSocket callbacks to the transport's current pending
/// handshake. Sessions and tasks retain this router; it holds the transport
/// weakly so neither keeps the transport alive.
private final class WebSocketSessionDelegateRouter: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private weak var transport: URLSessionWebSocketTransport?

    func attach(_ transport: URLSessionWebSocketTransport) {
        lock.withLock { self.transport = transport }
    }

    private func currentTransport() -> URLSessionWebSocketTransport? {
        lock.withLock { transport }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        currentTransport()?.handshakeOpened(task: webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        currentTransport()?.handshakeClosed(task: webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        currentTransport()?.handshakeCompleted(task: task, error: error)
    }
}

/// Live WebSocket transport backed by `URLSessionWebSocketTask`.
///
/// Only sanitized errors escape this type. The API key is passed through
/// request headers, never through the URL, and is never logged. `connect`
/// awaits the WebSocket handshake outcome before returning, so authentication
/// or reachability failures surface during connection setup rather than as a
/// later midstream receive/send failure.
public final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private struct PendingConnection {
        let id: UInt64
        let task: URLSessionWebSocketTask
        let gate: WebSocketHandshakeGate
    }

    private let session: URLSession
    private let ownsSession: Bool
    private let router: WebSocketSessionDelegateRouter
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var pending: PendingConnection?
    private var generation: UInt64 = 0

    /// Creates a transport using an injected session, or a private ephemeral
    /// session with a WebSocket delegate when none is supplied.
    public init(session: URLSession? = nil) {
        let router = WebSocketSessionDelegateRouter()
        self.router = router
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = URLSession(
                configuration: .ephemeral,
                delegate: router,
                delegateQueue: nil
            )
            self.ownsSession = true
        }
        router.attach(self)
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              url.host != nil
        else {
            throw STTTransportError.invalidURL
        }
        var request = URLRequest(url: url)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let newTask = session.webSocketTask(with: request)
        newTask.delegate = router
        let gate = WebSocketHandshakeGate()
        let installed: (id: UInt64, oldTask: URLSessionWebSocketTask?, oldGate: WebSocketHandshakeGate?) = lock.withLock {
            generation &+= 1
            let oldTask = task
            let oldGate = pending?.gate
            task = newTask
            pending = PendingConnection(id: generation, task: newTask, gate: gate)
            return (generation, oldTask, oldGate)
        }
        installed.oldGate?.resolve(.failed(.disconnected("connection superseded")))
        installed.oldTask?.cancel(with: .goingAway, reason: nil)
        newTask.resume()

        do {
            try await withTaskCancellationHandler {
                try await gate.wait()
            } onCancel: { [weak self] in
                self?.cancelHandshake(id: installed.id)
            }
            if Task.isCancelled {
                cancelHandshake(id: installed.id)
                throw CancellationError()
            }
            let stillCurrent = finishHandshake(id: installed.id)
            guard stillCurrent else {
                throw STTTransportError.disconnected("connection closed before open")
            }
        } catch {
            cleanupConnection(id: installed.id)
            throw error
        }
    }

    public func send(_ text: String) async throws {
        guard let currentTask = currentTask() else {
            throw STTTransportError.sendFailed("transport is not connected")
        }
        do {
            try await currentTask.send(.string(text))
        } catch {
            throw STTTransportError.sendFailed(Self.sanitizedDescription(of: error))
        }
    }

    public func send(_ data: Data) async throws {
        guard let currentTask = currentTask() else {
            throw STTTransportError.sendFailed("transport is not connected")
        }
        do {
            try await currentTask.send(.data(data))
        } catch {
            throw STTTransportError.sendFailed(Self.sanitizedDescription(of: error))
        }
    }

    public func receive() async throws -> STTFrame? {
        guard let currentTask = currentTask() else {
            throw STTTransportError.disconnected("transport is not connected")
        }
        do {
            let message = try await currentTask.receive()
            switch message {
            case let .string(text):
                return .text(text)
            case let .data(data):
                return .binary(data)
            @unknown default:
                throw STTTransportError.disconnected("unsupported WebSocket message")
            }
        } catch let error as STTTransportError {
            throw error
        } catch {
            if Self.isCleanClose(error) {
                return nil
            }
            throw STTTransportError.disconnected(Self.sanitizedDescription(of: error))
        }
    }

    public func close() async {
        let (current, pendingGate): (URLSessionWebSocketTask?, WebSocketHandshakeGate?) = lock.withLock {
            let current = task
            let gate = pending?.gate
            task = nil
            pending = nil
            return (current, gate)
        }
        pendingGate?.resolve(.failed(.disconnected("transport closed")))
        current?.cancel(with: .normalClosure, reason: nil)
    }

    private func currentTask() -> URLSessionWebSocketTask? {
        lock.withLock { task }
    }

    fileprivate func handshakeOpened(task: URLSessionTask) {
        let gate: WebSocketHandshakeGate? = lock.withLock {
            guard let pending, pending.task === task else { return nil }
            return pending.gate
        }
        gate?.resolve(.opened)
    }

    fileprivate func handshakeClosed(task: URLSessionTask) {
        let gate: WebSocketHandshakeGate? = lock.withLock {
            guard let pending, pending.task === task else { return nil }
            return pending.gate
        }
        gate?.resolve(.failed(.disconnected("connection closed before open")))
    }

    fileprivate func handshakeCompleted(task: URLSessionTask, error: Error?) {
        let result: (WebSocketHandshakeGate?, STTTransportError) = lock.withLock {
            guard let pending, pending.task === task else {
                return (nil, .disconnected("connection failed"))
            }
            return (pending.gate, Self.handshakeFailure(response: task.response, error: error))
        }
        result.0?.resolve(.failed(result.1))
    }

    private func cancelHandshake(id: UInt64) {
        guard let removed = removeConnection(id: id) else { return }
        removed.gate.resolve(.cancelled)
        removed.task.cancel(with: .goingAway, reason: nil)
    }

    private func cleanupConnection(id: UInt64) {
        guard let removed = removeConnection(id: id) else { return }
        removed.task.cancel(with: .goingAway, reason: nil)
    }

    private func finishHandshake(id: UInt64) -> Bool {
        lock.withLock {
            guard let pending, pending.id == id else { return false }
            self.pending = nil
            return true
        }
    }

    private func removeConnection(id: UInt64) -> PendingConnection? {
        lock.withLock {
            guard let pending, pending.id == id else { return nil }
            self.pending = nil
            if task === pending.task {
                task = nil
            }
            return pending
        }
    }

    static func handshakeFailure(response: URLResponse?, error: Error?) -> STTTransportError {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            return .disconnected("HTTP \(http.statusCode)")
        }
        if let error {
            return .disconnected(sanitizedHandshakeReason(error))
        }
        return .disconnected("connection closed before open")
    }

    static func sanitizedHandshakeReason(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .timedOut:
                return "timed out"
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "offline"
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
                return "unreachable"
            case .cancelled:
                return "cancelled"
            default:
                return "\(ns.domain) error \(ns.code)"
            }
        }
        return "connection failed"
    }

    /// Treat cancellation and normal-closure status as EOF. URLSession's exact
    /// error shape for a peer close is not documented as stable, so this is a
    /// best-effort classification and may need adjustment against live traffic.
    private static func isCleanClose(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return ns.code == 1000 || ns.code == NSURLErrorCancelled
        }
        return false
    }

    /// Only the error domain and numeric code are exposed, so no request or
    /// response data can leak through an underlying error description.
    private static func sanitizedDescription(of error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) error \(ns.code)"
    }
}
