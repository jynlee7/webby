import Foundation
import Testing
@testable import WebbyVoice

@Suite struct WebSocketTransportTests {
    @Test func handshakeGateStaysPendingUntilOpenedAndResolvesOnce() async throws {
        let gate = WebSocketHandshakeGate()
        let waiter = Task { try await gate.wait() }

        await Task.yield()
        #expect(!gate.isResolved)
        #expect(gate.resolvedOutcome == nil)

        gate.resolve(.opened)
        try await waiter.value

        #expect(gate.isResolved)
        #expect(gate.resolvedOutcome == .opened)

        // Stale or duplicate callbacks must not change the result or crash.
        gate.resolve(.failed(.disconnected("late failure")))
        gate.resolve(.cancelled)
        #expect(gate.resolvedOutcome == .opened)
    }

    @Test func handshakeGateBuffersFailureBeforeWait() async {
        let gate = WebSocketHandshakeGate()
        let expected = STTTransportError.disconnected("HTTP 401")
        gate.resolve(.failed(expected))

        do {
            try await gate.wait()
            Issue.record("wait should throw the buffered handshake failure")
        } catch let error as STTTransportError {
            #expect(error == expected)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func handshakeGateFailureResolvesWaitingConnect() async {
        let gate = WebSocketHandshakeGate()
        let waiter = Task { try await gate.wait() }
        await Task.yield()

        gate.resolve(.failed(.disconnected("offline")))
        do {
            try await waiter.value
            Issue.record("wait should throw on handshake failure")
        } catch let error as STTTransportError {
            #expect(error == .disconnected("offline"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(gate.resolvedOutcome == .failed(.disconnected("offline")))
    }

    @Test func handshakeGateCancellationResolvesPendingAndSubsequentWait() async {
        let gate = WebSocketHandshakeGate()
        let waiter = Task { try await gate.wait() }
        await Task.yield()
        waiter.cancel()

        do {
            try await waiter.value
            Issue.record("cancelled wait should throw")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(gate.resolvedOutcome == .cancelled)

        let second = WebSocketHandshakeGate()
        second.resolve(.cancelled)
        do {
            try await second.wait()
            Issue.record("cancelled gate should throw")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func handshakeErrorsPreserveStatusAndReachabilityClues() throws {
        let url = try #require(URL(string: "wss://api.cartesia.ai/stt/websocket"))

        let unauthorized = try #require(
            HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)
        )
        let forbidden = try #require(
            HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
        )
        #expect(
            URLSessionWebSocketTransport.handshakeFailure(response: unauthorized, error: nil)
                == .disconnected("HTTP 401")
        )
        #expect(
            URLSessionWebSocketTransport.handshakeFailure(response: forbidden, error: nil)
                == .disconnected("HTTP 403")
        )

        let offline = NSError(
            domain: NSURLErrorDomain,
            code: URLError.notConnectedToInternet.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "request failed with test-secret-key"]
        ) as Error
        let offlineFailure = URLSessionWebSocketTransport.handshakeFailure(
            response: nil,
            error: offline
        )
        #expect(offlineFailure == .disconnected("offline"))
        #expect(!String(describing: offlineFailure).contains("test-secret-key"))

        let hostFailure = NSError(
            domain: NSURLErrorDomain,
            code: URLError.cannotFindHost.rawValue,
            userInfo: nil
        ) as Error
        #expect(
            URLSessionWebSocketTransport.handshakeFailure(response: nil, error: hostFailure)
                == .disconnected("unreachable")
        )

        let timeout = NSError(
            domain: NSURLErrorDomain,
            code: URLError.timedOut.rawValue,
            userInfo: nil
        ) as Error
        #expect(
            URLSessionWebSocketTransport.handshakeFailure(response: nil, error: timeout)
                == .disconnected("timed out")
        )

        #expect(
            URLSessionWebSocketTransport.handshakeFailure(response: nil, error: nil)
                == .disconnected("connection closed before open")
        )
    }

    @Test func invalidURLFailsBeforeCreatingAHandshake() async {
        let transport = URLSessionWebSocketTransport()
        do {
            try await transport.connect(
                url: URL(string: "https://example.com")!,
                headers: ["X-API-Key": "test-secret-key"]
            )
            Issue.record("invalid scheme should throw")
        } catch let error as STTTransportError {
            #expect(error == .invalidURL)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        await transport.close()
    }
}
