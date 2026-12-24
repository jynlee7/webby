import Foundation
import AVFAudio
import WebbyVoice

/// Audio capture owned by a dictation session.
@MainActor
protocol DictationCapturing: AnyObject {
    var isRunning: Bool { get }
    func startCapture() throws
    func stopCapture()
}

extension AudioEngineHost: DictationCapturing {}

/// On-device speech recognition owned by a dictation session.
@MainActor
protocol DictationRecognizing: AnyObject {
    var onFinalText: ((String) -> Void)? { get set }
    var onError: ((LocalSpeechError) -> Void)? { get set }
    func capability() -> SpeechCapability
    func start(generation: Int) async -> Result<Void, LocalSpeechError>
    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool
    func finish() async -> [SpeechSegment]
    func cancel()
}

/// The app-wide dictation session, as used by `NotesController`.
@MainActor
protocol DictationControlling: AnyObject {
    var state: DictationController.State { get }
    var onText: ((String) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    var onStateChange: (@MainActor (DictationController.State) -> Void)? { get set }
    func start() async
    func stop() async
    func cancel()
}

/// App-side dictation state machine.
///
/// All state changes happen on the main actor. Every suspension is followed by
/// a session-token check so callbacks and results from a cancelled or failed
/// session cannot mutate a later one.
@MainActor
final class DictationController: DictationControlling {
    enum State: Equatable, Sendable {
        case idle
        case requestingPermission
        case preparing
        case recording
        case stopping
        case unavailable(LocalSpeechError)
        case failed(String)
    }

    private let capture: any DictationCapturing
    private let recognizer: any DictationRecognizing
    private let ingress: AudioIngress?
    private let nextChunk: @MainActor () -> AudioIngress.Chunk?
    private let hasAudioSource: Bool
    private let maxDuration: Duration
    private let sleep: @Sendable (Duration) async -> Void
    private let cartesia: CartesiaDictationSession?

    private(set) var state: State = .idle
    var isRecording: Bool { state == .recording }

    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?
    var onRequiresConsent: (@MainActor () -> Void)?
    var onRetryStateChange: (@MainActor (Bool) -> Void)?

    /// True when the failed Cartesia session still has buffered audio that can
    /// be replayed on the on-device recognizer. Excludes expired or consumed
    /// buffers.
    var canRetryLocal: Bool {
        guard let cartesia else { return false }
        return cartesia.canRetry
    }

    /// Alias used by views that show the retry affordance.
    var retryAvailable: Bool { canRetryLocal }

    private enum ActiveBackend {
        case local
        case cartesia
    }

    /// Invalidates callbacks and in-flight work. Incremented on start, cancel
    /// and terminal failures.
    private var token = 0
    /// Backend actually started for the current session. Reset whenever the
    /// session finishes, cancels, fails, deinitializes or starts anew.
    private var activeBackend: ActiveBackend?
    /// The recognition generation passed to the recognizer. Incremented only
    /// when a new recognition session starts.
    private var generation = 0
    private var limitTask: Task<Void, Never>?
    private var pumpTask: Task<Void, Never>?
    /// Final segments already delivered live through `onFinalText`, so a stop
    /// does not deliver them a second time when `finish()` returns all of them.
    private var deliveredSegmentCount = 0
    private var cartesiaConverter: PCMConverter?
    private var cartesiaConverterSampleRate: Double?
    private var cartesiaConverterChannels: Int?
    private var cartesiaFrameSession = UUID()
    private var retryDeliveredPrefix = ""
    private var retryAccumulated = ""
    private var retryEmittedText = ""
    private var retryDedupDiverged = false

    init(
        capture: any DictationCapturing,
        recognizer: any DictationRecognizing,
        ingress: AudioIngress? = nil,
        nextChunk: (@MainActor () -> AudioIngress.Chunk?)? = nil,
        maxDuration: Duration = .seconds(120),
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            _ = try? await Task.sleep(for: duration)
        },
        onText: @escaping (String) -> Void = { _ in },
        onError: ((String) -> Void)? = nil,
        onStateChange: (@MainActor (State) -> Void)? = nil,
        cartesia: CartesiaDictationSession? = nil,
        onRequiresConsent: (@MainActor () -> Void)? = nil,
        onRetryStateChange: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.capture = capture
        self.recognizer = recognizer
        self.ingress = ingress
        if let nextChunk {
            self.nextChunk = nextChunk
            self.hasAudioSource = true
        } else if let ingress {
            self.nextChunk = { ingress.next() }
            self.hasAudioSource = true
        } else {
            self.nextChunk = { nil }
            self.hasAudioSource = false
        }
        self.maxDuration = maxDuration
        self.sleep = sleep
        self.onText = onText
        self.onError = onError
        self.onStateChange = onStateChange
        self.cartesia = cartesia
        self.onRequiresConsent = onRequiresConsent
        self.onRetryStateChange = onRetryStateChange
    }

    deinit {
        MainActor.assumeIsolated {
            self.activeBackend = nil
            self.cartesia?.cancelImmediately()
        }
    }

    private func setState(_ newState: State) {
        state = newState
        onStateChange?(newState)
    }

    /// Starts a dictation session from an idle or terminal state.
    func start() async {
        switch state {
        case .idle, .unavailable, .failed:
            break
        case .requestingPermission, .preparing, .recording, .stopping:
            return
        }

        token += 1
        let activeToken = token
        activeBackend = nil
        deliveredSegmentCount = 0
        cancelPump()
        limitTask?.cancel()
        limitTask = nil
        setState(.requestingPermission)

        if let cartesia {
            await startWithCartesia(cartesia, activeToken: activeToken)
            return
        }
        await startLocal(activeToken: activeToken)
    }

    private func startLocal(activeToken: Int) async {
        switch recognizer.capability() {
        case .available:
            break
        case .unavailable(let error):
            guard token == activeToken, state == .requestingPermission else { return }
            setState(.unavailable(error))
            onError?(Self.message(for: error))
            return
        }

        generation += 1
        let activeGeneration = generation
        let startResult = await recognizer.start(generation: activeGeneration)
        guard token == activeToken, state == .requestingPermission else { return }
        switch startResult {
        case .success:
            break
        case .failure(let error):
            setState(Self.failureState(for: error))
            onError?(Self.message(for: error))
            return
        }

        ingress?.reset()
        setState(.preparing)
        do {
            try capture.startCapture()
        } catch {
            guard token == activeToken, state == .preparing else {
                if token == activeToken, capture.isRunning {
                    capture.stopCapture()
                }
                return
            }
            recognizer.cancel()
            if capture.isRunning {
                capture.stopCapture()
            }
            let message = String(describing: error)
            setState(.failed(message))
            onError?(message)
            return
        }
        guard token == activeToken, state == .preparing else {
            if capture.isRunning {
                capture.stopCapture()
            }
            return
        }

        activeBackend = .local
        setState(.recording)
        bindCallbacks(for: activeToken)
        scheduleLimit(for: activeToken)
        startPump(for: activeToken)
    }

    private func startWithCartesia(
        _ cartesia: CartesiaDictationSession,
        activeToken: Int
    ) async {
        cartesia.dismissRetry()
        onRetryStateChange?(false)
        bindCartesiaCallbacks(cartesia, activeToken: activeToken)

        let outcome = await cartesia.begin()
        guard token == activeToken, state == .requestingPermission else { return }
        switch outcome {
        case .consentRequired:
            onRequiresConsent?()
            await startLocal(activeToken: activeToken)
            return
        case .fallback:
            await startLocal(activeToken: activeToken)
            return
        case .ready:
            break
        }

        cartesiaConverter = nil
        cartesiaConverterSampleRate = nil
        cartesiaConverterChannels = nil
        cartesiaFrameSession = UUID()
        ingress?.reset()
        setState(.preparing)
        do {
            try capture.startCapture()
        } catch {
            guard token == activeToken, state == .preparing else {
                if token == activeToken, capture.isRunning {
                    capture.stopCapture()
                }
                return
            }
            if capture.isRunning {
                capture.stopCapture()
            }
            activeBackend = nil
            let message = String(describing: error)
            await cartesia.cancel()
            guard token == activeToken else { return }
            setState(.failed(message))
            onError?(message)
            return
        }
        guard token == activeToken, state == .preparing else {
            if capture.isRunning {
                capture.stopCapture()
            }
            return
        }

        activeBackend = .cartesia
        setState(.recording)
        scheduleLimit(for: activeToken)
        startCartesiaPump(for: activeToken, cartesia: cartesia)
    }

    /// Stops recording, finalizes recognition, delivers any remaining final
    /// segments in order, and returns to idle.
    func stop() async {
        guard state == .recording else { return }
        switch activeBackend {
        case .cartesia:
            guard let cartesia else { return }
            await stopCartesia(cartesia)
        case .local, nil:
            await stopLocal()
        }
    }

    private func stopLocal() async {
        guard activeBackend == .local else { return }
        let activeToken = token

        // Turn the hardware off before draining the ingress and waiting for
        // recognition to finalize.
        capture.stopCapture()
        let pump = pumpTask
        pumpTask = nil
        pump?.cancel()
        guard token == activeToken, state == .recording else { return }

        setState(.stopping)
        limitTask?.cancel()
        limitTask = nil

        if hasAudioSource {
            while token == activeToken, state == .stopping, let chunk = nextChunk() {
                switch consumeChunk(chunk, activeToken: activeToken, expectedState: .stopping) {
                case .appended, .skipped:
                    continue
                case .stale:
                    return
                case .failed(let message):
                    handleFailure(.recognitionFailed(message))
                    return
                }
            }
        }
        guard token == activeToken, state == .stopping else { return }
        ingress?.removeAll()

        let segments = await recognizer.finish()
        guard token == activeToken, state == .stopping else { return }

        recognizer.onFinalText = nil
        recognizer.onError = nil

        let skip = min(deliveredSegmentCount, segments.count)
        let pending = segments.dropFirst(skip)
        for segment in pending {
            guard token == activeToken, state == .stopping else { return }
            onText?(segment.text)
        }
        guard token == activeToken, state == .stopping else { return }
        deliveredSegmentCount = 0
        activeBackend = nil
        setState(.idle)
    }

    /// Cancels the current session and discards pending finalization. Text
    /// already delivered through `onText` stays with the caller.
    func cancel() {
        guard state != .idle else { return }
        let previousState = state
        let backend = activeBackend
        activeBackend = nil
        token += 1
        cancelPump()
        ingress?.removeAll()
        setState(.idle)
        limitTask?.cancel()
        limitTask = nil
        if capture.isRunning {
            capture.stopCapture()
        }
        recognizer.cancel()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
        cartesiaConverter = nil
        cartesiaConverterSampleRate = nil
        cartesiaConverterChannels = nil
        if let cartesia {
            let needsCartesiaCleanup = backend == .cartesia
                || cartesia.failureMessage != nil
                || previousState == .requestingPermission
                || previousState == .preparing
                || previousState == .stopping
            if needsCartesiaCleanup {
                onRetryStateChange?(false)
                cartesia.cancelImmediately()
            }
        }
    }

    /// Discards any buffered retry audio without starting another session.
    func dismissRetry() {
        guard let cartesia else { return }
        cartesia.dismissRetry()
        onRetryStateChange?(false)
    }

    /// Handles a recognition failure for the active session.
    func handleFailure(_ error: LocalSpeechError) {
        guard state == .recording || state == .stopping else { return }
        token += 1
        activeBackend = nil
        cancelPump()
        ingress?.removeAll()
        setState(Self.failureState(for: error))
        limitTask?.cancel()
        limitTask = nil
        capture.stopCapture()
        recognizer.cancel()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
        onError?(Self.message(for: error))
    }

    private func stopCartesia(_ cartesia: CartesiaDictationSession) async {
        guard activeBackend == .cartesia else { return }
        let activeToken = token

        capture.stopCapture()
        let pump = pumpTask
        pumpTask = nil
        pump?.cancel()
        guard token == activeToken, state == .recording else { return }

        setState(.stopping)
        limitTask?.cancel()
        limitTask = nil

        if hasAudioSource {
            while token == activeToken, state == .stopping, let chunk = nextChunk() {
                switch await consumeCartesiaChunk(
                    chunk,
                    cartesia: cartesia,
                    activeToken: activeToken,
                    expectedState: .stopping
                ) {
                case .sent, .skipped:
                    continue
                case .stale:
                    return
                case .sessionFailed(let message):
                    guard token == activeToken, state == .stopping else { return }
                    activeBackend = nil
                    setState(.failed(message))
                    onError?(message)
                    onRetryStateChange?(cartesia.canRetry)
                    return
                case .localFailure(let message):
                    await cartesia.cancel()
                    guard token == activeToken, state == .stopping else { return }
                    activeBackend = nil
                    setState(.failed(message))
                    onError?(message)
                    onRetryStateChange?(false)
                    return
                }
            }
        }
        guard token == activeToken, state == .stopping else { return }
        ingress?.removeAll()

        let result = await cartesia.finish()
        guard token == activeToken, state == .stopping else { return }

        switch result {
        case .success:
            activeBackend = nil
            onRetryStateChange?(false)
            deliveredSegmentCount = 0
            setState(.idle)
        case let .failure(message, _, canRetry):
            activeBackend = nil
            onRetryStateChange?(canRetry)
            setState(.failed(message))
            onError?(message)
        }
    }

    private func bindCartesiaCallbacks(
        _ cartesia: CartesiaDictationSession,
        activeToken: Int
    ) {
        cartesia.onText = { [weak self] text in
            guard let self else { return }
            guard self.token == activeToken,
                  self.state == .recording || self.state == .stopping
            else { return }
            self.onText?(text)
        }
        cartesia.onFailure = { [weak self] message in
            guard let self else { return }
            guard let cartesia = self.cartesia else { return }
            self.handleCartesiaFailure(
                message,
                activeToken: activeToken,
                cartesia: cartesia
            )
        }
    }

    private func handleCartesiaFailure(
        _ message: String,
        activeToken: Int,
        cartesia: CartesiaDictationSession
    ) {
        guard token == activeToken, state == .recording else { return }
        token += 1
        activeBackend = nil
        cancelPump()
        ingress?.removeAll()
        limitTask?.cancel()
        limitTask = nil
        capture.stopCapture()
        recognizer.onFinalText = nil
        recognizer.onError = nil
        deliveredSegmentCount = 0
        cartesiaConverter = nil
        cartesiaConverterSampleRate = nil
        cartesiaConverterChannels = nil
        setState(.failed(message))
        onError?(message)
        onRetryStateChange?(cartesia.canRetry)
    }

    private enum CartesiaChunkResult {
        case sent
        case skipped
        case stale
        case sessionFailed(String)
        case localFailure(String)
    }

    private func consumeCartesiaChunk(
        _ chunk: AudioIngress.Chunk,
        cartesia: CartesiaDictationSession,
        activeToken: Int,
        expectedState: State
    ) async -> CartesiaChunkResult {
        guard token == activeToken, state == expectedState,
              activeBackend == .cartesia
        else {
            return .stale
        }
        guard chunk.frames >= 0 else {
            return .localFailure("invalid audio chunk")
        }
        guard chunk.frames > 0 else {
            return .skipped
        }
        guard let converter = makeCartesiaConverter(for: chunk) else {
            return .localFailure("unsupported audio format")
        }
        let frames: [PCMFrame]
        do {
            frames = try converter.append(chunk, session: cartesiaFrameSession)
        } catch {
            return .localFailure(String(describing: error))
        }
        for frame in frames {
            guard token == activeToken, state == expectedState,
                  activeBackend == .cartesia
            else {
                return .stale
            }
            let sent = await cartesia.send(frame)
            guard token == activeToken, state == expectedState,
                  activeBackend == .cartesia
            else {
                return .stale
            }
            if !sent {
                if let message = cartesia.failureMessage {
                    return .sessionFailed(message)
                }
                return .localFailure("Cartesia could not send audio")
            }
        }
        return .sent
    }

    private func makeCartesiaConverter(for chunk: AudioIngress.Chunk) -> PCMConverter? {
        if let existing = cartesiaConverter,
           cartesiaConverterSampleRate == chunk.sampleRate,
           cartesiaConverterChannels == chunk.channels.count
        {
            return existing
        }
        guard let converter = try? PCMConverter(
            inputSampleRate: chunk.sampleRate,
            inputChannels: chunk.channels.count
        ) else {
            return nil
        }
        cartesiaConverter = converter
        cartesiaConverterSampleRate = chunk.sampleRate
        cartesiaConverterChannels = chunk.channels.count
        return converter
    }

    private func startCartesiaPump(
        for activeToken: Int,
        cartesia: CartesiaDictationSession
    ) {
        guard hasAudioSource else { return }
        pumpTask?.cancel()
        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.token == activeToken,
                      self.state == .recording,
                      self.activeBackend == .cartesia
                else { return }
                if let ingress = self.ingress, let failure = ingress.failure {
                    await cartesia.cancel()
                    guard self.token == activeToken, self.state == .recording else { return }
                    self.handleCartesiaFailure(
                        "audio ingress: \(failure)",
                        activeToken: activeToken,
                        cartesia: cartesia
                    )
                    return
                }
                guard let chunk = self.nextChunk() else {
                    do {
                        try await Task.sleep(for: .milliseconds(5))
                    } catch {
                        return
                    }
                    continue
                }
                guard !Task.isCancelled else { return }
                switch await self.consumeCartesiaChunk(
                    chunk,
                    cartesia: cartesia,
                    activeToken: activeToken,
                    expectedState: .recording
                ) {
                case .sent, .skipped:
                    continue
                case .stale:
                    return
                case .sessionFailed(let message):
                    if self.token == activeToken, self.state == .recording {
                        self.handleCartesiaFailure(
                            message,
                            activeToken: activeToken,
                            cartesia: cartesia
                        )
                    }
                    return
                case .localFailure(let message):
                    await cartesia.cancel()
                    guard self.token == activeToken, self.state == .recording else { return }
                    self.handleCartesiaFailure(
                        message,
                        activeToken: activeToken,
                        cartesia: cartesia
                    )
                    return
                }
            }
        }
    }

    /// Replays the failed Cartesia session's buffered audio through on-device
    /// recognition without a network retry or duplicate committed text.
    func retryWithLocal() async {
        guard case .failed = state, let cartesia else { return }
        activeBackend = nil

        let capability = recognizer.capability()
        if case .unavailable(let error) = capability {
            let message = Self.message(for: error)
            setState(.failed(message))
            onError?(message)
            onRetryStateChange?(cartesia.canRetry)
            return
        }
        guard cartesia.canRetry else {
            onRetryStateChange?(false)
            return
        }
        let frames = cartesia.takeRetryFrames()
        guard !frames.isEmpty else {
            onRetryStateChange?(false)
            return
        }
        onRetryStateChange?(false)

        token += 1
        let activeToken = token
        deliveredSegmentCount = 0
        retryDeliveredPrefix = cartesia.deliveredText
        retryAccumulated = ""
        retryEmittedText = ""
        retryDedupDiverged = false
        generation += 1
        let activeGeneration = generation
        setState(.preparing)

        let startResult = await recognizer.start(generation: activeGeneration)
        guard token == activeToken, state == .preparing else { return }
        switch startResult {
        case .success:
            break
        case .failure(let error):
            let message = Self.message(for: error)
            setState(.failed(message))
            onError?(message)
            return
        }

        recognizer.onFinalText = { [weak self] text in
            guard let self else { return }
            guard self.token == activeToken,
                  self.state == .recording || self.state == .stopping
            else { return }
            self.deliveredSegmentCount += 1
            self.processRetrySegment(text, activeToken: activeToken)
        }
        recognizer.onError = { [weak self] error in
            guard let self else { return }
            guard self.token == activeToken,
                  self.state == .recording || self.state == .stopping
            else { return }
            self.handleFailure(error)
        }

        activeBackend = .local
        setState(.recording)
        for frame in frames {
            guard token == activeToken, state == .recording else { return }
            guard let buffer = Self.makeSpeechBuffer(from: frame) else {
                handleFailure(.recognitionFailed("invalid audio frame"))
                return
            }
            if !recognizer.append(buffer) {
                guard token == activeToken, state == .recording else { return }
                handleFailure(.recognitionFailed("recognizer rejected audio"))
                return
            }
        }
        guard token == activeToken, state == .recording else { return }
        setState(.stopping)
        let segments = await recognizer.finish()
        guard token == activeToken, state == .stopping else { return }

        recognizer.onFinalText = nil
        recognizer.onError = nil
        let skip = min(deliveredSegmentCount, segments.count)
        for segment in segments.dropFirst(skip) {
            guard token == activeToken, state == .stopping else { return }
            processRetrySegment(segment.text, activeToken: activeToken)
        }
        guard token == activeToken, state == .stopping else { return }
        deliveredSegmentCount = 0
        activeBackend = nil
        setState(.idle)
    }

    private func processRetrySegment(_ segment: String, activeToken: Int) {
        guard token == activeToken,
              state == .recording || state == .stopping
        else { return }
        retryAccumulated += segment
        if retryDedupDiverged {
            if !segment.isEmpty {
                onText?(segment)
            }
            return
        }
        let base = retryDeliveredPrefix
        if base.hasPrefix(retryAccumulated) {
            return
        }
        if retryAccumulated.hasPrefix(base) {
            let newText = String(retryAccumulated.dropFirst(base.count))
            if newText.hasPrefix(retryEmittedText) {
                let delta = String(newText.dropFirst(retryEmittedText.count))
                retryEmittedText = newText
                if !delta.isEmpty {
                    onText?(delta)
                }
            } else {
                retryEmittedText = newText
                if !newText.isEmpty {
                    onText?(newText)
                }
            }
            return
        }
        retryDedupDiverged = true
        retryEmittedText = retryAccumulated
        if !retryAccumulated.isEmpty {
            onText?(retryAccumulated)
        }
    }

    private static func makeSpeechBuffer(from frame: PCMFrame) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(PCMFrame.sampleRate),
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(PCMFrame.samplesPerFrame)
        ),
        let destination = buffer.int16ChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(PCMFrame.samplesPerFrame)
        var samples = [Int16](repeating: 0, count: PCMFrame.samplesPerFrame)
        frame.bytes.withUnsafeBytes { raw in
            let available = min(PCMFrame.samplesPerFrame, raw.count / 2)
            for index in 0..<available {
                let low = UInt16(raw[index * 2])
                let high = UInt16(raw[index * 2 + 1])
                samples[index] = Int16(bitPattern: low | (high << 8))
            }
        }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                destination.update(from: base, count: PCMFrame.samplesPerFrame)
            }
        }
        return buffer
    }

    private enum ChunkResult {
        case appended
        case skipped
        case stale
        case failed(String)
    }

    private func consumeChunk(
        _ chunk: AudioIngress.Chunk,
        activeToken: Int,
        expectedState: State
    ) -> ChunkResult {
        guard token == activeToken, state == expectedState,
              activeBackend == .local
        else {
            return .stale
        }
        guard chunk.frames >= 0 else {
            return .failed("invalid audio chunk")
        }
        guard chunk.frames > 0 else {
            return .skipped
        }
        guard let buffer = Self.makeBuffer(from: chunk) else {
            return .failed("invalid audio chunk")
        }
        guard token == activeToken, state == expectedState else {
            return .stale
        }
        if !recognizer.append(buffer) {
            guard token == activeToken, state == expectedState else {
                return .stale
            }
            return .failed("recognizer rejected audio")
        }
        return .appended
    }

    private func startPump(for activeToken: Int) {
        guard hasAudioSource else { return }
        pumpTask?.cancel()
        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.token == activeToken,
                      self.state == .recording,
                      self.activeBackend == .local
                else { return }
                if let ingress = self.ingress, let failure = ingress.failure {
                    self.handleFailure(.recognitionFailed("audio ingress: \(failure)"))
                    return
                }
                guard let chunk = self.nextChunk() else {
                    do {
                        try await Task.sleep(for: .milliseconds(5))
                    } catch {
                        return
                    }
                    continue
                }
                guard !Task.isCancelled else { return }
                switch self.consumeChunk(chunk, activeToken: activeToken, expectedState: .recording) {
                case .appended, .skipped:
                    continue
                case .stale:
                    return
                case .failed(let message):
                    self.handleFailure(.recognitionFailed(message))
                    return
                }
            }
        }
    }

    private func cancelPump() {
        pumpTask?.cancel()
        pumpTask = nil
    }

    private static func makeBuffer(from chunk: AudioIngress.Chunk) -> AVAudioPCMBuffer? {
        guard chunk.sampleRate.isFinite,
              chunk.sampleRate > 0,
              !chunk.channels.isEmpty,
              chunk.frames <= Int(UInt32.max),
              chunk.channels.count <= Int(UInt32.max),
              chunk.channels.allSatisfy({ $0.count >= chunk.frames }),
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: chunk.sampleRate,
                  channels: AVAudioChannelCount(chunk.channels.count),
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(chunk.frames)
              ),
              let destination = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(chunk.frames)
        for (channelIndex, samples) in chunk.channels.enumerated() {
            let destinationChannel = destination[channelIndex]
            samples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    destinationChannel.update(from: base, count: chunk.frames)
                }
            }
        }
        return buffer
    }

    private func bindCallbacks(for activeToken: Int) {
        recognizer.onFinalText = { [weak self] text in
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            self.deliveredSegmentCount += 1
            self.onText?(text)
        }
        recognizer.onError = { [weak self] error in
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            self.handleFailure(error)
        }
    }

    private func scheduleLimit(for activeToken: Int) {
        let maxDuration = self.maxDuration
        let sleep = self.sleep
        limitTask?.cancel()
        limitTask = Task { @MainActor [weak self] in
            await sleep(maxDuration)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard self.token == activeToken, self.state == .recording else { return }
            await self.stop()
        }
    }

    private static func failureState(for error: LocalSpeechError) -> State {
        switch error {
        case .microphoneDenied, .speechDenied, .restricted,
             .unsupportedLocale, .onDeviceUnavailable, .recognizerUnavailable:
            return .unavailable(error)
        case .alreadyRunning, .notRunning, .recognitionFailed, .finishTimedOut:
            return .failed(message(for: error))
        }
    }

    private static func message(for error: LocalSpeechError) -> String {
        String(describing: error)
    }
}

/// Live `DictationRecognizing` adapter around `LocalSpeech`.
///
/// `LocalSpeech` may invoke its callbacks on any thread; the adapter hops to
/// the main actor before calling the controller-facing callbacks.
@MainActor
final class LocalSpeechRecognizerAdapter: DictationRecognizing {
    var onFinalText: ((String) -> Void)?
    var onError: ((LocalSpeechError) -> Void)?

    private let speech: LocalSpeech

    init(speech: LocalSpeech = LocalSpeech()) {
        self.speech = speech
        speech.onSegment = { [weak self] segment in
            Task { @MainActor [weak self] in
                self?.onFinalText?(segment.text)
            }
        }
        speech.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.onError?(error)
            }
        }
    }

    func capability() -> SpeechCapability {
        speech.capability()
    }

    func start(generation: Int) async -> Result<Void, LocalSpeechError> {
        await speech.start(generation: generation)
    }

    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        speech.append(buffer)
    }

    func finish() async -> [SpeechSegment] {
        await speech.finish()
    }

    func cancel() {
        speech.cancel()
    }
}
