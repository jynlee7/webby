import AVFAudio
import Foundation
import os

/// Errors thrown when creating an `AudioIngress`.
public enum AudioIngressError: Error, Equatable, Sendable {
    /// A configuration field was not positive or its storage size overflowed.
    case invalidConfiguration
}

/// A preallocated, bounded handoff from the audio thread to a consumer.
///
/// `publish` is the audio-thread path: it performs no heap allocation, no
/// logging, no actor calls, and no blocking. All sample storage is allocated
/// during `init`. The consumer pops chunks in FIFO order with `next`.
public final class AudioIngress: @unchecked Sendable {
    /// Limits and storage shape for an ingress.
    public struct Configuration: Equatable, Sendable {
        public let slots: Int
        public let maxFrames: Int
        public let maxChannels: Int

        public init(slots: Int, maxFrames: Int, maxChannels: Int) {
            self.slots = slots
            self.maxFrames = maxFrames
            self.maxChannels = maxChannels
        }
    }

    public static let defaultConfiguration = Configuration(
        slots: 32,
        maxFrames: 8_192,
        maxChannels: 2
    )

    /// A terminal failure latched by the ingress.
    public enum Failure: Equatable, Sendable {
        case overflow
        case contention
        case invalidFormat
        case closed
    }

    /// A copied block of float PCM owned by the consumer.
    public struct Chunk: Equatable, Sendable {
        public let sampleRate: Double
        public let frames: Int
        public let channels: [[Float]]

        public init(sampleRate: Double, frames: Int, channels: [[Float]]) {
            self.sampleRate = sampleRate
            self.frames = frames
            self.channels = channels
        }
    }

    private struct Slot: Sendable {
        var frames = 0
        var channels = 0
        var sampleRate = 0.0
    }

    private struct State: Sendable {
        var slots: [Slot]
        var samples: [Float]
        var head = 0
        var count = 0
        var closed = false
        var failure: Failure?
    }

    private struct UncheckedBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    public let configuration: Configuration

    private let lock: OSAllocatedUnfairLock<State>
    private let contentionLock: OSAllocatedUnfairLock<Bool>
    private let maxFrames: Int
    private let maxChannels: Int
    private let slotStride: Int

    /// Creates an ingress with all slot storage allocated up front.
    ///
    /// - Throws: `AudioIngressError.invalidConfiguration` unless `slots`,
    ///   `maxFrames`, and `maxChannels` are all positive and their product
    ///   fits in an `Int`.
    public init(configuration: Configuration = AudioIngress.defaultConfiguration) throws {
        guard configuration.slots > 0,
              configuration.maxFrames > 0,
              configuration.maxChannels > 0
        else {
            throw AudioIngressError.invalidConfiguration
        }

        let (slotStride, strideOverflow) = configuration.maxChannels
            .multipliedReportingOverflow(by: configuration.maxFrames)
        guard !strideOverflow else {
            throw AudioIngressError.invalidConfiguration
        }
        let (totalSamples, totalOverflow) = slotStride
            .multipliedReportingOverflow(by: configuration.slots)
        guard !totalOverflow else {
            throw AudioIngressError.invalidConfiguration
        }

        self.configuration = configuration
        self.maxFrames = configuration.maxFrames
        self.maxChannels = configuration.maxChannels
        self.slotStride = slotStride
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                slots: [Slot](repeating: Slot(), count: configuration.slots),
                samples: [Float](repeating: 0, count: totalSamples)
            )
        )
        self.contentionLock = OSAllocatedUnfairLock(initialState: false)
    }

    /// Copies one non-interleaved Float32 PCM buffer into the next free slot.
    ///
    /// This is the audio-thread path. It never blocks: if the state lock is
    /// unavailable, it tries to latch `.contention` through a second
    /// nonblocking lock and returns `false`. If that second lock is also
    /// unavailable, it still returns `false` without latching `.contention`;
    /// callers must treat any `false` return as terminal. No allocation,
    /// logging, or actor hop occurs here.
    ///
    /// - Returns: `true` when the buffer was copied, `false` after any failure.
    @discardableResult
    public func publish(_ buffer: AVAudioPCMBuffer) -> Bool {
        let maxFrames = self.maxFrames
        let maxChannels = self.maxChannels
        let slotCount = configuration.slots
        let slotStride = self.slotStride
        let contentionLock = self.contentionLock
        let wrapped = UncheckedBuffer(buffer: buffer)

        let result = lock.withLockIfAvailable { state -> Bool in
            if state.failure != nil {
                return false
            }
            if let contended = contentionLock.withLockIfAvailable({ $0 }) {
                if contended {
                    return false
                }
            } else {
                return false
            }
            if state.closed {
                state.failure = .closed
                return false
            }

            let sourceBuffer = wrapped.buffer
            let format = sourceBuffer.format
            guard format.commonFormat == .pcmFormatFloat32,
                  !format.isInterleaved,
                  let source = sourceBuffer.floatChannelData
            else {
                state.failure = .invalidFormat
                return false
            }

            let channelCount = Int(format.channelCount)
            let frames = Int(sourceBuffer.frameLength)
            guard channelCount >= 1,
                  channelCount <= maxChannels,
                  frames >= 0,
                  frames <= maxFrames
            else {
                state.failure = .invalidFormat
                return false
            }

            guard state.count < slotCount else {
                state.failure = .overflow
                return false
            }

            let slotIndex = (state.head + state.count) % slotCount
            let baseOffset = slotIndex * slotStride
            state.samples.withUnsafeMutableBufferPointer { destination in
                guard let base = destination.baseAddress else { return }
                for channel in 0..<channelCount {
                    let destinationChannel = base.advanced(by: baseOffset + channel * maxFrames)
                    destinationChannel.update(from: source[channel], count: frames)
                }
            }
            state.slots[slotIndex] = Slot(
                frames: frames,
                channels: channelCount,
                sampleRate: format.sampleRate
            )
            state.count += 1
            return true
        }

        if let result {
            return result
        }

        // The state lock was unavailable. Record contention if the dedicated
        // latch is free; otherwise a failed publish is still terminal.
        _ = contentionLock.withLockIfAvailable { $0 = true }
        return false
    }

    /// Pops the oldest chunk, or returns `nil` when no chunks are pending.
    ///
    /// Copies the slot's samples into new arrays for the consumer. Never call
    /// this from the audio thread.
    public func next() -> Chunk? {
        let slotCount = configuration.slots
        let maxFrames = self.maxFrames
        let slotStride = self.slotStride
        return lock.withLock { state -> Chunk? in
            guard state.count > 0 else {
                return nil
            }
            let slotIndex = state.head
            let slot = state.slots[slotIndex]
            let frames = slot.frames
            let channels = slot.channels
            let baseOffset = slotIndex * slotStride

            var channelArrays: [[Float]] = []
            channelArrays.reserveCapacity(channels)
            state.samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                for channel in 0..<channels {
                    let start = baseOffset + channel * maxFrames
                    channelArrays.append(
                        Array(UnsafeBufferPointer(start: base.advanced(by: start), count: frames))
                    )
                }
            }

            state.head = (state.head + 1) % slotCount
            state.count -= 1
            return Chunk(
                sampleRate: slot.sampleRate,
                frames: frames,
                channels: channelArrays
            )
        }
    }

    /// Number of chunks waiting for the consumer.
    public var pendingCount: Int {
        lock.withLock { $0.count }
    }

    /// The latched failure, or `nil` when none has occurred.
    public var failure: Failure? {
        if let latched = lock.withLock({ $0.failure }) {
            return latched
        }
        return contentionLock.withLock { $0 ? .contention : nil }
    }

    /// True after `close()` has been called.
    public var isClosed: Bool {
        lock.withLock { $0.closed }
    }

    /// Marks the ingress closed and drops pending chunks.
    public func close() {
        lock.withLock { state in
            state.closed = true
            state.head = 0
            state.count = 0
        }
    }

    /// Drops pending chunks, clears the latched failure, and resets the
    /// contention latch so the same ingress can be reused for a new session.
    ///
    /// Preallocated slots and sample storage are kept. A closed ingress stays
    /// closed with its `.closed` failure latched.
    public func reset() {
        lock.withLock { state in
            state.head = 0
            state.count = 0
            state.failure = state.closed ? .closed : nil
            contentionLock.withLock { $0 = false }
        }
    }

    /// Drops pending chunks while keeping the ingress open and any failure.
    public func removeAll() {
        lock.withLock { state in
            state.head = 0
            state.count = 0
        }
    }
}
