import Foundation

/// One 100 ms frame of 16 kHz mono signed 16-bit little-endian PCM.
public struct PCMFrame: Equatable, Sendable {
    public static let sampleRate = 16_000
    public static let bytesPerSample = 2
    public static let samplesPerFrame = 1_600
    public static let byteCount = 3_200

    public let session: UUID
    public let sequence: UInt64
    public let bytes: Data
    /// Valid samples in `bytes`; at most `samplesPerFrame`. Only a terminal frame may pad.
    public let validSampleCount: Int

    /// Creates a frame from a fixed-size PCM payload.
    ///
    /// Returns `nil` unless `bytes` is exactly `byteCount` bytes and
    /// `validSampleCount` is in `1...samplesPerFrame`. The initializer never
    /// allocates or pads `bytes`; callers must pass a padded frame only as the
    /// terminal frame of a stream.
    public init?(session: UUID, sequence: UInt64, bytes: Data, validSampleCount: Int) {
        guard bytes.count == Self.byteCount,
              (1...Self.samplesPerFrame).contains(validSampleCount)
        else {
            return nil
        }
        self.session = session
        self.sequence = sequence
        self.bytes = bytes
        self.validSampleCount = validSampleCount
    }

    /// True when fewer than `samplesPerFrame` samples are valid. Such a frame
    /// is only valid as the terminal frame of a stream.
    public var isPadded: Bool { validSampleCount < Self.samplesPerFrame }
}
