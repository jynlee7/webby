import Foundation

/// Errors thrown by `PCMRingBuffer`.
public enum PCMRingBufferError: Error, Equatable, Sendable {
    /// The requested capacity was not positive.
    case invalidCapacity
    /// An append would exceed the buffer's capacity; the buffer is unchanged.
    case overflow
}

/// A memory-only ring buffer of PCM bytes in arrival order.
///
/// Storage is a single `Data` value; no files or external buffers are used.
/// Failed appends leave the buffer unchanged.
public struct PCMRingBuffer: Equatable, Sendable {
    /// 120 s at 16 kHz mono signed 16-bit PCM.
    public static let defaultCapacityBytes = 3_840_000

    public let capacityBytes: Int
    public private(set) var count: Int
    private var storage: Data

    /// True when the buffer contains no bytes.
    public var isEmpty: Bool { count == 0 }

    /// True when the buffer contains exactly `capacityBytes` bytes.
    public var isFull: Bool { count == capacityBytes }

    /// Creates an empty buffer with the given capacity in bytes.
    ///
    /// - Throws: `PCMRingBufferError.invalidCapacity` unless `capacityBytes > 0`.
    public init(capacityBytes: Int = PCMRingBuffer.defaultCapacityBytes) throws {
        guard capacityBytes > 0 else {
            throw PCMRingBufferError.invalidCapacity
        }
        self.capacityBytes = capacityBytes
        self.count = 0
        self.storage = Data()
    }

    /// Appends `data` in order.
    ///
    /// - Throws: `PCMRingBufferError.overflow` if the append would exceed
    ///   `capacityBytes`; in that case the buffer is unchanged.
    public mutating func append(_ data: Data) throws {
        guard data.count <= capacityBytes - count else {
            throw PCMRingBufferError.overflow
        }
        storage.append(data)
        count += data.count
    }

    /// Appends the frame's full `bytes` payload.
    ///
    /// - Throws: `PCMRingBufferError.overflow` if the append would exceed
    ///   `capacityBytes`; in that case the buffer is unchanged.
    public mutating func append(_ frame: PCMFrame) throws {
        try append(frame.bytes)
    }

    /// Returns a copy of the buffered bytes in order.
    public func snapshot() -> Data {
        storage
    }

    /// Removes all buffered bytes while keeping the capacity.
    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        count = 0
    }
}
