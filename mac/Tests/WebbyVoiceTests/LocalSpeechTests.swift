import AVFAudio
import Foundation
import Testing
@testable import WebbyVoice

private final class FakePermissions: @unchecked Sendable {
    private let lock = NSLock()
    private let microphoneStatusValue: SpeechAuthorization
    private let speechStatusValue: SpeechAuthorization
    private let microphoneRequestResult: SpeechAuthorization
    private let speechRequestResult: SpeechAuthorization
    private var entries: [String] = []

    init(
        microphoneStatus: SpeechAuthorization = .authorized,
        speechStatus: SpeechAuthorization = .authorized,
        microphoneRequestResult: SpeechAuthorization = .authorized,
        speechRequestResult: SpeechAuthorization = .authorized
    ) {
        self.microphoneStatusValue = microphoneStatus
        self.speechStatusValue = speechStatus
        self.microphoneRequestResult = microphoneRequestResult
        self.speechRequestResult = speechRequestResult
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    private func record(_ event: String) {
        lock.lock()
        entries.append(event)
        lock.unlock()
    }

    func permission() -> SpeechPermission {
        SpeechPermission(
            microphoneStatus: { [self] in
                record("microphoneStatus")
                return microphoneStatusValue
            },
            requestMicrophone: { [self] in
                record("requestMicrophone")
                return microphoneRequestResult
            },
            speechStatus: { [self] in
                record("speechStatus")
                return speechStatusValue
            },
            requestSpeech: { [self] in
                record("requestSpeech")
                return speechRequestResult
            }
        )
    }
}

private final class FakeSpeechSession: SpeechSession, @unchecked Sendable {
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?

    private(set) var appendCount = 0
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    var appendError: Error?
    var onFinish: (() -> Void)?
    var onAppend: ((AVAudioPCMBuffer) -> Void)?

    func append(_ buffer: AVAudioPCMBuffer) throws {
        appendCount += 1
        if let appendError {
            throw appendError
        }
        onAppend?(buffer)
    }

    func finish() {
        finishCount += 1
        onFinish?()
    }

    func cancel() {
        cancelCount += 1
    }

    func emitFinal(_ text: String) {
        onFinalText?(text)
    }

    func emitError(_ error: LocalSpeechError) {
        onError?(error)
    }
}

private final class FakeRecognizer: SpeechRecognizerProviding, @unchecked Sendable {
    var supportsOnDeviceRecognition: Bool
    var isAvailable: Bool
    private(set) var sessions: [FakeSpeechSession] = []
    private(set) var lastGeneration: Int?
    var onMakeSession: (() -> Void)?

    init(
        supportsOnDeviceRecognition: Bool = true,
        isAvailable: Bool = true
    ) {
        self.supportsOnDeviceRecognition = supportsOnDeviceRecognition
        self.isAvailable = isAvailable
    }

    func makeSession(
        generation: Int,
        onFinalText: @escaping (String) -> Void,
        onError: @escaping (LocalSpeechError) -> Void
    ) -> SpeechSession {
        lastGeneration = generation
        let session = FakeSpeechSession()
        session.onFinalText = onFinalText
        session.onError = onError
        sessions.append(session)
        onMakeSession?()
        return session
    }
}

private final class SegmentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [SpeechSegment] = []
    private var errors: [LocalSpeechError] = []

    func append(_ segment: SpeechSegment) {
        lock.lock()
        entries.append(segment)
        lock.unlock()
    }

    func append(_ error: LocalSpeechError) {
        lock.lock()
        errors.append(error)
        lock.unlock()
    }

    var segments: [SpeechSegment] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var reportedErrors: [LocalSpeechError] {
        lock.lock()
        defer { lock.unlock() }
        return errors
    }
}

private func makeBuffer() throws -> AVAudioPCMBuffer {
    let format = try #require(
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )
    )
    let buffer = try #require(
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)
    )
    buffer.frameLength = 160
    return buffer
}

private func makeLocalSpeech(
    permissions: FakePermissions,
    recognizer: FakeRecognizer?,
    finishTimeout: TimeInterval = 5,
    timeoutSleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in },
    onSegment: ((SpeechSegment) -> Void)? = nil,
    onError: ((LocalSpeechError) -> Void)? = nil
) -> LocalSpeech {
    LocalSpeech(
        locale: Locale(identifier: "en-US"),
        permission: permissions.permission(),
        recognizerFactory: { _ in
            guard let recognizer else {
                return nil
            }
            return recognizer
        },
        finishTimeout: finishTimeout,
        timeoutSleep: timeoutSleep,
        onSegment: onSegment,
        onError: onError
    )
}

private func makeLocalSpeech(
    permission: SpeechPermission,
    recognizer: FakeRecognizer
) -> LocalSpeech {
    LocalSpeech(
        locale: Locale(identifier: "en-US"),
        permission: permission,
        recognizerFactory: { _ in recognizer },
        finishTimeout: 5,
        timeoutSleep: { _ in }
    )
}

private final class AsyncRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SpeechAuthorization, Never>?
    private var waiting = false
    private var resolved: SpeechAuthorization?

    var isWaiting: Bool {
        lock.withLock { waiting }
    }

    func request() async -> SpeechAuthorization {
        await withCheckedContinuation { continuation in
            let alreadyResolved = lock.withLock { () -> SpeechAuthorization? in
                if let resolved { return resolved }
                self.continuation = continuation
                waiting = true
                return nil
            }
            if let alreadyResolved {
                continuation.resume(returning: alreadyResolved)
            }
        }
    }

    func resume(_ authorization: SpeechAuthorization) {
        let continuation = lock.withLock { () -> CheckedContinuation<SpeechAuthorization, Never>? in
            resolved = authorization
            waiting = false
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(returning: authorization)
    }
}

private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async {
    for _ in 0..<1_000 {
        if condition() {
            return
        }
        await Task.yield()
    }
}

private func isSuccess(_ result: Result<Void, LocalSpeechError>) -> Bool {
    if case .success(_) = result {
        return true
    }
    return false
}

private func isFailure(
    _ result: Result<Void, LocalSpeechError>,
    _ expected: LocalSpeechError
) -> Bool {
    if case .failure(let error) = result {
        return error == expected
    }
    return false
}

@Test func startAuthorizedForwardsBuffers() async throws {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    #expect(speech.capability() == .available)
    let result = await speech.start(generation: 1)
    #expect(isSuccess(result))

    #expect(permissions.events == ["microphoneStatus", "speechStatus"])
    #expect(recognizer.lastGeneration == 1)
    #expect(recognizer.sessions.count == 1)

    let buffer = try makeBuffer()
    #expect(speech.append(buffer) == true)
    #expect(recognizer.sessions[0].appendCount == 1)
}

@Test func notDeterminedRequestsMicrophoneThenSpeechOnce() async {
    let permissions = FakePermissions(
        microphoneStatus: .notDetermined,
        speechStatus: .notDetermined,
        microphoneRequestResult: .authorized,
        speechRequestResult: .authorized
    )
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    let result = await speech.start(generation: 1)
    #expect(isSuccess(result))
    #expect(permissions.events == [
        "microphoneStatus",
        "requestMicrophone",
        "speechStatus",
        "requestSpeech",
    ])
}

@Test func microphoneDeniedFailsWithoutRequestingSpeech() async {
    let permissions = FakePermissions(microphoneStatus: .denied)
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    let result = await speech.start(generation: 1)
    #expect(isFailure(result, .microphoneDenied))
    #expect(permissions.events == ["microphoneStatus"])
    #expect(recognizer.sessions.isEmpty)
}

@Test func microphoneRestrictedFails() async {
    let permissions = FakePermissions(microphoneStatus: .restricted)
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    let result = await speech.start(generation: 1)
    #expect(isFailure(result, .restricted))
    #expect(permissions.events == ["microphoneStatus"])
}

@Test func microphoneRequestDenialAndRestrictionMapToErrors() async {
    let deniedPermissions = FakePermissions(
        microphoneStatus: .notDetermined,
        microphoneRequestResult: .denied
    )
    let deniedSpeech = makeLocalSpeech(
        permissions: deniedPermissions,
        recognizer: FakeRecognizer()
    )
    #expect(isFailure(await deniedSpeech.start(generation: 1), .microphoneDenied))

    let restrictedPermissions = FakePermissions(
        microphoneStatus: .notDetermined,
        microphoneRequestResult: .restricted
    )
    let restrictedSpeech = makeLocalSpeech(
        permissions: restrictedPermissions,
        recognizer: FakeRecognizer()
    )
    #expect(isFailure(await restrictedSpeech.start(generation: 1), .restricted))
}

@Test func speechDeniedFails() async {
    let permissions = FakePermissions(speechStatus: .denied)
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    let result = await speech.start(generation: 1)
    #expect(isFailure(result, .speechDenied))
    #expect(permissions.events == ["microphoneStatus", "speechStatus"])
    #expect(recognizer.sessions.isEmpty)
}

@Test func speechRestrictedAndRequestDenialFail() async {
    let restrictedPermissions = FakePermissions(speechStatus: .restricted)
    let restrictedSpeech = makeLocalSpeech(
        permissions: restrictedPermissions,
        recognizer: FakeRecognizer()
    )
    #expect(isFailure(await restrictedSpeech.start(generation: 1), .restricted))

    let requestDenied = FakePermissions(
        speechStatus: .notDetermined,
        speechRequestResult: .denied
    )
    let deniedSpeech = makeLocalSpeech(
        permissions: requestDenied,
        recognizer: FakeRecognizer()
    )
    #expect(isFailure(await deniedSpeech.start(generation: 1), .speechDenied))
}

@Test func capabilityReportsUnavailableReasons() {
    let permissions = FakePermissions()

    let missing = makeLocalSpeech(permissions: permissions, recognizer: nil)
    #expect(missing.capability() == .unavailable(.unsupportedLocale))

    let unavailable = makeLocalSpeech(
        permissions: permissions,
        recognizer: FakeRecognizer(isAvailable: false)
    )
    #expect(unavailable.capability() == .unavailable(.recognizerUnavailable))

    let noOnDevice = makeLocalSpeech(
        permissions: permissions,
        recognizer: FakeRecognizer(supportsOnDeviceRecognition: false)
    )
    #expect(noOnDevice.capability() == .unavailable(.onDeviceUnavailable))
}

@Test func startFailsWhenCapabilityIsUnavailable() async {
    let permissions = FakePermissions()
    let noOnDevice = FakeRecognizer(supportsOnDeviceRecognition: false)
    let speech = makeLocalSpeech(permissions: permissions, recognizer: noOnDevice)

    let result = await speech.start(generation: 1)
    #expect(isFailure(result, .onDeviceUnavailable))
    #expect(noOnDevice.sessions.isEmpty)
}

@Test func startRejectsAlreadyRunningSession() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    #expect(isSuccess(await speech.start(generation: 1)))
    let second = await speech.start(generation: 2)
    #expect(isFailure(second, .alreadyRunning))
    #expect(recognizer.sessions.count == 1)
}

@Test func appendReturnsFalseWhenNotRunning() async throws {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)
    let buffer = try makeBuffer()

    #expect(speech.append(buffer) == false)

    #expect(isSuccess(await speech.start(generation: 1)))
    speech.cancel()
    #expect(speech.append(buffer) == false)
}

@Test func finalCumulativeCallbacksDeduplicateAndTrim() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        onSegment: { log.append($0) }
    )

    #expect(isSuccess(await speech.start(generation: 7)))
    let session = recognizer.sessions[0]
    session.onFinish = {
        session.emitFinal("  hello  ")
        session.emitFinal("hello world")
        session.emitFinal("hello world")
        session.emitFinal("   ")
    }

    let segments = await speech.finish()
    let expected = [
        SpeechSegment(generation: 7, text: "hello"),
        SpeechSegment(generation: 7, text: "world"),
    ]
    #expect(segments == expected)
    #expect(log.segments == expected)
    #expect(session.finishCount == 1)
}

@Test func finishCompletesOnFinalCallback() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let speech = makeLocalSpeech(permissions: permissions, recognizer: recognizer)

    #expect(isSuccess(await speech.start(generation: 3)))
    let session = recognizer.sessions[0]
    session.onFinish = {
        session.emitFinal("done")
    }

    let segments = await speech.finish()
    #expect(segments == [SpeechSegment(generation: 3, text: "done")])
    #expect(recognizer.sessions.count == 1)
}

@Test func staleGenerationCallbacksAreIgnored() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        onSegment: { log.append($0) }
    )

    #expect(isSuccess(await speech.start(generation: 1)))
    let oldSession = recognizer.sessions[0]
    speech.cancel()

    #expect(isSuccess(await speech.start(generation: 2)))
    let newSession = recognizer.sessions[1]

    oldSession.emitFinal("stale text")
    newSession.emitFinal("fresh text")

    #expect(log.segments == [SpeechSegment(generation: 2, text: "fresh text")])
    #expect(oldSession.cancelCount == 1)
}

@Test func cancelClearsStateAndIgnoresLateFinal() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        onSegment: { log.append($0) },
        onError: { log.append($0) }
    )

    #expect(isSuccess(await speech.start(generation: 1)))
    let session = recognizer.sessions[0]
    speech.cancel()
    session.emitFinal("late text")
    session.emitError(.recognitionFailed("late error"))

    #expect(session.cancelCount == 1)
    #expect(log.segments.isEmpty)
    #expect(log.reportedErrors.isEmpty)
    let segments = await speech.finish()
    #expect(segments.isEmpty)
}

@Test func finishTimeoutReturnsAccumulatedSegmentsAndReportsTimeout() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        finishTimeout: 30,
        timeoutSleep: { _ in },
        onSegment: { log.append($0) },
        onError: { log.append($0) }
    )

    #expect(isSuccess(await speech.start(generation: 5)))
    let session = recognizer.sessions[0]
    session.emitFinal("partial")
    // No onFinish callback, so finish must time out without waiting 30 seconds.

    let segments = await speech.finish()
    #expect(segments == [SpeechSegment(generation: 5, text: "partial")])
    #expect(log.segments == segments)
    #expect(log.reportedErrors == [.finishTimedOut])
    #expect(session.cancelCount == 1)
}

@Test func sessionErrorCallbackMapsError() async {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        onError: { log.append($0) }
    )

    #expect(isSuccess(await speech.start(generation: 1)))
    let session = recognizer.sessions[0]
    session.emitError(.recognitionFailed("boom"))

    #expect(log.reportedErrors == [.recognitionFailed("boom")])
}

@Test func appendFailureReportsRecognitionFailed() async throws {
    let permissions = FakePermissions()
    let recognizer = FakeRecognizer()
    let log = SegmentLog()
    let speech = makeLocalSpeech(
        permissions: permissions,
        recognizer: recognizer,
        onError: { log.append($0) }
    )
    let buffer = try makeBuffer()

    #expect(isSuccess(await speech.start(generation: 1)))
    let session = recognizer.sessions[0]
    session.appendError = NSError(
        domain: "LocalSpeechTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "append failed"]
    )

    #expect(speech.append(buffer) == false)
    #expect(!log.reportedErrors.isEmpty)
    guard case .recognitionFailed = log.reportedErrors.first else {
        Issue.record("expected recognitionFailed, got \(String(describing: log.reportedErrors))")
        return
    }
}

@Test func cancelDuringPendingMicrophoneRequestInvalidatesStart() async throws {
    let gate = AsyncRequestGate()
    let recognizer = FakeRecognizer()
    let permission = SpeechPermission(
        microphoneStatus: { .notDetermined },
        requestMicrophone: { await gate.request() },
        speechStatus: { .authorized },
        requestSpeech: { .authorized }
    )
    let speech = makeLocalSpeech(permission: permission, recognizer: recognizer)

    let task = Task { await speech.start(generation: 1) }
    await waitUntil { gate.isWaiting }
    speech.cancel()
    gate.resume(.authorized)

    let result = await task.value
    #expect(isFailure(result, .recognitionFailed("cancelled")))
    #expect(recognizer.sessions.isEmpty)
    let buffer = try makeBuffer()
    #expect(speech.append(buffer) == false)
    #expect(await speech.finish().isEmpty)

    #expect(isSuccess(await speech.start(generation: 2)))
    #expect(recognizer.sessions.count == 1)
}

@Test func cancelDuringPendingSpeechRequestInvalidatesStart() async throws {
    let gate = AsyncRequestGate()
    let recognizer = FakeRecognizer()
    let permission = SpeechPermission(
        microphoneStatus: { .authorized },
        requestMicrophone: { .authorized },
        speechStatus: { .notDetermined },
        requestSpeech: { await gate.request() }
    )
    let speech = makeLocalSpeech(permission: permission, recognizer: recognizer)

    let task = Task { await speech.start(generation: 1) }
    await waitUntil { gate.isWaiting }
    speech.cancel()
    gate.resume(.authorized)

    let result = await task.value
    #expect(isFailure(result, .recognitionFailed("cancelled")))
    #expect(recognizer.sessions.isEmpty)
    let buffer = try makeBuffer()
    #expect(speech.append(buffer) == false)
    #expect(await speech.finish().isEmpty)

    #expect(isSuccess(await speech.start(generation: 2)))
    #expect(recognizer.sessions.count == 1)
}

@Test func cancelDuringSessionCreationCancelsCreatedSessionAndLeavesNoneActive() async throws {
    let recognizer = FakeRecognizer()
    let permission = SpeechPermission(
        microphoneStatus: { .authorized },
        requestMicrophone: { .authorized },
        speechStatus: { .authorized },
        requestSpeech: { .authorized }
    )
    let speech = makeLocalSpeech(permission: permission, recognizer: recognizer)
    recognizer.onMakeSession = {
        speech.cancel()
    }

    let result = await speech.start(generation: 1)
    #expect(isFailure(result, .recognitionFailed("cancelled")))
    #expect(recognizer.sessions.count == 1)
    #expect(recognizer.sessions[0].cancelCount == 1)
    let buffer = try makeBuffer()
    #expect(speech.append(buffer) == false)
    #expect(await speech.finish().isEmpty)

    recognizer.onMakeSession = nil
    #expect(isSuccess(await speech.start(generation: 2)))
    #expect(recognizer.sessions.count == 2)
    #expect(recognizer.sessions[1].cancelCount == 0)
}
