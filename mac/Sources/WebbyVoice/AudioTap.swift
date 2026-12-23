import AVFAudio

/// Nonisolated audio-tap helpers.
///
/// The tap block only forwards to `AudioIngress.publish` through `copy`. It
/// captures only the Sendable ingress, so it performs no allocation, logging,
/// blocking, or actor hop on the audio thread.
public enum AudioTap {
    /// Creates an `AVAudioNodeTapBlock` that copies buffers into `ingress`.
    public nonisolated static func makeTapBlock(
        ingress: AudioIngress
    ) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            AudioTap.copy(buffer, into: ingress)
        }
    }

    /// Copies one buffer into `ingress` and reports whether it was accepted.
    @discardableResult
    public nonisolated static func copy(
        _ buffer: AVAudioPCMBuffer,
        into ingress: AudioIngress
    ) -> Bool {
        ingress.publish(buffer)
    }
}
