import AVFoundation
import Foundation

/// Foreground pre-warmed 24 kHz full-duplex voice engine for iPhone.
/// - Manages AVAudioSession (.playAndRecord, .voiceChat hardware AEC) & AVAudioEngine strictly on a dedicated serial queue.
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

    // Gate & playback state protected by `lock`
    private var capturing = false
    private var muted = false
    private var pendingPlaybackBuffers = 0
    private var playbackEpoch: UInt64 = 0
    private var speaking = false
    private var serverAudioDone = false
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
        let shouldStop = lock.withLock { () -> Bool in
            self.muted = isMuted
            return isMuted && self.speaking
        }
        if shouldStop {
            interruptPlayback()
        }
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
            playbackEpoch &+= 1
            pendingPlaybackBuffers = 0
            serverAudioDone = false
        }
        notifySpeaking(false)
        notifyLevel(0, force: true)
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.playerNode.stop()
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

    /// Opens the capture gate atomically (<1 ms) and immediately interrupts any ongoing playback.
    func startCapture() {
        let (needInterrupt, needStart) = lock.withLock { () -> (Bool, Bool) in
            let wasPlaying = self.speaking || self.pendingPlaybackBuffers > 0
            self.residualPCM.removeAll(keepingCapacity: true)
            self.capturing = true
            return (wasPlaying, !self.warmed)
        }
        if needInterrupt {
            interruptPlayback()
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.converter?.reset()
            if needStart || !self.engine.isRunning {
                self.configureAndStartOnAudioQueue(rebuildTap: false)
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
        lock.withLock {
            playbackEpoch &+= 1
            pendingPlaybackBuffers = 0
            serverAudioDone = false
        }
        notifySpeaking(false)
        notifyLevel(0, force: true)
        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.playerAttached {
                self.playerNode.stop()
                self.playerNode.reset()
            }
        }
    }

    /// Marks that the server finished sending downlink audio for the current turn.
    func markPlaybackStreamDone() {
        let finishedNow = lock.withLock { () -> Bool in
            serverAudioDone = true
            return pendingPlaybackBuffers == 0
        }
        if finishedNow {
            notifySpeaking(false)
            notifyLevel(0, force: true)
        }
    }

    /// Schedules a 24 kHz mono Int16 PCM downlink chunk onto AVAudioPlayerNode.
    func enqueuePlayback(_ pcm: Data) {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else { return }
        let (isMuted, isCapturing, epoch) = lock.withLock { (muted, capturing, playbackEpoch) }
        guard !isMuted, !isCapturing else { return }

        lock.withLock {
            guard self.playbackEpoch == epoch else { return }
            self.serverAudioDone = false
            self.pendingPlaybackBuffers += 1
        }
        notifySpeaking(true)

        audioQueue.async { [weak self] in
            guard let self else { return }
            let stillValid = self.lock.withLock { self.playbackEpoch == epoch && !self.muted && !self.capturing }
            guard stillValid else {
                self.decrementPending(epoch: epoch)
                return
            }

            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.outputFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let dst = buffer.floatChannelData?[0] else {
                self.decrementPending(epoch: epoch)
                return
            }
            buffer.frameLength = AVAudioFrameCount(sampleCount)

            var sumSquares: Float = 0
            pcm.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<sampleCount {
                    let f = Float(Int16(littleEndian: src[i])) * scale
                    dst[i] = f
                    sumSquares += f * f
                }
            }
            let rms = sqrt(sumSquares / Float(sampleCount))
            self.notifyLevel(min(1.0, rms * 4.2), force: false)

            if !self.warmed || !self.engine.isRunning {
                self.configureAndStartOnAudioQueue(rebuildTap: false)
            }
            guard self.playerAttached, self.engine.isRunning else {
                self.decrementPending(epoch: epoch)
                return
            }
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.decrementPending(epoch: epoch)
            }
        }
    }

    private func decrementPending(epoch: UInt64) {
        let done = lock.withLock { () -> Bool in
            guard self.playbackEpoch == epoch else { return false }
            self.pendingPlaybackBuffers = max(0, self.pendingPlaybackBuffers - 1)
            return self.pendingPlaybackBuffers == 0 && self.serverAudioDone
        }
        if done {
            notifySpeaking(false)
            notifyLevel(0, force: true)
        }
    }

    // MARK: - Audio Queue Internals

    private func configureAndStartOnAudioQueue(rebuildTap: Bool) {
        if !rebuildTap, warmed, engine.isRunning { return }
        lock.withLock { configuring = true }
        defer { lock.withLock { configuring = false } }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            try? session.setPreferredSampleRate(24000)
            try? session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)

            if !playerAttached {
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: outputFormat)
                playerAttached = true
            }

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

        var consumed = false
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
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
        Task { @MainActor in handler(isSpeaking) }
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
        // Only rebuild on actual hardware attach/detach. Ignore .override/.categoryChange which our own setCategory triggers.
        guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
        let shouldRebuild = lock.withLock { foreground && !configuring }
        guard shouldRebuild else { return }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.playerNode.stop()
            if self.engine.isRunning { self.engine.stop() }
            self.configureAndStartOnAudioQueue(rebuildTap: true)
        }
    }
}
