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

/// Live WebSocket transport backed by `URLSessionWebSocketTask`.
///
/// Only sanitized errors escape this type. The API key is passed through
/// request headers, never through the URL, and is never logged.
public final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private let session: URLSession
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?

    /// Creates a transport using an injected session.
    ///
    /// `connect` creates a `URLSessionWebSocketTask` from the request and calls
    /// `resume()`. It does not wait for a separate readiness signal: URLSession
    /// buffers the first send/receive until the handshake completes. (The
    /// contract's optional `sendPing` readiness probe was left out because a
    /// ping racing the handshake can report a spurious failure.)
    public init(session: URLSession = .shared) {
        self.session = session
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
        let previous: URLSessionWebSocketTask? = lock.withLock {
            let old = task
            task = newTask
            return old
        }
        previous?.cancel(with: .goingAway, reason: nil)
        newTask.resume()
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
        let current: URLSessionWebSocketTask? = lock.withLock {
            let old = task
            task = nil
            return old
        }
        current?.cancel(with: .normalClosure, reason: nil)
    }

    private func currentTask() -> URLSessionWebSocketTask? {
        lock.withLock { task }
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
