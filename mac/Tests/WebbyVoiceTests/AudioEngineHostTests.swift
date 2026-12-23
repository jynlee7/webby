import AVFAudio
import Foundation
import Testing
@testable import WebbyVoice

private final class FakeCaptureEngine: AudioCaptureEngine {
    var formatResult: Result<AVAudioFormat, Error>
    var startError: Error?

    private(set) var installTapCount = 0
    private(set) var removeTapCount = 0
    private(set) var prepareCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastBufferSize: AVAudioFrameCount?
    private(set) var lastFormat: AVAudioFormat?
    private(set) var lastBlock: AVAudioNodeTapBlock?

    init(formatResult: Result<AVAudioFormat, Error>) {
        self.formatResult = formatResult
    }

    func inputFormat() throws -> AVAudioFormat {
        try formatResult.get()
    }

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping AVAudioNodeTapBlock
    ) {
        installTapCount += 1
        lastBufferSize = bufferSize
        lastFormat = format
        lastBlock = block
    }

    func removeTap() {
        removeTapCount += 1
    }

    func prepare() {
        prepareCount += 1
    }

    func start() throws {
        startCount += 1
        if let startError {
            throw startError
        }
    }

    func stop() {
        stopCount += 1
    }
}

private func makeIngress() throws -> AudioIngress {
    try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 8, maxChannels: 2)
    )
}

private func makeFormat(
    sampleRate: Double = 48_000,
    channels: AVAudioChannelCount = 1
) throws -> AVAudioFormat {
    try #require(
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        )
    )
}

@Test func stopBeforeStartIsNoOp() throws {
    let ingress = try makeIngress()
    let format = try makeFormat()
    let fake = FakeCaptureEngine(formatResult: .success(format))
    var factoryCalls = 0
    let host = AudioEngineHost(ingress: ingress, captureEngineFactory: {
        factoryCalls += 1
        return fake
    })

    #expect(!host.isRunning)
    host.stopCapture()
    #expect(!host.isRunning)
    #expect(factoryCalls == 0)
    #expect(fake.removeTapCount == 0)
    #expect(fake.stopCount == 0)

    host.stopCapture()
    #expect(factoryCalls == 0)
    #expect(fake.removeTapCount == 0)
    #expect(fake.stopCount == 0)
}

@Test func startIsIdempotentAndStopRemovesTapOnce() throws {
    let ingress = try makeIngress()
    let format = try makeFormat(sampleRate: 48_000, channels: 2)
    let fake = FakeCaptureEngine(formatResult: .success(format))
    let host = AudioEngineHost(ingress: ingress, captureEngineFactory: { fake })

    try host.startCapture()
    #expect(host.isRunning)
    #expect(fake.installTapCount == 1)
    #expect(fake.prepareCount == 1)
    #expect(fake.startCount == 1)
    #expect(fake.lastBufferSize == 4_096)
    #expect(fake.lastFormat?.commonFormat == .pcmFormatFloat32)
    #expect(fake.lastFormat?.isInterleaved == false)
    #expect(fake.lastFormat?.sampleRate == 48_000)
    #expect(fake.lastFormat?.channelCount == 2)
    #expect(fake.lastBlock != nil)

    try host.startCapture()
    #expect(host.isRunning)
    #expect(fake.installTapCount == 1)
    #expect(fake.prepareCount == 1)
    #expect(fake.startCount == 1)

    host.stopCapture()
    #expect(!host.isRunning)
    #expect(fake.removeTapCount == 1)
    #expect(fake.stopCount == 1)

    host.stopCapture()
    #expect(!host.isRunning)
    #expect(fake.removeTapCount == 1)
    #expect(fake.stopCount == 1)
}

@Test func failedStartLeavesHostNotRunning() throws {
    let ingress = try makeIngress()
    let format = try makeFormat()
    let fake = FakeCaptureEngine(formatResult: .success(format))
    fake.startError = NSError(
        domain: "AudioEngineHostTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "boom"]
    )
    let host = AudioEngineHost(ingress: ingress, captureEngineFactory: { fake })

    do {
        try host.startCapture()
        Issue.record("expected startCapture to throw")
    } catch let error as CaptureError {
        guard case .startFailed = error else {
            Issue.record("unexpected capture error: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error: \(error)")
    }

    #expect(!host.isRunning)
    #expect(fake.installTapCount == 1)
    #expect(fake.removeTapCount == 1)
    #expect(fake.stopCount == 1)

    host.stopCapture()
    #expect(!host.isRunning)
    #expect(fake.removeTapCount == 1)
    #expect(fake.stopCount == 1)
}

@Test func unavailableInputFormatLeavesHostNotRunning() throws {
    let ingress = try makeIngress()
    let fake = FakeCaptureEngine(formatResult: .failure(CaptureError.unavailable))
    let host = AudioEngineHost(ingress: ingress, captureEngineFactory: { fake })

    do {
        try host.startCapture()
        Issue.record("expected startCapture to throw")
    } catch let error as CaptureError {
        #expect(error == .unavailable)
    } catch {
        Issue.record("unexpected error: \(error)")
    }

    #expect(!host.isRunning)
    #expect(fake.installTapCount == 0)
    #expect(fake.removeTapCount == 0)
}

@Test func publicEngineFactoryIsNotInvokedBeforeStart() throws {
    let ingress = try makeIngress()
    var factoryCalls = 0
    let host = AudioEngineHost(ingress: ingress, engineFactory: {
        factoryCalls += 1
        return AVAudioEngine()
    })

    host.stopCapture()
    #expect(!host.isRunning)
    #expect(factoryCalls == 0)
}
