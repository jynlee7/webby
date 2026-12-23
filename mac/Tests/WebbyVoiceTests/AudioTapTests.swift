import AVFAudio
import Testing
@testable import WebbyVoice

private func makeBuffer(
    sampleRate: Double = 48_000,
    channels: Int,
    frames: Int
) throws -> AVAudioPCMBuffer {
    let format = try #require(
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )
    )
    let buffer = try #require(
        AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(max(frames, 1))
        )
    )
    buffer.frameLength = AVAudioFrameCount(frames)
    return buffer
}

private func fillFloatChannels(_ buffer: AVAudioPCMBuffer, base: Float = 0) throws {
    let data = try #require(buffer.floatChannelData)
    let channelCount = Int(buffer.format.channelCount)
    let frames = Int(buffer.frameLength)
    for channel in 0..<channelCount {
        for frame in 0..<frames {
            data[channel][frame] = base + Float(channel * 1_000 + frame)
        }
    }
}

@Test func audioTapBlockHasExpectedTypeAndCopiesIntoIngress() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 16, maxChannels: 2)
    )
    let block: AVAudioNodeTapBlock = AudioTap.makeTapBlock(ingress: ingress)
    let buffer = try makeBuffer(sampleRate: 44_100, channels: 2, frames: 3)
    try fillFloatChannels(buffer)

    block(buffer, AVAudioTime(sampleTime: 0, atRate: 44_100))

    #expect(ingress.pendingCount == 1)
    let chunk = try #require(ingress.next())
    #expect(chunk.sampleRate == 44_100)
    #expect(chunk.frames == 3)
    #expect(chunk.channels == [[0, 1, 2], [1_000, 1_001, 1_002]])
}

@Test func audioTapCopyReportsPublishResult() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 4)
    try fillFloatChannels(buffer, base: 5)

    #expect(AudioTap.copy(buffer, into: ingress))
    #expect(!AudioTap.copy(buffer, into: ingress))
    #expect(ingress.failure == .overflow)
    #expect(ingress.next()?.channels == [[5, 6, 7, 8]])
}
