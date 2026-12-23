import AVFAudio
import Foundation
import Testing
@testable import WebbyVoice

private let testSession = UUID(uuidString: "00000000-0000-0000-0000-0000000000D3")!

private func makeMonoChunk(
    sampleRate: Double,
    samples: [Float]
) -> AudioIngress.Chunk {
    AudioIngress.Chunk(
        sampleRate: sampleRate,
        frames: samples.count,
        channels: [samples]
    )
}

private func makeChunk(
    sampleRate: Double,
    channels: [[Float]]
) -> AudioIngress.Chunk {
    AudioIngress.Chunk(
        sampleRate: sampleRate,
        frames: channels.first?.count ?? 0,
        channels: channels
    )
}

private func decodeLittleEndian(_ data: Data) -> [Int16] {
    let bytes = [UInt8](data)
    var samples: [Int16] = []
    samples.reserveCapacity(bytes.count / 2)
    for index in stride(from: 0, to: bytes.count - 1, by: 2) {
        let raw = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
        samples.append(Int16(bitPattern: raw))
    }
    return samples
}

private func rms(_ samples: [Int16]) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return sqrt(sum / Double(samples.count))
}

private func zeroCrossings(_ samples: [Int16]) -> Int {
    guard let first = samples.first else { return 0 }
    var count = 0
    var previousPositive = first >= 0
    for sample in samples.dropFirst() {
        let positive = sample >= 0
        if positive != previousPositive {
            count += 1
        }
        previousPositive = positive
    }
    return count
}

private func sine(
    sampleRate: Double,
    frequency: Double,
    amplitude: Float,
    duration: Double
) -> [Float] {
    let count = Int(sampleRate * duration)
    return (0..<count).map { index in
        let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
        return Float(sin(phase)) * amplitude
    }
}

@Test func sine48kTo16kYieldsCompleteFramesAndSaneSignal() throws {
    let sampleRate = 48_000.0
    let samples = sine(
        sampleRate: sampleRate,
        frequency: 440,
        amplitude: 0.5,
        duration: 0.55
    )

    for chunkSize in [256, 1_000, 4_096] {
        let converter = try PCMConverter(inputSampleRate: sampleRate)
        var appendFrames: [PCMFrame] = []
        var start = 0
        while start < samples.count {
            let end = min(start + chunkSize, samples.count)
            let chunk = makeMonoChunk(
                sampleRate: sampleRate,
                samples: Array(samples[start..<end])
            )
            appendFrames.append(contentsOf: try converter.append(chunk, session: testSession))
            start = end
        }

        #expect(!appendFrames.isEmpty)
        #expect(appendFrames.allSatisfy { !$0.isPadded })
        #expect(appendFrames.allSatisfy { $0.validSampleCount == PCMFrame.samplesPerFrame })

        let finishFrames = try converter.finish(session: testSession) ?? []
        let frames = appendFrames + finishFrames
        for (index, frame) in frames.enumerated() {
            #expect(frame.bytes.count == PCMFrame.byteCount)
            #expect(frame.session == testSession)
            #expect(frame.sequence == UInt64(index))
        }
        if let last = frames.last, frames.contains(where: { $0.isPadded }) {
            #expect(last.isPadded)
            #expect(frames.dropLast().allSatisfy { !$0.isPadded })
        }

        let fullFrames = frames.filter { !$0.isPadded }
        #expect(fullFrames.count == 5)
        let decoded = fullFrames.flatMap { decodeLittleEndian($0.bytes) }
        #expect(decoded.count == 8_000)

        let level = rms(decoded)
        #expect(level > 9_000 && level < 14_000)
        let crossings = zeroCrossings(decoded)
        #expect(crossings > 400 && crossings < 480)
    }
}

@Test func stereoChunksAreAveragedToMono() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    let left = [Float](repeating: 0.5, count: 1_600)
    let right = [Float](repeating: -0.25, count: 1_600)
    let chunk = makeChunk(sampleRate: 16_000, channels: [left, right])

    let frames = try converter.append(chunk, session: testSession)
    #expect(frames.count == 1)
    let decoded = decodeLittleEndian(frames[0].bytes)
    let expected = 0.125 * 32_767.0
    #expect(decoded.count == PCMFrame.samplesPerFrame)
    #expect(decoded.allSatisfy { abs(Double($0) - expected) < 3 })
    #expect(try converter.finish(session: testSession) == nil)
}

@Test func clippingClampsToUnitRange() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    var samples = [Float](repeating: 2.0, count: 800)
    samples.append(contentsOf: [Float](repeating: -2.0, count: 800))

    let frames = try converter.append(
        makeMonoChunk(sampleRate: 16_000, samples: samples),
        session: testSession
    )
    #expect(frames.count == 1)
    let decoded = decodeLittleEndian(frames[0].bytes)
    #expect(decoded[0] >= 32_766)
    #expect(decoded[800] <= -32_766)
    #expect(decoded.allSatisfy { $0 >= 32_700 || $0 <= -32_700 })
}

@Test func arbitraryChunkSplitsMatchSingleChunk() throws {
    let sampleRate = 48_000.0
    let samples = sine(
        sampleRate: sampleRate,
        frequency: 330,
        amplitude: 0.4,
        duration: 0.35
    )

    func convert(withChunkSizes chunkSizes: [Int]) throws -> [PCMFrame] {
        let converter = try PCMConverter(inputSampleRate: sampleRate)
        var frames: [PCMFrame] = []
        var index = 0
        var chunkIndex = 0
        while index < samples.count {
            let size = chunkSizes[chunkIndex % chunkSizes.count]
            let end = min(index + size, samples.count)
            let chunk = makeMonoChunk(
                sampleRate: sampleRate,
                samples: Array(samples[index..<end])
            )
            frames.append(contentsOf: try converter.append(chunk, session: testSession))
            index = end
            chunkIndex += 1
        }
        if let tail = try converter.finish(session: testSession) {
            frames.append(contentsOf: tail)
        }
        return frames
    }

    let single = try convert(withChunkSizes: [samples.count])
    let split = try convert(withChunkSizes: [1, 7, 100, 333, 2_000])
    #expect(single == split)
    #expect(single.count >= 3)
}

@Test func finishPadsOnlyTerminalFrameWithResidualCount() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    let samples = [Float](repeating: 0.25, count: 1_700)

    let frames = try converter.append(
        makeMonoChunk(sampleRate: 16_000, samples: samples),
        session: testSession
    )
    #expect(frames.count == 1)
    #expect(!frames[0].isPadded)
    #expect(frames[0].validSampleCount == PCMFrame.samplesPerFrame)

    let terminal = try #require(try converter.finish(session: testSession))
    #expect(terminal.count == 1)
    #expect(terminal[0].sequence == 1)
    #expect(terminal[0].isPadded)
    #expect(terminal[0].validSampleCount == 100)
    #expect(terminal[0].bytes.count == PCMFrame.byteCount)

    let decoded = decodeLittleEndian(terminal[0].bytes)
    let expected = 0.25 * 32_767.0
    #expect(decoded.prefix(100).allSatisfy { abs(Double($0) - expected) < 3 })
    #expect(decoded.dropFirst(100).allSatisfy { $0 == 0 })
    #expect(try converter.finish(session: testSession) == nil)
}

@Test func finishReturnsNilWhenInputIsExact() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    let frames = try converter.append(
        makeMonoChunk(
            sampleRate: 16_000,
            samples: [Float](repeating: 0.5, count: 1_600)
        ),
        session: testSession
    )
    #expect(frames.count == 1)
    #expect(try converter.finish(session: testSession) == nil)

    let empty = try PCMConverter(inputSampleRate: 48_000)
    #expect(try empty.finish(session: testSession) == nil)
}

@Test func resetClearsSequenceAndPendingSamples() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    let first = try converter.append(
        makeMonoChunk(
            sampleRate: 16_000,
            samples: [Float](repeating: 0.5, count: 1_700)
        ),
        session: testSession
    )
    #expect(first.count == 1)
    #expect(first[0].sequence == 0)

    converter.reset()

    let second = try converter.append(
        makeMonoChunk(
            sampleRate: 16_000,
            samples: [Float](repeating: 0.5, count: 1_600)
        ),
        session: testSession
    )
    #expect(second.count == 1)
    #expect(second[0].sequence == 0)
    #expect(try converter.finish(session: testSession) == nil)
}

@Test func mismatchedSampleRateThrowsUnsupportedFormat() throws {
    let converter = try PCMConverter(inputSampleRate: 48_000)
    let chunk = makeMonoChunk(
        sampleRate: 44_100,
        samples: [Float](repeating: 0, count: 10)
    )
    #expect(throws: ConversionError.unsupportedFormat) {
        _ = try converter.append(chunk, session: testSession)
    }
}

@Test func invalidInitializationThrowsUnsupportedFormat() {
    #expect(throws: ConversionError.unsupportedFormat) {
        _ = try PCMConverter(inputSampleRate: 0)
    }
    #expect(throws: ConversionError.unsupportedFormat) {
        _ = try PCMConverter(inputSampleRate: -48_000)
    }
    #expect(throws: ConversionError.unsupportedFormat) {
        _ = try PCMConverter(inputSampleRate: .infinity)
    }
    #expect(throws: ConversionError.unsupportedFormat) {
        _ = try PCMConverter(inputSampleRate: 48_000, inputChannels: 0)
    }
}

@Test func emptyChunkReturnsNoFrames() throws {
    let converter = try PCMConverter(inputSampleRate: 48_000)
    let withEmptyChannels = AudioIngress.Chunk(
        sampleRate: 48_000,
        frames: 0,
        channels: [[], []]
    )
    let withoutChannels = AudioIngress.Chunk(
        sampleRate: 48_000,
        frames: 0,
        channels: []
    )
    let withEmpty = try converter.append(withEmptyChannels, session: testSession)
    let without = try converter.append(withoutChannels, session: testSession)
    #expect(withEmpty.isEmpty)
    #expect(without.isEmpty)
}

@Test func framesPackInt16LittleEndian() throws {
    let converter = try PCMConverter(inputSampleRate: 16_000)
    let frames = try converter.append(
        makeMonoChunk(
            sampleRate: 16_000,
            samples: [Float](repeating: 0.5, count: 1_600)
        ),
        session: testSession
    )
    let frame = try #require(frames.first)
    let sample = try #require(decodeLittleEndian(frame.bytes).first)
    let raw = UInt16(bitPattern: sample)

    #expect(frame.bytes[0] == UInt8(truncatingIfNeeded: raw & 0xff))
    #expect(frame.bytes[1] == UInt8(truncatingIfNeeded: raw >> 8))
    #expect(sample > 16_000 && sample < 16_800)
    #expect(frame.bytes[1] == 0x3F || frame.bytes[1] == 0x40)
}
