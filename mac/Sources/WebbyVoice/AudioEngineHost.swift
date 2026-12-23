import AVFAudio

/// Errors thrown by `AudioEngineHost`.
public enum CaptureError: Error, Equatable, Sendable {
    /// No usable audio input device or format is available.
    case unavailable
    /// The audio engine failed to start.
    case startFailed(String)
}

/// The sole owner of the `AVAudioEngine` capture lifecycle.
///
/// `startCapture()` is idempotent: calling it while already running returns
/// without restarting the engine or installing another tap. `stopCapture()` is
/// safe to call before start or repeatedly.
public final class AudioEngineHost {
    public private(set) var isRunning: Bool = false

    private let ingress: AudioIngress
    private let makeEngine: () -> AudioCaptureEngine
    private var engine: AudioCaptureEngine?
    private var tapInstalled = false

    /// Creates a host with an injected engine factory.
    ///
    /// - Parameters:
    ///   - ingress: The bounded handoff that receives copied input buffers.
    ///   - engineFactory: Creates a fresh `AVAudioEngine` when capture starts.
    public init(
        ingress: AudioIngress,
        engineFactory: @escaping () -> AVAudioEngine = { AVAudioEngine() }
    ) {
        self.ingress = ingress
        self.makeEngine = {
            SystemAudioCaptureEngine(engine: engineFactory())
        }
    }

    init(
        ingress: AudioIngress,
        captureEngineFactory: @escaping () -> AudioCaptureEngine
    ) {
        self.ingress = ingress
        self.makeEngine = captureEngineFactory
    }

    /// Starts capturing input into the ingress.
    ///
    /// If capture is already running, returns without restarting. Otherwise it
    /// configures non-interleaved Float32 mono/stereo input matching the input
    /// node, installs a tap that forwards to `AudioTap.makeTapBlock`, prepares
    /// the engine, and starts it.
    ///
    /// - Throws: `CaptureError.unavailable` if no usable input format exists,
    ///   or `CaptureError.startFailed` if the engine cannot start.
    public func startCapture() throws {
        if isRunning {
            return
        }

        let captureEngine = makeEngine()
        var installedTap = false
        do {
            let format = try captureEngine.inputFormat()
            guard format.commonFormat == .pcmFormatFloat32,
                  !format.isInterleaved,
                  format.channelCount >= 1,
                  format.sampleRate > 0
            else {
                throw CaptureError.unavailable
            }

            let tap = AudioTap.makeTapBlock(ingress: ingress)
            captureEngine.installTap(
                bufferSize: 4_096,
                format: format,
                block: tap
            )
            installedTap = true
            captureEngine.prepare()
            try captureEngine.start()

            self.engine = captureEngine
            self.tapInstalled = true
            self.isRunning = true
        } catch {
            if installedTap {
                captureEngine.removeTap()
            }
            captureEngine.stop()
            self.engine = nil
            self.tapInstalled = false
            self.isRunning = false

            if let captureError = error as? CaptureError {
                throw captureError
            }
            throw CaptureError.startFailed(String(describing: error))
        }
    }

    /// Stops capture, removes the tap, and clears the engine state.
    ///
    /// Safe to call when not running.
    public func stopCapture() {
        guard let captureEngine = engine else {
            tapInstalled = false
            isRunning = false
            return
        }
        if tapInstalled {
            captureEngine.removeTap()
        }
        captureEngine.stop()
        engine = nil
        tapInstalled = false
        isRunning = false
    }
}

protocol AudioCaptureEngine: AnyObject {
    func inputFormat() throws -> AVAudioFormat
    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping AVAudioNodeTapBlock
    )
    func removeTap()
    func prepare()
    func start() throws
    func stop()
}

private final class SystemAudioCaptureEngine: AudioCaptureEngine {
    private let engine: AVAudioEngine

    init(engine: AVAudioEngine) {
        self.engine = engine
    }

    func inputFormat() throws -> AVAudioFormat {
        let node = engine.inputNode
        let hardwareFormat = node.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0,
              hardwareFormat.channelCount > 0,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: hardwareFormat.sampleRate,
                  channels: hardwareFormat.channelCount,
                  interleaved: false
              )
        else {
            throw CaptureError.unavailable
        }
        return format
    }

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping AVAudioNodeTapBlock
    ) {
        engine.inputNode.installTap(
            onBus: 0,
            bufferSize: bufferSize,
            format: format,
            block: block
        )
    }

    func removeTap() {
        engine.inputNode.removeTap(onBus: 0)
    }

    func prepare() {
        engine.prepare()
    }

    func start() throws {
        try engine.start()
    }

    func stop() {
        engine.stop()
    }
}
