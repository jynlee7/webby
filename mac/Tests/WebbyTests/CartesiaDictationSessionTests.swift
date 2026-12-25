import Foundation
import Testing
import WebbyCore
import WebbyVoice
@testable import Webby

private let testSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D5")!

private enum TestFailure: Error {
    case boom
}

private func makeFrame(sequence: UInt64, padded: Bool = false) -> PCMFrame {
    let bytes = Data(repeating: UInt8(truncatingIfNeeded: sequence), count: PCMFrame.byteCount)
    return PCMFrame(
        session: testSessionID,
        sequence: sequence,
        bytes: bytes,
        validSampleCount: padded ? 120 : PCMFrame.samplesPerFrame
    )!
}

private final class FakeClient: CartesiaSTTConnecting, @unchecked Sendable {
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

    func enqueueFailure(_ error: Error) {
        let waiter: CheckedContinuation<STTEvent?, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst().continuation
            }
            pending.append(.failure(error))
            return nil
        }
        waiter?.resume(throwing: error)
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

private final class FailingHandshakeTransport: WebSocketTransport, @unchecked Sendable {
    let error: STTTransportError

    init(error: STTTransportError) {
        self.error = error
    }

    func connect(url: URL, headers: [String: String]) async throws {
        throw error
    }

    func send(_ text: String) async throws {}
    func send(_ data: Data) async throws {}
    func receive() async throws -> STTFrame? { nil }
    func close() async {}
}

@MainActor
private final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)

    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

@MainActor
private final class Probe {
    var consentChecks = 0
    var keyReads = 0
    var keytermsCalls = 0
    var factoryCalls: [(String, [String])] = []
}

@MainActor
private func makeSession(
    client: FakeClient,
    clock: FakeClock,
    consent: Bool = true,
    key: Result<CredentialValue?, Error> = .success(CredentialValue(secret: "test-key")),
    terms: [String] = [],
    probe: Probe = Probe()
) -> CartesiaDictationSession {
    CartesiaDictationSession(
        hasConsent: {
            probe.consentChecks += 1
            return consent
        },
        keyLookup: {
            probe.keyReads += 1
            return try key.get()
        },
        keyterms: {
            probe.keytermsCalls += 1
            return terms
        },
        clientFactory: { apiKey, keyterms in
            probe.factoryCalls.append((apiKey, keyterms))
            return client
        },
        now: { clock.now }
    )
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<1_000 {
        if condition() {
            return
        }
        await Task.yield()
    }
}

@MainActor
@Suite struct CartesiaDictationSessionTests {
    @Test func consentRequiredBlocksClientCreationConnectionAndAudio() async {
        let client = FakeClient()
        let clock = FakeClock()
        let probe = Probe()
        let session = makeSession(
            client: client,
            clock: clock,
            consent: false,
            probe: probe
        )

        let outcome = await session.begin()

        #expect(outcome == .consentRequired)
        #expect(session.requiresConsent)
        #expect(probe.keyReads == 1)
        #expect(probe.consentChecks == 1)
        #expect(probe.keytermsCalls == 0)
        #expect(probe.factoryCalls.isEmpty)
        #expect(client.connectCalls == 0)

        let sent = await session.send(makeFrame(sequence: 1))
        #expect(!sent)
        #expect(client.sentFrames.isEmpty)
        #expect(probe.factoryCalls.isEmpty)
    }

    @Test func missingKeyFallsBackWithoutRequiringConsent() async {
        let client = FakeClient()
        let probe = Probe()
        let session = makeSession(
            client: client,
            clock: FakeClock(),
            consent: false,
            key: .success(nil),
            probe: probe
        )

        let outcome = await session.begin()

        #expect(outcome == .fallback(.noKey))
        #expect(!session.requiresConsent)
        #expect(probe.keyReads == 1)
        #expect(probe.consentChecks == 0)
        #expect(probe.keytermsCalls == 0)
        #expect(probe.factoryCalls.isEmpty)
        #expect(client.connectCalls == 0)
        #expect(client.sentFrames.isEmpty)
    }

    @Test func missingKeyAndKeychainFailureFallBack() async {
        let clock = FakeClock()
        let missingSession = makeSession(
            client: FakeClient(),
            clock: clock,
            key: .success(nil)
        )
        let missing = await missingSession.begin()
        #expect(missing == .fallback(.noKey))

        let failingSession = makeSession(
            client: FakeClient(),
            clock: clock,
            key: .failure(CredentialProviderError.denied(.cartesiaAPIKey))
        )
        let failing = await failingSession.begin()
        #expect(failing == .fallback(.keychainUnavailable))

        let emptySession = makeSession(
            client: FakeClient(),
            clock: clock,
            key: .success(CredentialValue(secret: "   "))
        )
        let empty = await emptySession.begin()
        #expect(empty == .fallback(.invalidKey))
    }

    @Test func connectFailuresAreClassified() async {
        let cases: [(Error, CartesiaDictationSession.FallbackReason)] = [
            (STTClientError.transportError("HTTP 401"), .invalidKey),
            (STTClientError.transportError("403 forbidden"), .invalidKey),
            (STTClientError.transportError("network unreachable"), .unreachable),
            (STTClientError.transportError("connection failed"), .connectFailed),
            (TestFailure.boom, .connectFailed),
        ]

        for (error, expected) in cases {
            let client = FakeClient()
            client.connectError = error
            let session = makeSession(client: client, clock: FakeClock())

            let outcome = await session.begin()

            #expect(outcome == .fallback(expected))
            #expect(client.connectCalls == 1)
            #expect(client.closeCalls >= 1)
        }
    }

    @Test func transportHandshakeFailuresClassifyToFallback() async {
        let cases: [(STTTransportError, CartesiaDictationSession.FallbackReason)] = [
            (.disconnected("HTTP 401"), .invalidKey),
            (.disconnected("HTTP 403"), .invalidKey),
            (.disconnected("offline"), .unreachable),
            (.disconnected("unreachable"), .unreachable),
            (.disconnected("connection closed before open"), .connectFailed),
        ]

        for (transportError, expected) in cases {
            let transport = FailingHandshakeTransport(error: transportError)
            let session = CartesiaDictationSession(
                hasConsent: { true },
                keyLookup: { CredentialValue(secret: "test-key") },
                keyterms: { [] },
                clientFactory: { apiKey, keyterms in
                    CartesiaSTTClient(
                        mode: .manual,
                        apiKey: apiKey,
                        transport: transport,
                        keyterms: keyterms
                    )
                }
            )

            let outcome = await session.begin()

            #expect(outcome == .fallback(expected))
            #expect(!String(describing: outcome).contains("test-key"))
        }
    }

    @Test func readyDeliversOnlyFinalUntrimmedTranscriptInOrder() async {
        let client = FakeClient()
        let probe = Probe()
        let session = makeSession(
            client: client,
            clock: FakeClock(),
            terms: ["Alpha", "Beta"],
            probe: probe
        )
        var texts: [String] = []
        session.onText = { texts.append($0) }

        client.enqueue(.connected)
        client.enqueue(.transcript(text: " Hel", isFinal: false))
        client.enqueue(.transcript(text: " Hel", isFinal: true))
        client.enqueue(.transcript(text: " lo ", isFinal: true))

        let outcome = await session.begin()
        #expect(outcome == .ready)
        #expect(probe.factoryCalls.count == 1)
        #expect(probe.factoryCalls.first?.0 == "test-key")
        #expect(probe.factoryCalls.first?.1 == ["Alpha", "Beta"])
        #expect(client.connectCalls == 1)

        await waitUntil { session.deliveredText == " Hel lo " }
        #expect(session.deliveredText == " Hel lo ")
        #expect(texts == [" Hel", " lo "])
        #expect(session.failureMessage == nil)

        await session.cancel()
    }

    @Test func paddedFrameIsRejectedWithoutSendingOrBuffering() async {
        let client = FakeClient()
        let session = makeSession(client: client, clock: FakeClock())
        let outcome = await session.begin()
        #expect(outcome == .ready)

        let rejected = await session.send(makeFrame(sequence: 1, padded: true))
        #expect(!rejected)
        #expect(client.sentFrames.isEmpty)
        #expect(session.failureMessage == nil)
        #expect(!session.canRetry)

        let accepted = await session.send(makeFrame(sequence: 2))
        #expect(accepted)
        #expect(client.sentFrames == [makeFrame(sequence: 2)])

        await session.cancel()
    }

    @Test func sendFailureKeepsDeliveredTextAndRetryFramesInOrder() async {
        let client = FakeClient()
        let session = makeSession(client: client, clock: FakeClock())
        var texts: [String] = []
        var failures: [String] = []
        session.onText = { texts.append($0) }
        session.onFailure = { failures.append($0) }

        let outcome = await session.begin()
        #expect(outcome == .ready)

        client.enqueue(.transcript(text: "kept", isFinal: true))
        await waitUntil { session.deliveredText == "kept" }

        let first = makeFrame(sequence: 1)
        let second = makeFrame(sequence: 2)
        let firstSent = await session.send(first)
        #expect(firstSent)
        client.sendError = STTClientError.transportError("send failed")
        let secondSent = await session.send(second)
        #expect(!secondSent)

        await waitUntil { !failures.isEmpty }
        #expect(failures.count == 1)
        #expect(session.failureMessage != nil)
        #expect(session.deliveredText == "kept")
        #expect(texts == ["kept"])
        #expect(session.canRetry)

        let frames = session.takeRetryFrames()
        #expect(frames == [first, second])
        #expect(!session.canRetry)
        #expect(session.takeRetryFrames().isEmpty)
    }

    @Test func eventErrorAndEOFTriggerFailureWithRetry() async {
        for useEOF in [false, true] {
            let client = FakeClient()
            let session = makeSession(client: client, clock: FakeClock())
            var failures: [String] = []
            session.onFailure = { failures.append($0) }

            let outcome = await session.begin()
            #expect(outcome == .ready)
            client.enqueue(.transcript(text: "kept", isFinal: true))
            await waitUntil { session.deliveredText == "kept" }

            let frame = makeFrame(sequence: 1)
            let sent = await session.send(frame)
            #expect(sent)

            if useEOF {
                client.enqueue(nil)
            } else {
                client.enqueue(.error("boom"))
            }
            await waitUntil { !failures.isEmpty }

            #expect(failures.count == 1)
            #expect(session.deliveredText == "kept")
            #expect(session.failureMessage != nil)
            #expect(session.canRetry)
            let retryFrames = session.takeRetryFrames()
            #expect(retryFrames == [frame])
        }
    }

    @Test func retryDismissAndExpiryReleaseBuffer() async {
        let clock = FakeClock()
        let client = FakeClient()
        let session = makeSession(client: client, clock: clock)
        session.onFailure = { _ in }
        let firstOutcome = await session.begin()
        #expect(firstOutcome == .ready)
        client.sendError = TestFailure.boom
        let firstSent = await session.send(makeFrame(sequence: 1))
        #expect(!firstSent)
        await waitUntil { session.failureMessage != nil }
        #expect(session.canRetry)

        session.dismissRetry()
        #expect(!session.canRetry)
        #expect(session.takeRetryFrames().isEmpty)

        let secondClient = FakeClient()
        let secondSession = makeSession(client: secondClient, clock: clock)
        secondSession.onFailure = { _ in }
        let secondOutcome = await secondSession.begin()
        #expect(secondOutcome == .ready)
        secondClient.sendError = TestFailure.boom
        let secondSent = await secondSession.send(makeFrame(sequence: 2))
        #expect(!secondSent)
        await waitUntil { secondSession.failureMessage != nil }
        #expect(secondSession.canRetry)

        clock.advance(119)
        #expect(secondSession.canRetry)
        clock.advance(2)
        #expect(!secondSession.canRetry)
        #expect(secondSession.takeRetryFrames().isEmpty)
    }

    @Test func finishSuccessDeliversFinalTextAndClearsRetryBuffer() async {
        let client = FakeClient()
        let session = makeSession(client: client, clock: FakeClock())
        var texts: [String] = []
        session.onText = { texts.append($0) }

        let beginOutcome = await session.begin()
        #expect(beginOutcome == .ready)
        client.enqueue(.transcript(text: "hello", isFinal: true))
        await waitUntil { session.deliveredText == "hello" }
        let sent = await session.send(makeFrame(sequence: 1))
        #expect(sent)
        client.stopResult = .success(" world")

        let result = await session.finish()

        #expect(result == .success("hello world"))
        #expect(session.deliveredText == "hello world")
        #expect(texts == ["hello", " world"])
        #expect(!session.canRetry)
        #expect(session.takeRetryFrames().isEmpty)
        #expect(client.stopCalls == 1)
    }

    @Test func finishFailureKeepsCommittedTextAndRetryBuffer() async {
        let client = FakeClient()
        let session = makeSession(client: client, clock: FakeClock())
        var failures: [String] = []
        session.onFailure = { failures.append($0) }

        let beginOutcome = await session.begin()
        #expect(beginOutcome == .ready)
        client.enqueue(.transcript(text: "hello", isFinal: true))
        await waitUntil { session.deliveredText == "hello" }
        let frame = makeFrame(sequence: 1)
        let sent = await session.send(frame)
        #expect(sent)
        let error = STTClientError.transportError("done lost")
        client.stopResult = .failure(error)

        let result = await session.finish()

        #expect(result == .failure(
            message: error.description,
            committedText: "hello",
            canRetry: true
        ))
        #expect(session.deliveredText == "hello")
        #expect(session.canRetry)
        #expect(session.takeRetryFrames() == [frame])
        #expect(failures == [error.description])
    }

    @Test func cancelClearsStateIgnoresLateEventsAndIsIdempotent() async {
        let client = FakeClient()
        let session = makeSession(client: client, clock: FakeClock())
        var texts: [String] = []
        session.onText = { texts.append($0) }
        session.onFailure = { _ in }

        let beginOutcome = await session.begin()
        #expect(beginOutcome == .ready)
        client.sendError = TestFailure.boom
        let sent = await session.send(makeFrame(sequence: 1))
        #expect(!sent)
        await waitUntil { session.failureMessage != nil }
        #expect(session.canRetry)

        await session.cancel()
        #expect(!session.canRetry)
        #expect(session.takeRetryFrames().isEmpty)
        #expect(session.deliveredText.isEmpty)

        client.enqueue(.transcript(text: "late", isFinal: true))
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(session.deliveredText.isEmpty)
        #expect(texts.isEmpty)

        await session.cancel()
        #expect(client.closeCalls >= 1)
    }
}
