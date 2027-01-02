import AVFoundation
import Foundation

/// Pure, deterministic speaker-routing and soft-clipping gain policy for iPhone full-duplex voice.
/// Ensures internal speaker playback stays loud and never silently falls back to the low-power top earpiece,
/// while faithfully respecting external Bluetooth headsets, wired headphones, AirPlay, USB audio, and CarPlay.
enum PhoneAudioRoutePolicy {
    /// Gain applied to normalized Float32 downlink PCM before soft-clipping (`~+3.2 dB` on speech).
    static let playbackGain: Float = 1.45

    /// Built-in internal ports (anything outside this set represents an external audio output device).
    private static let builtInOutputRawValues: Set<String> = [
        AVAudioSession.Port.builtInReceiver.rawValue,
        AVAudioSession.Port.builtInSpeaker.rawValue
    ]

    /// Explicit external output ports that must never be overridden by `.speaker`.
    private static let explicitExternalOutputRawValues: Set<String> = [
        AVAudioSession.Port.bluetoothHFP.rawValue,
        AVAudioSession.Port.bluetoothA2DP.rawValue,
        AVAudioSession.Port.bluetoothLE.rawValue,
        AVAudioSession.Port.headphones.rawValue,
        AVAudioSession.Port.headsetMic.rawValue,
        AVAudioSession.Port.airPlay.rawValue,
        AVAudioSession.Port.carAudio.rawValue,
        AVAudioSession.Port.usbAudio.rawValue,
        AVAudioSession.Port.lineOut.rawValue,
        AVAudioSession.Port.HDMI.rawValue
    ]

    /// Returns `true` when any active output port is an external headphone/Bluetooth/external device.
    static func hasExternalAudioOutput(outputPorts: [AVAudioSession.Port]) -> Bool {
        hasExternalAudioOutput(portRawValues: outputPorts.map(\.rawValue))
    }

    static func hasExternalAudioOutput(portRawValues: [String]) -> Bool {
        for raw in portRawValues {
            if explicitExternalOutputRawValues.contains(raw) || !builtInOutputRawValues.contains(raw) {
                return true
            }
        }
        return false
    }

    /// Returns `true` when there is no external headphone/Bluetooth output, so `.speaker` should be enforced.
    static func shouldForceSpeaker(outputPorts: [AVAudioSession.Port]) -> Bool {
        shouldForceSpeaker(portRawValues: outputPorts.map(\.rawValue))
    }

    static func shouldForceSpeaker(portRawValues: [String]) -> Bool {
        !hasExternalAudioOutput(portRawValues: portRawValues)
    }

    /// Returns `true` when no external output is active AND the route has drifted off `.builtInSpeaker`
    /// (for example to `.builtInReceiver` or an empty route), requiring a `.speaker` override reassertion.
    /// Returns `false` when already purely on `.builtInSpeaker` so route-change listeners never loop.
    static func needsSpeakerReassertion(outputPorts: [AVAudioSession.Port]) -> Bool {
        needsSpeakerReassertion(portRawValues: outputPorts.map(\.rawValue))
    }

    static func needsSpeakerReassertion(portRawValues: [String]) -> Bool {
        guard shouldForceSpeaker(portRawValues: portRawValues) else { return false }
        if portRawValues.isEmpty { return true }
        return portRawValues.contains { $0 != AVAudioSession.Port.builtInSpeaker.rawValue }
    }

    /// Converts a signed 16-bit PCM sample to Float32 with smooth `tanh` soft-limiting gain boost.
    /// Preserves zero crossing, strict antisymmetry, and `(-1.0, 1.0)` headroom without harsh digital clipping.
    @inline(__always)
    static func boostedFloatSample(fromLittleEndianInt16 sample: Int16, gain: Float = playbackGain) -> Float {
        let normalized = Float(Int16(littleEndian: sample)) * (1.0 / 32768.0)
        return tanhf(normalized * gain)
    }
}

private final class OneShotPCMInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

/// Foreground pre-warmed 24 kHz full-duplex voice engine for iPhone.
/// - Manages AVAudioSession (.playAndRecord, .videoChat hardware AEC + explicit loudspeaker routing) & AVAudioEngine strictly on a dedicated serial queue.
/// - Never touches AVAudioSession or AVAudioEngine synchronously on @MainActor.
/// - Uses an atomic capture gate so standby transmits zero silence packets, while press-to-talk opens immediately (<30 ms).
final class VoiceEngine: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "local.homejarvis.phone.voiceEngine", qos: .userInteractive)
    private let lock = NSLock()

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private let captureFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false)!

    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private var playerAttached = false
    private var warmed = false
    private var configuring = false
    private var foreground = false

    // Only the player node and its counters share this fence. Never wait
    // behind the audioQueue backlog to silence an already scheduled stream.
    private let playback = PlaybackGeneration()
    private var playerActive = false
    private var pendingPlaybackBuffers = 0
    private var serverAudioDone = false

    // Capture gate & callback state protected by `lock`
    private var capturing = false
    private var muted = false
    private var speaking = false
    private var residualPCM = Data()
    private var lastLevelDispatch: ContinuousClock.Instant = .now - .seconds(1)

    // Callbacks
    private var audioChunkHandler: (@Sendable (Data) -> Void)?
    private var levelHandler: (@MainActor @Sendable (Float) -> Void)?
    private var speakingHandler: (@MainActor @Sendable (Bool) -> Void)?

    private var observers = [NSObjectProtocol]()

    init() {
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                self?.handleInterruption(note)
            }
        )
        observers.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
                self?.handleRouteChange(note)
            }
        )
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }

    func setCallbacks(
        onAudioChunk: @escaping @Sendable (Data) -> Void,
        onLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onSpeakingChanged: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        lock.withLock {
            self.audioChunkHandler = onAudioChunk
            self.levelHandler = onLevel
            self.speakingHandler = onSpeakingChanged
        }
    }

    func setMuted(_ isMuted: Bool) {
        lock.withLock { muted = isMuted }
        if isMuted { interruptPlayback() }
    }

    /// Pre-warms AVAudioSession + AVAudioEngine on `audioQueue` when the app enters foreground.
    func warmUp() {
        lock.withLock { foreground = true }
        guard AVAudioApplication.shared.recordPermission == .granted else { return }
        audioQueue.async { [weak self] in
            self?.configureAndStartOnAudioQueue(rebuildTap: false)
        }
    }

    /// Releases hardware session and audio engine when entering background.
    func coolDown() {
        lock.withLock {
            foreground = false
            capturing = false
            residualPCM.removeAll(keepingCapacity: false)
        }
        interruptPlayback()
        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.tapInstalled {
                self.engine.inputNode.removeTap(onBus: 0)
                self.tapInstalled = false
            }
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.converter = nil
            self.warmed = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// The press handler has already interrupted playback before opening this gate.
    func startCapture() {
        let needStart = lock.withLock {
            self.residualPCM.removeAll(keepingCapacity: true)
            self.capturing = true
            return !self.warmed
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.converter?.reset()
            if needStart || !self.engine.isRunning {
                self.configureAndStartOnAudioQueue(rebuildTap: false)
            } else {
                self.reassertSpeakerRouteIfNeededOnAudioQueue()
            }
        }
    }

    /// Closes the capture gate and optionally flushes remaining PCM bytes before commit.
    func stopCapture(flush: Bool) {
        let (tail, handler) = lock.withLock { () -> (Data, (@Sendable (Data) -> Void)?) in
            self.capturing = false
            let data = flush ? self.residualPCM : Data()
            self.residualPCM.removeAll(keepingCapacity: true)
            return (data, self.audioChunkHandler)
        }
        if flush, tail.count >= 2 {
            let evenCount = tail.count - (tail.count % 2)
            handler?(tail.prefix(evenCount))
        }
        notifyLevel(0, force: true)
    }

    /// Immediately stops local playback and discards queued buffers (zero network wait).
    func interruptPlayback() {
        playback.interrupt {
            pendingPlaybackBuffers = 0
            serverAudioDone = false
            if playerActive {
                playerNode.stop()
                playerNode.reset()
                playerActive = false
            }
            notifySpeaking(false)
            notifyLevel(0, force: true)
        }
    }

    /// Marks that the server finished sending downlink audio for the current turn.
    func markPlaybackStreamDone() {
        playback.withCurrent { _ in
            serverAudioDone = true
            if pendingPlaybackBuffers == 0 {
                notifySpeaking(false)
                notifyLevel(0, force: true)
            }
        }
    }

    /// Schedules a 24 kHz mono Int16 PCM downlink chunk onto AVAudioPlayerNode with soft-clipped gain boost.
    func enqueuePlayback(_ pcm: Data) {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else { return }
        let reserved = playback.withCurrent { epoch -> UInt64? in
            guard lock.withLock({ !muted && !capturing }) else { return nil }
            serverAudioDone = false
            pendingPlaybackBuffers += 1
            notifySpeaking(true)
            return epoch
        }
        guard let epoch = reserved else { return }

        audioQueue.async { [weak self] in
            guard let self, self.playback.current == epoch else { return }

            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.outputFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let dst = buffer.floatChannelData?[0] else {
                self.decrementPending(epoch: epoch)
                return
            }
            buffer.frameLength = AVAudioFrameCount(sampleCount)

            var sumSquares: Float = 0
            pcm.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    let y = PhoneAudioRoutePolicy.boostedFloatSample(fromLittleEndianInt16: src[i])
                    dst[i] = y
                    sumSquares += y * y
                }
            }
            let rms = sqrt(sumSquares / Float(sampleCount))
            if !self.warmed || !self.engine.isRunning {
                self.configureAndStartOnAudioQueue(rebuildTap: false)
            } else {
                self.reassertSpeakerRouteIfNeededOnAudioQueue()
            }
            guard self.playerAttached, self.engine.isRunning else {
                self.decrementPending(epoch: epoch)
                return
            }
            // Conversion and hardware setup may have overlapped an interrupt.
            self.playback.ifCurrent(epoch) {
                self.playerNode.volume = 1.0
                self.notifyLevel(min(1.0, rms * 3.8), force: false)
                if !self.playerNode.isPlaying { self.playerNode.play() }
                self.playerActive = true
                self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    // stop() can fire completions synchronously. Never re-enter the fence from one.
                    self?.audioQueue.async { [weak self] in self?.decrementPending(epoch: epoch) }
                }
            }
        }
    }

    private func decrementPending(epoch: UInt64) {
        playback.ifCurrent(epoch) {
            pendingPlaybackBuffers -= 1
            if pendingPlaybackBuffers == 0 && serverAudioDone {
                notifySpeaking(false)
                notifyLevel(0, force: true)
            }
        }
    }

    // MARK: - Audio Queue Internals & Speaker Route Guard

    /// Deterministic speaker guard: forces `.speaker` whenever no external headphone/Bluetooth output is connected,
    /// and clears the override (`.none`) when an external output is present.
    private func enforceSpeakerRouteOnAudioQueue(session: AVAudioSession, forceWhenInternal: Bool) {
        let outputPorts = session.currentRoute.outputs.map(\.portType)
        if PhoneAudioRoutePolicy.shouldForceSpeaker(outputPorts: outputPorts) {
            if forceWhenInternal || PhoneAudioRoutePolicy.needsSpeakerReassertion(outputPorts: outputPorts) {
                try? session.overrideOutputAudioPort(.speaker)
            }
        } else if forceWhenInternal {
            try? session.overrideOutputAudioPort(.none)
        }
    }

    private func reassertSpeakerRouteIfNeededOnAudioQueue() {
        let session = AVAudioSession.sharedInstance()
        let outputPorts = session.currentRoute.outputs.map(\.portType)
        if PhoneAudioRoutePolicy.needsSpeakerReassertion(outputPorts: outputPorts) {
            try? session.overrideOutputAudioPort(.speaker)
        }
    }

    private func configureAndStartOnAudioQueue(rebuildTap: Bool) {
        if !rebuildTap, warmed, engine.isRunning {
            reassertSpeakerRouteIfNeededOnAudioQueue()
            return
        }
        lock.withLock { configuring = true }
        defer { lock.withLock { configuring = false } }

        let session = AVAudioSession.sharedInstance()
        do {
            // `.videoChat` keeps hardware AEC for barge-in while driving the full-power loudspeaker path
            // (avoiding `.voiceChat`'s earpiece fallback and 6-10 dB voice-call attenuation).
            try session.setCategory(
                .playAndRecord,
                mode: .videoChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
            )
            try? session.setPreferredSampleRate(24000)
            try? session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            enforceSpeakerRouteOnAudioQueue(session: session, forceWhenInternal: true)

            if !playerAttached {
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: outputFormat)
                playerAttached = true
            }
            playerNode.volume = 1.0
            engine.mainMixerNode.outputVolume = 1.0

            if rebuildTap, tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
                converter = nil
            }

            let input = engine.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            if hwFormat.sampleRate > 0, hwFormat.channelCount > 0, !tapInstalled {
                converter = AVAudioConverter(from: hwFormat, to: captureFormat)
                input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                    self?.processInputBuffer(buffer)
                }
                tapInstalled = true
            }

            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            // Re-verify speaker route after engine start in case Core Audio settled on `.builtInReceiver`.
            reassertSpeakerRouteIfNeededOnAudioQueue()
            lock.withLock { self.warmed = true }
        } catch {
            lock.withLock { self.warmed = false }
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer) {
        // Fast standby gate: discard immediately with zero work when not capturing.
        let (active, handler) = lock.withLock { (capturing, audioChunkHandler) }
        guard active, let handler, let conv = converter else { return }

        let ratio = captureFormat.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(max(512, Int(ceil(Double(buffer.frameLength) * ratio)) + 64))
        guard let out = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: capacity) else { return }

        let inputState = OneShotPCMInput(buffer: buffer)
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, outStatus in
            if let next = inputState.take() {
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        guard status != .error, err == nil, out.frameLength > 0,
              let ptr = out.int16ChannelData?[0] else { return }

        let count = Int(out.frameLength)
        var sumSquares: Float = 0
        let scale: Float = 1.0 / 32768.0
        for i in 0..<count {
            let f = Float(ptr[i]) * scale
            sumSquares += f * f
        }
        let rms = sqrt(sumSquares / Float(count))
        notifyLevel(min(1.0, rms * 5.0), force: false)

        let bytes = Data(bytes: ptr, count: count * 2)

        // Emit 20-40 ms chunks (960-1920 bytes @ 24kHz Int16 mono) directly to PersistentClient.
        let chunksToSend: [Data] = lock.withLock {
            guard self.capturing else { return [] }
            self.residualPCM.append(bytes)
            var slices = [Data]()
            let targetChunk = 1920 // 40 ms
            let minChunk = 960     // 20 ms
            while self.residualPCM.count >= targetChunk {
                slices.append(self.residualPCM.prefix(targetChunk))
                self.residualPCM.removeFirst(targetChunk)
            }
            if slices.isEmpty, self.residualPCM.count >= minChunk {
                let even = self.residualPCM.count - (self.residualPCM.count % 2)
                slices.append(self.residualPCM.prefix(even))
                self.residualPCM.removeFirst(even)
            }
            return slices
        }

        for chunk in chunksToSend {
            handler(chunk)
        }
    }

    private func notifyLevel(_ value: Float, force: Bool) {
        let handler = lock.withLock { () -> (@MainActor @Sendable (Float) -> Void)? in
            let now = ContinuousClock.now
            if !force && lastLevelDispatch.duration(to: now) < .milliseconds(55) {
                return nil
            }
            lastLevelDispatch = now
            return levelHandler
        }
        guard let handler else { return }
        Task { @MainActor in handler(value) }
    }

    private func notifySpeaking(_ isSpeaking: Bool) {
        let handler = lock.withLock { () -> (@MainActor @Sendable (Bool) -> Void)? in
            guard self.speaking != isSpeaking else { return nil }
            self.speaking = isSpeaking
            return speakingHandler
        }
        guard let handler else { return }
        Task { @MainActor [weak self] in
            guard let self, self.lock.withLock({ self.speaking == isSpeaking }) else { return }
            handler(isSpeaking)
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            stopCapture(flush: false)
            interruptPlayback()
            audioQueue.async { [weak self] in
                self?.engine.stop()
                self?.lock.withLock { self?.warmed = false }
            }
        case .ended:
            let shouldResume = lock.withLock { foreground }
            if shouldResume {
                audioQueue.async { [weak self] in
                    self?.configureAndStartOnAudioQueue(rebuildTap: true)
                }
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        let isForegroundAndIdle = lock.withLock { foreground && !configuring }
        guard isForegroundAndIdle else { return }

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable:
            // Hardware attached or detached: rebuild tap and re-apply deterministic speaker/headphone guard.
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.interruptPlayback()
                if self.engine.isRunning { self.engine.stop() }
                self.configureAndStartOnAudioQueue(rebuildTap: true)
            }
        case .categoryChange, .override, .routeConfigurationChange, .wakeFromSleep, .noSuitableRouteForCategory:
            // Guard against silent iOS drift back to `.builtInReceiver` without tearing down the engine
            // and without looping when already on `.builtInSpeaker` or external headphones.
            audioQueue.async { [weak self] in
                self?.reassertSpeakerRouteIfNeededOnAudioQueue()
            }
        default:
            break
        }
    }
}
