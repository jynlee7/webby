import AVFAudio
import Foundation

/// Errors thrown by `PCMConverter`.
public enum ConversionError: Error, Equatable, Sendable {
    /// The input sample rate, channel count, or chunk format is not supported.
    case unsupportedFormat
    /// The audio converter could not be created.
    case converterUnavailable
    /// The audio converter failed while converting a chunk.
    case conversionFailed
}

/// Converts consumer-side float PCM chunks into 16 kHz mono signed 16-bit
/// little-endian 100 ms frames.
///
/// The converter is stateful and must only be used from one consumer at a
/// time; it is never touched on the audio thread. Input channels are averaged
/// to mono and clamped to `[-1, 1]` before conversion. The output format is
/// non-interleaved with one channel, so its samples are contiguous; frames are
/// packed explicitly as little-endian `Int16` bytes.
public final class PCMConverter {
    private static let outputCapacityMargin = 1_024
    private static let maximumOutputFrames = 1_000_000

    private let inputSampleRate: Double
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var pendingSamples: [Int16] = []
    private var nextSequence: UInt64 = 0

    /// Creates a converter from mono Float32 at `inputSampleRate` to mono
    /// signed 16-bit little-endian at 16 kHz.
    ///
    /// - Parameters:
    ///   - inputSampleRate: The sample rate of incoming chunks. Must be finite
    ///     and greater than zero.
    ///   - inputChannels: The declared input channel count. Must be greater
    ///     than zero. Chunks with any positive channel count are mixed to mono.
    /// - Throws: `ConversionError.unsupportedFormat` for invalid parameters, or
    ///   `ConversionError.converterUnavailable` if the converter cannot be
    ///   created.
    public init(inputSampleRate: Double, inputChannels: Int = 1) throws {
        guard inputSampleRate.isFinite,
              inputSampleRate > 0,
              inputChannels > 0,
              inputChannels <= Int(UInt32.max)
        else {
            throw ConversionError.unsupportedFormat
        }

        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputSampleRate,
            channels: 1,
            interleaved: false
        ),
        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(PCMFrame.sampleRate),
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else {
            throw ConversionError.converterUnavailable
        }

        self.inputSampleRate = inputSampleRate
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
    }

    /// Appends one chunk and returns any complete 100 ms frames it produced.
    ///
    /// Channels are averaged to mono and clamped to `[-1, 1]`. Converter state
    /// is carried across calls; only complete 1,600-sample frames are emitted.
    /// A padded terminal frame is never emitted here; use `finish(session:)`.
    ///
    /// - Throws: `ConversionError.unsupportedFormat` if the chunk's sample rate
    ///   does not match the converter or its shape is invalid, or
    ///   `ConversionError.conversionFailed` if conversion fails.
    public func append(_ chunk: AudioIngress.Chunk, session: UUID) throws -> [PCMFrame] {
        guard chunk.sampleRate == inputSampleRate else {
            throw ConversionError.unsupportedFormat
        }
        guard chunk.frames > 0 else {
            return []
        }
        guard chunk.frames <= Int(UInt32.max),
              !chunk.channels.isEmpty,
              chunk.channels.allSatisfy({ $0.count >= chunk.frames })
        else {
            throw ConversionError.unsupportedFormat
        }

        let frames = chunk.frames
        let channelCount = chunk.channels.count
        let scale = 1.0 / Float(channelCount)
        var mono = [Float](repeating: 0, count: frames)
        for channel in chunk.channels {
            for index in 0..<frames {
                mono[index] += channel[index]
            }
        }
        for index in 0..<frames {
            let mixed = mono[index] * scale
            mono[index] = min(max(mixed, -1), 1)
        }

        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(frames)
        ) else {
            throw ConversionError.conversionFailed
        }
        inputBuffer.frameLength = AVAudioFrameCount(frames)
        guard let destination = inputBuffer.floatChannelData?[0] else {
            throw ConversionError.conversionFailed
        }
        mono.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                destination.update(from: base, count: frames)
            }
        }

        let estimatedOutput = Double(frames) * Double(PCMFrame.sampleRate) / inputSampleRate
        guard estimatedOutput.isFinite,
              estimatedOutput <= Double(Self.maximumOutputFrames)
        else {
            throw ConversionError.conversionFailed
        }
        let outputCapacity = max(1, Int(estimatedOutput.rounded(.up))) + Self.outputCapacityMargin

        let feed = InputFeed(buffer: inputBuffer)
        let samples = try convert(
            feed: feed,
            endOfStream: false,
            outputCapacity: outputCapacity
        )
        pendingSamples.append(contentsOf: samples)

        return try emitCompleteFrames(session: session)
    }

    /// Signals end of stream, drains the converter, and returns any complete
    /// frames plus at most one zero-padded terminal frame.
    ///
    /// The terminal frame's `validSampleCount` is the real residual sample
    /// count in `1...1,599`. Returns `nil` when no samples remain. Resets the
    /// converter, pending samples, and sequence number before returning.
    public func finish(session: UUID) throws -> [PCMFrame]? {
        let feed = InputFeed(buffer: nil)
        let drained = try convert(
            feed: feed,
            endOfStream: true,
            outputCapacity: Self.outputCapacityMargin
        )
        pendingSamples.append(contentsOf: drained)

        var frames: [PCMFrame] = []
        while pendingSamples.count >= PCMFrame.samplesPerFrame {
            let samples = Array(pendingSamples.prefix(PCMFrame.samplesPerFrame))
            pendingSamples.removeFirst(PCMFrame.samplesPerFrame)
            if let frame = makeFrame(
                session: session,
                samples: samples,
                validSampleCount: PCMFrame.samplesPerFrame
            ) {
                frames.append(frame)
                nextSequence += 1
            }
        }

        if !pendingSamples.isEmpty {
            let validCount = pendingSamples.count
            let samples = pendingSamples
            if let frame = makeFrame(
                session: session,
                samples: samples,
                validSampleCount: validCount
            ) {
                frames.append(frame)
                nextSequence += 1
            }
        }

        reset()
        return frames.isEmpty ? nil : frames
    }

    /// Clears the converter, pending samples, and sequence number.
    public func reset() {
        converter.reset()
        pendingSamples.removeAll(keepingCapacity: true)
        nextSequence = 0
    }

    private func emitCompleteFrames(session: UUID) throws -> [PCMFrame] {
        var frames: [PCMFrame] = []
        while pendingSamples.count >= PCMFrame.samplesPerFrame {
            let samples = Array(pendingSamples.prefix(PCMFrame.samplesPerFrame))
            pendingSamples.removeFirst(PCMFrame.samplesPerFrame)
            guard let frame = makeFrame(
                session: session,
                samples: samples,
                validSampleCount: PCMFrame.samplesPerFrame
            ) else {
                throw ConversionError.conversionFailed
            }
            frames.append(frame)
            nextSequence += 1
        }
        return frames
    }

    private func makeFrame(
        session: UUID,
        samples: [Int16],
        validSampleCount: Int
    ) -> PCMFrame? {
        var data = Data(capacity: PCMFrame.byteCount)
        for index in 0..<PCMFrame.samplesPerFrame {
            let sample: Int16 = index < validSampleCount ? samples[index] : 0
            let value = UInt16(bitPattern: sample).littleEndian
            withUnsafeBytes(of: value) { bytes in
                data.append(contentsOf: bytes)
            }
        }
        return PCMFrame(
            session: session,
            sequence: nextSequence,
            bytes: data,
            validSampleCount: validSampleCount
        )
    }

    private func convert(
        feed: InputFeed,
        endOfStream: Bool,
        outputCapacity: Int
    ) throws -> [Int16] {
        var samples: [Int16] = []
        let maxIterations = 512
        var iterations = 0

        while true {
            iterations += 1
            guard iterations <= maxIterations else {
                throw ConversionError.conversionFailed
            }
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: AVAudioFrameCount(outputCapacity)
            ) else {
                throw ConversionError.conversionFailed
            }

            var error: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &error
            ) { _, status in
                if let next = feed.take() {
                    status.pointee = .haveData
                    return next
                }
                status.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            guard status != .error, error == nil else {
                throw ConversionError.conversionFailed
            }

            let produced = Int(outputBuffer.frameLength)
            if produced > 0 {
                guard let channel = outputBuffer.int16ChannelData?[0] else {
                    throw ConversionError.conversionFailed
                }
                samples.append(
                    contentsOf: UnsafeBufferPointer(start: channel, count: produced)
                )
            }
            if status != .haveData || produced < outputCapacity {
                break
            }
        }

        return samples
    }
}

private final class InputFeed: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer?) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        let next = buffer
        buffer = nil
        return next
    }
}
