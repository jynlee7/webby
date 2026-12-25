import Foundation
import Testing
@testable import WebbyVoice

private let testSession = UUID(uuidString: "00000000-0000-0000-0000-000000000023")!
private let testKey = "test-secret-key"

private final class FakeTransport: WebSocketTransport, @unchecked Sendable {
    private enum Step {
        case frame(STTFrame)
        case end
        case failure(STTTransportError)
    }

    private let lock = NSLock()
    private var steps: [Step] = []
    private var log: [String] = []
    private var connectURLs: [URL] = []
    private var connectHeaders: [[String: String]] = []
    private var sends: [STTFrame] = []
    private var closes = 0
    private var connectFailure: STTTransportError?
    private var sendFailure: STTTransportError?

    func enqueue(_ frame: STTFrame) {
        lock.withLock { steps.append(.frame(frame)) }
    }

    func enqueueEnd() {
        lock.withLock { steps.append(.end) }
    }

    func enqueueFailure(_ error: STTTransportError) {
        lock.withLock { steps.append(.failure(error)) }
    }

    func failConnect(_ error: STTTransportError?) {
        lock.withLock { connectFailure = error }
    }

    func failSend(_ error: STTTransportError?) {
        lock.withLock { sendFailure = error }
    }

    var recordedSends: [STTFrame] {
        lock.withLock { sends }
    }

    var recordedConnectURLs: [URL] {
        lock.withLock { connectURLs }
    }

    var recordedConnectHeaders: [[String: String]] {
        lock.withLock { connectHeaders }
    }

    var recordedLog: [String] {
        lock.withLock { log }
    }

    var closeCount: Int {
        lock.withLock { closes }
    }

    func connect(url: URL, headers: [String: String]) async throws {
        if let failure = lock.withLock({ connectFailure }) {
            throw failure
        }
        lock.withLock {
            connectURLs.append(url)
            connectHeaders.append(headers)
            log.append("connect")
        }
    }

    func send(_ text: String) async throws {
        if let failure = lock.withLock({ sendFailure }) {
            throw failure
        }
        lock.withLock {
            sends.append(.text(text))
            log.append("sendText")
        }
    }

    func send(_ data: Data) async throws {
        if let failure = lock.withLock({ sendFailure }) {
            throw failure
        }
        lock.withLock {
            sends.append(.binary(data))
            log.append("sendData")
        }
    }

    func receive() async throws -> STTFrame? {
        let step: Step = lock.withLock {
            if steps.isEmpty {
                return .end
            }
            return steps.removeFirst()
        }
        switch step {
        case let .frame(frame):
            lock.withLock { log.append("receiveFrame") }
            return frame
        case .end:
            lock.withLock { log.append("receiveEnd") }
            return nil
        case let .failure(error):
            lock.withLock { log.append("receiveFailure") }
            throw error
        }
    }

    func close() async {
        lock.withLock {
            closes += 1
            log.append("close")
        }
    }
}

private func audioFrame(padded: Bool = false) -> PCMFrame {
    let bytes = Data(repeating: 0x2A, count: PCMFrame.byteCount)
    return PCMFrame(
        session: testSession,
        sequence: 3,
        bytes: bytes,
        validSampleCount: padded ? PCMFrame.samplesPerFrame - 1 : PCMFrame.samplesPerFrame
    )!
}

private func clientError<T>(_ operation: () async throws -> T) async -> STTClientError? {
    do {
        _ = try await operation()
        return nil
    } catch let error as STTClientError {
        return error
    } catch {
        return nil
    }
}

private func queryValues(_ url: URL, name: String) -> [String] {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return []
    }
    return components.queryItems?.filter { $0.name == name }.compactMap(\.value) ?? []
}

// MARK: - URL construction

@Test func manualURLContainsExpectedParametersAndNoKey() throws {
    let url = try #require(CartesiaSTTClient.makeURL(mode: .manual))
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

    #expect(components.scheme == "wss")
    #expect(components.host == "api.cartesia.ai")
    #expect(components.path == "/stt/websocket")
    #expect(queryValues(url, name: "encoding") == ["pcm_s16le"])
    #expect(queryValues(url, name: "sample_rate") == ["16000"])
    #expect(queryValues(url, name: "cartesia_version") == ["2026-08-14"])
    #expect(queryValues(url, name: "model") == ["ink-2"])
    #expect(queryValues(url, name: "language").isEmpty)
    #expect(queryValues(url, name: "keyterm").isEmpty)
    #expect(!url.absoluteString.contains(testKey))
    #expect(!url.absoluteString.lowercased().contains("api_key"))
    #expect(!url.absoluteString.lowercased().contains("x-api-key"))
}

@Test func turnsURLUsesTurnsPathAndInk2() throws {
    let url = try #require(CartesiaSTTClient.makeURL(mode: .turns, language: "en", keyterms: ["alpha"]))
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

    #expect(components.path == "/stt/turns/websocket")
    #expect(queryValues(url, name: "cartesia_version") == ["2026-08-14"])
    #expect(queryValues(url, name: "model") == ["ink-2"])
    #expect(queryValues(url, name: "language").isEmpty)
    #expect(queryValues(url, name: "keyterm") == ["alpha"])
}

@Test func manualLanguageOverrideUsesWhisperAndLanguageCode() throws {
    let url = try #require(CartesiaSTTClient.makeURL(mode: .manual, language: "fr"))
    #expect(queryValues(url, name: "model") == ["ink-whisper-2025-06-04"])
    #expect(queryValues(url, name: "language") == ["fr"])
}

@Test func keytermsSkipEmptyAndRespectCaps() throws {
    let terms = (0..<150).map { "term\($0)" }
    let url = try #require(
        CartesiaSTTClient.makeURL(
            mode: .manual,
            keyterms: ["", "   ", "one", "two"] + terms
        )
    )
    let values = queryValues(url, name: "keyterm")
    #expect(values.first == "one")
    #expect(values.dropFirst().first == "two")
    #expect(!values.contains(""))
    #expect(values.count <= 100)

    let longTerms = (0..<100).map { String(repeating: "a", count: 40) + "\($0)" }
    let longURL = try #require(CartesiaSTTClient.makeURL(mode: .manual, keyterms: longTerms))
    let longValues = queryValues(longURL, name: "keyterm")
    #expect(longValues.count <= 100)
    let totalCharacters = longValues.reduce(0) { $0 + $1.count } + max(0, longValues.count - 1)
    #expect(totalCharacters <= 1_200)
}

@Test func requestHeadersCarryKeyOnlyInHeader() {
    let headers = CartesiaSTTClient.requestHeaders(apiKey: testKey)
    #expect(headers == ["X-API-Key": testKey])
}

// MARK: - Event parsing

@Test func parsesJSONEvents() {
    #expect(parse(.text(#"{"type":"connected"}"#)) == .connected)
    #expect(
        parse(.text(#"{"type":"transcript","text":"hello","is_final":true}"#))
            == .transcript(text: "hello", isFinal: true)
    )
    #expect(
        parse(.text(#"{"type":"transcript","text":"hel","extra":1}"#))
            == .transcript(text: "hel", isFinal: false)
    )
    #expect(parse(.text(#"{"type":"turn.start","id":"t1"}"#)) == .turnStart)
    #expect(parse(.text(#"{"type":"turn.update","transcript":"draft"}"#)) == .turnUpdate(transcript: "draft"))
    #expect(parse(.text(#"{"type":"turn.eager_end"}"#)) == .turnEagerEnd)
    #expect(parse(.text(#"{"type":"turn.end","transcript":"final"}"#)) == .turnEnd(transcript: "final"))
    #expect(parse(.text(#"{"type":"error","message":"bad request"}"#)) == .error("bad request"))
    #expect(parse(.text(#"{"type":"error","error":"denied"}"#)) == .error("denied"))
    #expect(parse(.text(#"{"type":"flush_done"}"#)) == .flushDone)
    #expect(parse(.text(#"{"type":"done"}"#)) == .done)
}

@Test func parsesPlainControlFramesAndUnknowns() {
    #expect(parse(.text("flush_done")) == .flushDone)
    #expect(parse(.text("done")) == .done)
    #expect(parse(.text(#"{"type":"future.event","x":1}"#)) == .unknown("future.event"))
    if case .unknown = parse(.text("not json")) {
        // expected
    } else {
        Issue.record("malformed JSON should parse as unknown")
    }
    if case .unknown = parse(.binary(Data([0x00, 0x01]))) {
        // expected
    } else {
        Issue.record("binary frame should parse as unknown")
    }
}

// MARK: - Accumulators

@Test func manualAccumulatorKeepsOnlyFinalTextVerbatim() {
    var accumulator = ManualTranscriptAccumulator()
    accumulator.apply(.transcript(text: "partial", isFinal: false))
    accumulator.apply(.transcript(text: " Hello ", isFinal: true))
    accumulator.apply(.connected)
    accumulator.apply(.transcript(text: " world\n", isFinal: true))
    accumulator.apply(.transcript(text: "late partial", isFinal: false))

    #expect(accumulator.text == " Hello  world\n")
}

@Test func turnsAccumulatorReplacesLivePreviewAndJoinsEndedTurns() {
    var accumulator = TurnsTranscriptAccumulator()
    accumulator.apply(.turnUpdate(transcript: "draft"))
    #expect(accumulator.liveText == "draft")
    accumulator.apply(.turnUpdate(transcript: "final draft"))
    #expect(accumulator.liveText == "final draft")
    accumulator.apply(.turnEnd(transcript: "First?"))
    #expect(accumulator.liveText == "")
    accumulator.apply(.turnEnd(transcript: ""))
    accumulator.apply(.turnUpdate(transcript: "ignored live"))
    accumulator.apply(.turnEnd(transcript: "Second?"))
    accumulator.apply(.turnEagerEnd)

    #expect(accumulator.endedTurns == ["First?", "", "Second?"])
    #expect(accumulator.questionText == "First? Second?")
}

// MARK: - Client

@Test func missingCredentialThrowsWithoutTouchingTransport() async {
    for key in [nil, "", "   "] as [String?] {
        let fake = FakeTransport()
        let client = CartesiaSTTClient(mode: .manual, apiKey: key, transport: fake)
        let error = await clientError { try await client.connect() }
        #expect(error == .missingCredential)
        #expect(fake.recordedConnectURLs.isEmpty)
        #expect(fake.recordedLog.isEmpty)
    }
}

@Test func operationsBeforeConnectAndAfterCloseThrow() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)

    #expect(await clientError { try await client.sendAudio(audioFrame()) } == .notConnected)
    #expect(await clientError { try await client.nextEvent() } == .notConnected)
    #expect(await clientError { try await client.stopManual() } == .notConnected)
    #expect(await clientError { try await client.finishTurns() } == .wrongMode)
}

@Test func connectSendsKeyInHeaderAndDuplicateConnectIsNoOp() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)

    try await client.connect()
    try await client.connect()

    #expect(fake.recordedConnectURLs.count == 1)
    let url = try #require(fake.recordedConnectURLs.first)
    #expect(fake.recordedConnectHeaders.first == ["X-API-Key": testKey])
    #expect(!url.absoluteString.contains(testKey))
    #expect(queryValues(url, name: "cartesia_version") == ["2026-08-14"])
    #expect(client.requestURL?.absoluteString.contains(testKey) == false)
}

@Test func sendAudioSendsUnpaddedBinaryAndRejectsPadded() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    let full = audioFrame()
    try await client.sendAudio(full)
    #expect(fake.recordedSends == [.binary(full.bytes)])

    let error = await clientError { try await client.sendAudio(audioFrame(padded: true)) }
    #expect(error == .invalidAudioFrame)
    #expect(fake.recordedSends == [.binary(full.bytes)])
}

@Test func manualStopOrdersFinalizeFlushDoneCloseDoneAndEOF() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()
    try await client.sendAudio(audioFrame())

    // After "finalize".
    fake.enqueue(.text(#"{"type":"transcript","text":"partial","is_final":false}"#))
    fake.enqueue(.text(#"{"type":"transcript","text":"Hello ","is_final":true}"#))
    fake.enqueue(.text("flush_done"))
    // After "close".
    fake.enqueue(.text(#"{"type":"transcript","text":"world","is_final":true}"#))
    fake.enqueue(.text("done"))
    // After "done", drained to EOF.
    fake.enqueue(.text(#"{"type":"transcript","text":"!","is_final":true}"#))
    fake.enqueueEnd()

    let text = try await client.stopManual()

    #expect(text == "Hello world!")
    let sends = fake.recordedSends
    #expect(sends.count == 3)
    #expect(sends[0] == .binary(audioFrame().bytes))
    #expect(sends[1] == .text("finalize"))
    #expect(sends[2] == .text("close"))
    #expect(fake.recordedLog == [
        "connect",
        "sendData",
        "sendText",
        "receiveFrame",
        "receiveFrame",
        "receiveFrame",
        "sendText",
        "receiveFrame",
        "receiveFrame",
        "receiveFrame",
        "receiveEnd",
        "close",
    ])
}

@Test func manualStopAcceptsJSONFinalizationAcknowledgments() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    // Cartesia sends JSON objects for finalization acknowledgments on the live socket.
    fake.enqueue(.text(#"{"type":"transcript","text":"Hello","is_final":true}"#))
    fake.enqueue(.text(#"{"type":"flush_done"}"#))
    fake.enqueue(.text(#"{"type":"transcript","text":" world","is_final":true}"#))
    fake.enqueue(.text(#"{"type":"done"}"#))
    fake.enqueueEnd()

    let text = try await client.stopManual()

    #expect(text == "Hello world")
    let sends = fake.recordedSends
    #expect(sends.count == 2)
    #expect(sends[0] == .text("finalize"))
    #expect(sends[1] == .text("close"))
}

@Test func manualStopThrowsOnErrorEventAndDoesNotSendClose() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    fake.enqueue(.text(#"{"type":"error","message":"rejected \#(testKey)"}"#))

    let error = await clientError { try await client.stopManual() }
    #expect(error == .transportError("rejected [redacted]"))
    #expect(fake.recordedSends == [.text("finalize")])

    if let error {
        #expect(!String(describing: error).contains(testKey))
    }
}

@Test func manualStopThrowsOnPrematureEOFWithoutSendingClose() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    fake.enqueueEnd()

    let error = await clientError { try await client.stopManual() }
    #expect(error == .transportError("connection closed before flush_done"))
    #expect(fake.recordedSends == [.text("finalize")])
}

@Test func turnsFinishSendsCloseJSONAndAppliesEventsUntilEOF() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .turns, apiKey: testKey, transport: fake)
    try await client.connect()

    fake.enqueue(.text(#"{"type":"turn.update","transcript":"draft"}"#))
    fake.enqueue(.text(#"{"type":"turn.update","transcript":"better draft"}"#))
    fake.enqueue(.text(#"{"type":"turn.end","transcript":"First question?"}"#))
    fake.enqueue(.text(#"{"type":"turn.end","transcript":""}"#))
    fake.enqueue(.text(#"{"type":"turn.update","transcript":"ignored"}"#))
    fake.enqueue(.text(#"{"type":"turn.end","transcript":"Second question?"}"#))
    fake.enqueueEnd()

    let text = try await client.finishTurns()

    #expect(text == "First question? Second question?")
    #expect(fake.recordedSends == [.text(#"{"type":"close"}"#)])
}

@Test func wrongModeIsRejected() async throws {
    let fake = FakeTransport()
    let turnsClient = CartesiaSTTClient(mode: .turns, apiKey: testKey, transport: fake)
    try await turnsClient.connect()
    #expect(await clientError { try await turnsClient.stopManual() } == .wrongMode)

    let manualFake = FakeTransport()
    let manualClient = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: manualFake)
    try await manualClient.connect()
    #expect(await clientError { try await manualClient.finishTurns() } == .wrongMode)
}

@Test func closeIsIdempotentAndLaterOperationsThrowAlreadyClosed() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    await client.close()
    await client.close()

    #expect(fake.closeCount == 1)
    #expect(await clientError { try await client.connect() } == .alreadyClosed)
    #expect(await clientError { try await client.sendAudio(audioFrame()) } == .alreadyClosed)
    #expect(await clientError { try await client.nextEvent() } == .alreadyClosed)
    #expect(await clientError { try await client.stopManual() } == .alreadyClosed)
}

@Test func transportErrorsAreMappedAndSanitized() async throws {
    let fake = FakeTransport()
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)
    try await client.connect()

    fake.failSend(.sendFailed("failed for \(testKey)"))
    let error = await clientError { try await client.sendAudio(audioFrame()) }
    #expect(error == .transportError("failed for [redacted]"))
    if let error {
        #expect(!String(describing: error).contains(testKey))
    }
}

@Test func connectFailureRevertsToIdleAndAllowsRetry() async {
    let fake = FakeTransport()
    fake.failConnect(.disconnected("offline"))
    let client = CartesiaSTTClient(mode: .manual, apiKey: testKey, transport: fake)

    #expect(await clientError { try await client.connect() } == .transportError("offline"))
    fake.failConnect(nil)
    let retryError = await clientError {
        try await client.connect()
        return true
    }
    #expect(retryError == nil)
    #expect(fake.recordedConnectURLs.count == 1)
}
