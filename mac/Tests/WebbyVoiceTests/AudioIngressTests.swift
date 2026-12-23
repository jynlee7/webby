import AVFAudio
import Foundation
import Testing
@testable import WebbyVoice

private func makeBuffer(
    sampleRate: Double = 48_000,
    channels: Int,
    frames: Int,
    interleaved: Bool = false,
    commonFormat: AVAudioCommonFormat = .pcmFormatFloat32
) throws -> AVAudioPCMBuffer {
    let format = try #require(
        AVAudioFormat(
            commonFormat: commonFormat,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: interleaved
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

/// Fills channel `c`, frame `f` with `base + c * 1_000 + f`.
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

@Test func ingressDefaultConfigurationIsBounded() {
    #expect(
        AudioIngress.defaultConfiguration
            == AudioIngress.Configuration(slots: 32, maxFrames: 8_192, maxChannels: 2)
    )
}

@Test func ingressPreservesFIFOOrderAcrossBuffers() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 4, maxFrames: 8, maxChannels: 1)
    )

    for base: Float in [1, 100, 200] {
        let buffer = try makeBuffer(channels: 1, frames: 3)
        try fillFloatChannels(buffer, base: base)
        #expect(ingress.publish(buffer))
    }

    #expect(ingress.pendingCount == 3)
    #expect(ingress.next()?.channels == [[1, 2, 3]])
    #expect(ingress.next()?.channels == [[100, 101, 102]])
    #expect(ingress.next()?.channels == [[200, 201, 202]])
    #expect(ingress.next() == nil)
}

@Test func ingressPreservesPerChannelSamplesAndMetadata() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 16, maxChannels: 2)
    )
    let buffer = try makeBuffer(sampleRate: 44_100, channels: 2, frames: 5)
    try fillFloatChannels(buffer, base: 0)

    #expect(ingress.publish(buffer))

    let chunk = try #require(ingress.next())
    #expect(chunk.sampleRate == 44_100)
    #expect(chunk.frames == 5)
    #expect(chunk.channels.count == 2)
    #expect(chunk.channels[0] == [0, 1, 2, 3, 4])
    #expect(chunk.channels[1] == [1_000, 1_001, 1_002, 1_003, 1_004])
}

@Test func ingressRejectsInterleavedFloatFormat() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 2)
    )
    let buffer = try makeBuffer(channels: 2, frames: 4, interleaved: true)

    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .invalidFormat)
    #expect(ingress.pendingCount == 0)
}

@Test func ingressRejectsInt16Format() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 2)
    )
    let buffer = try makeBuffer(channels: 1, frames: 4, commonFormat: .pcmFormatInt16)

    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .invalidFormat)
    #expect(ingress.pendingCount == 0)
}

@Test func ingressRejectsTooManyChannels() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 2, frames: 4)

    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .invalidFormat)
}

@Test func ingressRejectsFramesOverCapacity() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 4, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 5)

    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .invalidFormat)
    #expect(ingress.pendingCount == 0)
}

@Test func ingressOverflowLatchesAndDropsNewest() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
    )
    let first = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(first, base: 10)
    let second = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(second, base: 20)
    let third = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(third, base: 30)

    #expect(ingress.publish(first))
    #expect(ingress.publish(second))
    #expect(!ingress.publish(third))
    #expect(ingress.failure == .overflow)
    #expect(ingress.pendingCount == 2)

    let fourth = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(fourth, base: 40)
    #expect(!ingress.publish(fourth))
    #expect(ingress.pendingCount == 2)

    #expect(ingress.next()?.channels == [[10, 11]])
    #expect(ingress.next()?.channels == [[20, 21]])
    #expect(ingress.next() == nil)
}

@Test func ingressNextReturnsNilWhenEmpty() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 4, maxChannels: 1)
    )

    #expect(ingress.pendingCount == 0)
    #expect(ingress.next() == nil)
}

@Test func ingressCloseRejectsPublishesAndClearsPending() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(buffer)
    #expect(ingress.publish(buffer))
    #expect(ingress.pendingCount == 1)

    ingress.close()

    #expect(ingress.isClosed)
    #expect(ingress.pendingCount == 0)
    #expect(ingress.next() == nil)
    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .closed)
    #expect(ingress.pendingCount == 0)
}

@Test func ingressRemoveAllClearsPendingWithoutClosing() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(buffer)
    #expect(ingress.publish(buffer))

    ingress.removeAll()

    #expect(!ingress.isClosed)
    #expect(ingress.failure == nil)
    #expect(ingress.pendingCount == 0)
    #expect(ingress.next() == nil)

    #expect(ingress.publish(buffer))
    #expect(ingress.pendingCount == 1)
    #expect(ingress.next()?.channels == [[0, 1]])
}

@Test func ingressRemoveAllKeepsLatchedFailure() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(buffer)
    #expect(ingress.publish(buffer))
    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .overflow)

    ingress.removeAll()

    #expect(ingress.failure == .overflow)
    #expect(!ingress.isClosed)
    #expect(ingress.pendingCount == 0)
    #expect(!ingress.publish(buffer))
}

@Test func ingressResetClearsPendingFailureAndReusesStorage() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 8, maxChannels: 1)
    )
    let first = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(first, base: 10)
    #expect(ingress.publish(first))
    #expect(!ingress.publish(first))
    #expect(ingress.failure == .overflow)
    #expect(ingress.pendingCount == 1)

    ingress.reset()

    #expect(!ingress.isClosed)
    #expect(ingress.failure == nil)
    #expect(ingress.pendingCount == 0)
    #expect(ingress.next() == nil)

    let second = try makeBuffer(channels: 1, frames: 3)
    try fillFloatChannels(second, base: 50)
    #expect(ingress.publish(second))
    #expect(ingress.pendingCount == 1)
    #expect(ingress.next()?.channels == [[50, 51, 52]])
    #expect(ingress.failure == nil)
}

@Test func ingressResetClearsInvalidFormatFailure() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 2, maxFrames: 8, maxChannels: 1)
    )
    let interleaved = try makeBuffer(channels: 2, frames: 4, interleaved: true)
    #expect(!ingress.publish(interleaved))
    #expect(ingress.failure == .invalidFormat)

    ingress.reset()

    #expect(ingress.failure == nil)
    let valid = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(valid, base: 0)
    #expect(ingress.publish(valid))
    #expect(ingress.next()?.channels == [[0, 1]])
}

@Test func ingressResetPreservesClosed() throws {
    let ingress = try AudioIngress(
        configuration: .init(slots: 1, maxFrames: 8, maxChannels: 1)
    )
    let buffer = try makeBuffer(channels: 1, frames: 2)
    try fillFloatChannels(buffer)
    #expect(ingress.publish(buffer))
    ingress.close()

    ingress.reset()

    #expect(ingress.isClosed)
    #expect(ingress.failure == .closed)
    #expect(ingress.pendingCount == 0)
    #expect(ingress.next() == nil)
    #expect(!ingress.publish(buffer))
    #expect(ingress.failure == .closed)
}

@Test func ingressInvalidConfigurationThrows() {
    let invalid = [
        AudioIngress.Configuration(slots: 0, maxFrames: 8, maxChannels: 1),
        AudioIngress.Configuration(slots: -1, maxFrames: 8, maxChannels: 1),
        AudioIngress.Configuration(slots: 1, maxFrames: 0, maxChannels: 1),
        AudioIngress.Configuration(slots: 1, maxFrames: -1, maxChannels: 1),
        AudioIngress.Configuration(slots: 1, maxFrames: 8, maxChannels: 0),
        AudioIngress.Configuration(slots: 1, maxFrames: 8, maxChannels: -1),
    ]

    for configuration in invalid {
        #expect(throws: AudioIngressError.invalidConfiguration) {
            _ = try AudioIngress(configuration: configuration)
        }
    }
}
