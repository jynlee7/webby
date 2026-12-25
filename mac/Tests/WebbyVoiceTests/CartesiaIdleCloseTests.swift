import Foundation
import Testing
@testable import WebbyVoice

private final class RecordingSleeper: @unchecked Sendable {
    struct Request: Sendable {
        let id: Int
        let duration: Duration
    }

    private let lock = NSLock()
    private var nextID = 0
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private var ready: [Request] = []
    private var waiters: [CheckedContinuation<Request, Never>] = []

    func sleep(_ duration: Duration) async {
        let id = lock.withLock { () -> Int in
            let id = nextID
            nextID += 1
            return id
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            continuations[id] = continuation
            let request = Request(id: id, duration: duration)
            if waiters.isEmpty {
                ready.append(request)
                lock.unlock()
            } else {
                let waiter = waiters.removeFirst()
                lock.unlock()
                waiter.resume(returning: request)
            }
        }
    }

    func nextRequest() async -> Request {
        let immediate: Request? = lock.withLock {
            ready.isEmpty ? nil : ready.removeFirst()
        }
        if let immediate {
            return immediate
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Request, Never>) in
            lock.lock()
            if ready.isEmpty {
                waiters.append(continuation)
                lock.unlock()
            } else {
                let request = ready.removeFirst()
                lock.unlock()
                continuation.resume(returning: request)
            }
        }
    }

    func fire(_ id: Int) {
        let continuation = lock.withLock { continuations.removeValue(forKey: id) }
        continuation?.resume()
    }
}

private final class CallbackSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var count: Int {
        lock.withLock { calls }
    }

    func record() {
        let continuations: [CheckedContinuation<Void, Never>] = lock.withLock {
            calls += 1
            var ready: [CheckedContinuation<Void, Never>] = []
            waiters.removeAll { waiter in
                if waiter.target <= calls {
                    ready.append(waiter.continuation)
                    return true
                }
                return false
            }
            return ready
        }
        for continuation in continuations {
            continuation.resume()
        }
    }

    func waitForCalls(atLeast target: Int) async {
        let already: Bool = lock.withLock { calls >= target }
        if already {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if calls >= target {
                    return true
                }
                waiters.append((target, continuation))
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }
}

private final class IdleTransport: WebSocketTransport, @unchecked Sendable {
    func connect(url: URL, headers: [String: String]) async throws {}
    func send(_ text: String) async throws {}
    func send(_ data: Data) async throws {}
    func receive() async throws -> STTFrame? { nil }
    func close() async {}
}

private func yieldSeveral() async {
    for _ in 0..<100 {
        await Task.yield()
    }
}

@Test func idleWindowsHaveExpectedDurations() {
    #expect(STTIdleWindow.firstListen.duration == .seconds(20))
    #expect(STTIdleWindow.followUp.duration == .seconds(8))
}

@Test func armingFirstListenRequestsTwentySeconds() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    #expect(!controller.isArmed)
    #expect(controller.armedDuration == nil)

    controller.arm(.firstListen)
    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(20))

    let request = await sleeper.nextRequest()
    #expect(request.duration == .seconds(20))
    #expect(spy.count == 0)

    controller.disarm()
    sleeper.fire(request.id)
    await yieldSeveral()
    #expect(spy.count == 0)
}

@Test func armingFollowUpRequestsEightSeconds() async {
    let sleeper = RecordingSleeper()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: {}
    )

    controller.arm(.followUp)
    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(8))
    let request = await sleeper.nextRequest()
    #expect(request.duration == .seconds(8))
    controller.disarm()
    sleeper.fire(request.id)
    await yieldSeveral()
}

@Test func firingTheCurrentSleeperCallsTimeoutOnceAndDisarms() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.arm(.firstListen)
    let request = await sleeper.nextRequest()
    sleeper.fire(request.id)
    await spy.waitForCalls(atLeast: 1)

    #expect(spy.count == 1)
    #expect(!controller.isArmed)
    #expect(controller.armedDuration == nil)
    await yieldSeveral()
    #expect(spy.count == 1)
}

@Test func turnStartDisarmsAndStaleSleeperNeverFires() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.arm(.firstListen)
    let request = await sleeper.nextRequest()
    controller.handle(.turnStart)

    #expect(!controller.isArmed)
    #expect(controller.armedDuration == nil)
    sleeper.fire(request.id)
    await yieldSeveral()
    #expect(spy.count == 0)
}

@Test func otherEventsLeaveTheTimerArmed() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.arm(.firstListen)
    let request = await sleeper.nextRequest()

    let events: [STTEvent] = [
        .connected,
        .transcript(text: "hi", isFinal: false),
        .turnUpdate(transcript: "hi"),
        .turnEagerEnd,
        .turnEnd(transcript: "hi"),
        .flushDone,
        .done,
        .unknown("extra"),
        .error("problem"),
    ]
    for event in events {
        controller.handle(event)
        #expect(controller.isArmed)
        #expect(controller.armedDuration == .seconds(20))
    }

    sleeper.fire(request.id)
    await spy.waitForCalls(atLeast: 1)
    #expect(spy.count == 1)
    #expect(!controller.isArmed)
}

@Test func armingTwiceReplacesThePreviousTimer() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.arm(.firstListen)
    let first = await sleeper.nextRequest()
    controller.arm(.followUp)
    let second = await sleeper.nextRequest()

    #expect(first.id != second.id)
    #expect(first.duration == .seconds(20))
    #expect(second.duration == .seconds(8))
    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(8))

    sleeper.fire(first.id)
    await yieldSeveral()
    #expect(spy.count == 0)
    #expect(controller.isArmed)

    sleeper.fire(second.id)
    await spy.waitForCalls(atLeast: 1)
    #expect(spy.count == 1)
    #expect(!controller.isArmed)
}

@Test func disarmThenRearmRejectsTheOldSleeper() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.arm(.firstListen)
    let old = await sleeper.nextRequest()
    controller.disarm()
    controller.arm(.followUp)
    let current = await sleeper.nextRequest()

    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(8))

    sleeper.fire(old.id)
    await yieldSeveral()
    #expect(spy.count == 0)
    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(8))

    sleeper.fire(current.id)
    await spy.waitForCalls(atLeast: 1)
    #expect(spy.count == 1)
    #expect(!controller.isArmed)
}

@Test func disarmIsIdempotentBeforeAndAfterArming() async {
    let sleeper = RecordingSleeper()
    let spy = CallbackSpy()
    let controller = CartesiaIdleCloseController(
        sleep: { await sleeper.sleep($0) },
        onTimeout: { spy.record() }
    )

    controller.disarm()
    controller.disarm()
    #expect(!controller.isArmed)
    #expect(controller.armedDuration == nil)

    controller.arm(.firstListen)
    let request = await sleeper.nextRequest()
    controller.disarm()
    controller.disarm()
    #expect(!controller.isArmed)
    #expect(controller.armedDuration == nil)

    sleeper.fire(request.id)
    await yieldSeveral()
    #expect(spy.count == 0)
}

@Test func clientConvenienceControllerArmsRequestedWindow() async {
    let sleeper = RecordingSleeper()
    let client = CartesiaSTTClient(
        mode: .turns,
        apiKey: "test-key",
        transport: IdleTransport()
    )
    let controller = client.makeIdleCloseController(
        window: .firstListen,
        sleep: { await sleeper.sleep($0) }
    )

    #expect(controller.isArmed)
    #expect(controller.armedDuration == .seconds(20))
    let request = await sleeper.nextRequest()
    #expect(request.duration == .seconds(20))

    controller.disarm()
    sleeper.fire(request.id)
    await yieldSeveral()
    withExtendedLifetime(client) {}
}
