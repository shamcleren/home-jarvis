import AVFoundation
import Foundation
import JarvisCore
import JarvisLink
import OSLog

/// Native Apple system TTS fallback that synthesizes text into 24 kHz mono signed 16-bit LE PCM chunks
/// using `AVSpeechSynthesizer.write(_:toBufferCallback:)` without playing locally on the Mac speakers.
struct AppleSystemTTSProvider: LocalTTSProvider, Sendable {
    let language: String
    let rate: Float

    init(language: String = "zh-CN", rate: Float = AVSpeechUtteranceDefaultSpeechRate) {
        self.language = language
        self.rate = rate
    }

    var ttsCacheNamespace: String {
        LocalTTSAudioCache.makeNamespace(
            endpoint: "apple://system",
            model: "avspeech",
            voice: language,
            speed: Double(rate)
        )
    }

    /// AVFoundation holds its delegate weakly. The stream retains this bridge
    /// until termination; the writer and timer must not retain it in turn.
    final class SynthesisState: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let queue = DispatchQueue(label: "local.homejarvis.apple-tts")
        private let synthesizer: AVSpeechSynthesizer
        private let timer: DispatchSourceTimer
        private let idleTimeout: DispatchTimeInterval
        private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
        private var residual = Data()
        private var receivedPCM = false
        private var draining = false

        init(_ synthesizer: AVSpeechSynthesizer, continuation: AsyncThrowingStream<Data, Error>.Continuation,
             idleTimeout: DispatchTimeInterval = .seconds(15)) {
            self.synthesizer = synthesizer
            self.continuation = continuation
            self.idleTimeout = idleTimeout
            timer = DispatchSource.makeTimerSource(queue: queue)
            super.init()
            synthesizer.delegate = self
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.finish(self.draining ? nil : Problem.message("Apple 系统语音合成超时"))
            }
            timer.schedule(deadline: .now() + idleTimeout)
            timer.activate()
            continuation.onTermination = { [self] _ in
                // finish() can invoke this inline, and stopSpeaking may itself
                // invoke callbacks. Never synchronously re-enter the PCM queue.
                queue.async { [self] in
                    self.continuation = nil
                    timer.cancel()
                    DispatchQueue.main.async { [self] in
                        self.synthesizer.delegate = nil
                        self.synthesizer.stopSpeaking(at: .immediate)
                    }
                }
            }
        }

        func receive(_ buffer: AVAudioBuffer) {
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            // Consume the borrowed buffer before returning. Conversion, yield
            // and finish all share this queue, including an in-flight tail.
            queue.sync {
                guard let continuation else { return }
                if pcm.frameLength == 0 { finish(); return }
                guard let data = AppleSystemTTSProvider.convertToPCM24kMonoInt16(pcm), !data.isEmpty else { return }
                receivedPCM = true
                residual.append(data)
                let target = LocalAudioCodec.defaultTTSFrameBytes
                if (LocalAudioCodec.minimumTTSFrameBytes..<target).contains(residual.count) {
                    continuation.yield(Data(residual))
                    residual = Data()
                }
                while residual.count >= target {
                    continuation.yield(Data(residual.prefix(target)))
                    residual.removeFirst(target)
                }
                armTimer()
            }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            queue.async { [self] in
                guard continuation != nil, !draining else { return }
                draining = true
                armTimer()
            }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            queue.async { [self] in finish(CancellationError()) }
        }

        private func armTimer() {
            // Siri voices can omit the zero frame. Allow two 40 ms frames
            // of quiet after didFinish, extending the drain on late PCM.
            timer.schedule(deadline: .now() + (draining ? .milliseconds(80) : idleTimeout))
        }

        private func finish(_ error: Error? = nil) {
            guard let continuation else { return }
            self.continuation = nil
            timer.cancel()
            if let error {
                continuation.finish(throwing: error)
            } else if !receivedPCM {
                continuation.finish(throwing: Problem.message("Apple 系统语音未生成有效音频数据"))
            } else {
                if !residual.isEmpty { continuation.yield(Data(residual)) }
                continuation.finish()
            }
        }
    }

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continuation.finish(throwing: Problem.message("待播报文本为空"))
                return
            }
            let synthesizer = AVSpeechSynthesizer()
            let state = SynthesisState(synthesizer, continuation: continuation)
            let utterance = AVSpeechUtterance(string: trimmed)
            utterance.voice = Self.preferredVoice(for: language)
            utterance.rate = rate
            synthesizer.write(utterance) { [weak state] buffer in state?.receive(buffer) }
        }
    }

    func probe() async throws -> String {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        var totalBytes = 0
        for try await chunk in synthesize(OpenAICompatibleTTS.probePhrase) {
            try Task.checkCancellation()
            totalBytes += chunk.count
        }
        guard totalBytes >= 2 else {
            throw Problem.message("Apple 系统语音未生成有效音频数据")
        }
        let elapsed = start.duration(to: .now).components
        let ms = max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        return "Apple 系统语音测试通过 · \(ms) ms · \(totalBytes) 字节"
    }

    private static func preferredVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(language.lowercased().prefix(2))
        }
        if let enhanced = voices.first(where: { $0.language.lowercased() == language.lowercased() && $0.quality == .enhanced }) {
            return enhanced
        }
        return AVSpeechSynthesisVoice(language: language) ?? voices.first
    }

    static func convertToPCM24kMonoInt16(_ buffer: AVAudioPCMBuffer) -> Data? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }
        let format = buffer.format
        let channels = max(1, Int(format.channelCount))
        let sourceRate = max(8_000, Int(format.sampleRate.rounded()))

        var mono = Data()
        mono.reserveCapacity(frameCount * 2)

        func appendInt16(_ sample: Int16) {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { mono.append(contentsOf: $0) }
        }

        switch format.commonFormat {
        case .pcmFormatFloat32:
            if format.isInterleaved {
                let raw = buffer.audioBufferList.pointee.mBuffers
                guard let mData = raw.mData else { return nil }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for frame in 0..<frameCount {
                    var sum: Float = 0
                    for ch in 0..<channels {
                        sum += ptr[frame * channels + ch]
                    }
                    let avg = max(-1.0, min(1.0, sum / Float(channels)))
                    appendInt16(Int16((avg * 32767.0).rounded()))
                }
            } else if let channelData = buffer.floatChannelData {
                for frame in 0..<frameCount {
                    var sum: Float = 0
                    for ch in 0..<channels {
                        sum += channelData[ch][frame]
                    }
                    let avg = max(-1.0, min(1.0, sum / Float(channels)))
                    appendInt16(Int16((avg * 32767.0).rounded()))
                }
            } else {
                return nil
            }

        case .pcmFormatInt16:
            if format.isInterleaved {
                let raw = buffer.audioBufferList.pointee.mBuffers
                guard let mData = raw.mData else { return nil }
                let ptr = mData.assumingMemoryBound(to: Int16.self)
                for frame in 0..<frameCount {
                    var sum: Int32 = 0
                    for ch in 0..<channels {
                        sum += Int32(ptr[frame * channels + ch])
                    }
                    appendInt16(Int16(sum / Int32(channels)))
                }
            } else if let channelData = buffer.int16ChannelData {
                for frame in 0..<frameCount {
                    var sum: Int32 = 0
                    for ch in 0..<channels {
                        sum += Int32(channelData[ch][frame])
                    }
                    appendInt16(Int16(sum / Int32(channels)))
                }
            } else {
                return nil
            }

        case .pcmFormatInt32:
            if format.isInterleaved {
                let raw = buffer.audioBufferList.pointee.mBuffers
                guard let mData = raw.mData else { return nil }
                let ptr = mData.assumingMemoryBound(to: Int32.self)
                for frame in 0..<frameCount {
                    var sum: Int64 = 0
                    for ch in 0..<channels {
                        sum += Int64(ptr[frame * channels + ch] >> 16)
                    }
                    let avg = max(Int64(Int16.min), min(Int64(Int16.max), sum / Int64(channels)))
                    appendInt16(Int16(avg))
                }
            } else if let channelData = buffer.int32ChannelData {
                for frame in 0..<frameCount {
                    var sum: Int64 = 0
                    for ch in 0..<channels {
                        sum += Int64(channelData[ch][frame] >> 16)
                    }
                    let avg = max(Int64(Int16.min), min(Int64(Int16.max), sum / Int64(channels)))
                    appendInt16(Int16(avg))
                }
            } else {
                return nil
            }

        default:
            return nil
        }

        return LocalAudioCodec.resampleInt16Mono(mono, fromRate: sourceRate, toRate: LocalAudioCodec.ttsSampleRate)
    }
}

/// Bridges persistent iPhone 24 kHz push-to-talk audio frames (`startTalk` -> `audioUp` -> `commitTalk` / `cancelTalk` / `interrupt`)
/// through local / OpenAI-compatible ASR -> unified `Controller` planning/execution -> streaming 24 kHz `audioDown` TTS.
///
/// Enforces:
/// - Live `DataPolicy` outbound gates before EVERY ASR / TTS network call (never silently falls back to cloud).
/// - Strict turn-generation / barge-in isolation: `cancelTalk`, `interrupt`, and new `startTalk` advance the turn token
///   immediately on `@MainActor`, cancelling active tasks and dropping 100% of stale `audioDown` / transcript frames.
@MainActor
final class LocalVoicePipeline {
    private enum Phase {
        case idle
        case recording
        case processing
    }

    /// Maximum inbound audio buffer: 30 s @ 24 kHz mono Int16 LE (48,000 bytes/s).
    static let maxInboundPCM24kBytes = 30 * 48_000

    /// Detects test runner execution so background prewarm network calls stay opt-in / mock-controlled in unit tests
    /// while remaining enabled automatically in the real macOS app.
    nonisolated static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["SWIFT_TESTING_ENABLED"] != nil {
            return true
        }
        if ProcessInfo.processInfo.arguments.contains(where: {
            $0.contains("swiftpm-testing-helper") || $0.contains("xctest")
        }) {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    private static let latencyLogger = Logger(subsystem: "local.homejarvis", category: "voice-latency")

    struct TurnMetrics: Equatable, Sendable {
        let path: String
        let asrMs: Int
        let planMs: Int
        let llmTTFTMs: Int
        let firstAudioMs: Int
        let ttsTTFBMs: Int
        let ttsTotalMs: Int
        let e2eMs: Int
        let canceled: Bool
        let ackSpoken: Bool
        let ttsCacheHit: Bool

        init(
            path: String,
            asrMs: Int,
            planMs: Int,
            llmTTFTMs: Int,
            firstAudioMs: Int,
            ttsTTFBMs: Int,
            ttsTotalMs: Int,
            e2eMs: Int,
            canceled: Bool,
            ackSpoken: Bool = false,
            ttsCacheHit: Bool = false
        ) {
            self.path = path
            self.asrMs = asrMs
            self.planMs = planMs
            self.llmTTFTMs = llmTTFTMs
            self.firstAudioMs = firstAudioMs
            self.ttsTTFBMs = ttsTTFBMs
            self.ttsTotalMs = ttsTotalMs
            self.e2eMs = e2eMs
            self.canceled = canceled
            self.ackSpoken = ackSpoken
            self.ttsCacheHit = ttsCacheHit
        }
    }

    private(set) var lastTurnMetrics: TurnMetrics?
    let ackPolicy = AckFirstVoicePolicy()
    let ttsCache: LocalTTSAudioCache
    var ackDelayMs: Int = AckFirstVoicePolicy.defaultDelayMs
    /// Controls automatic background prewarming (Ack TTS pre-synthesis + Whisper startTalk anti-swap prewarm).
    /// Defaults to `true` in production and `false` under unit tests unless explicitly enabled by the test.
    var autoBackgroundPrewarmEnabled: Bool = !LocalVoicePipeline.isRunningTests
    var asrPrewarmDebounceSeconds: TimeInterval = 90

    private weak var controller: Controller?

    private(set) var asrMode: LocalSpeechSettings.ASRMode = .appleOnDevice
    private(set) var ttsMode: LocalSpeechSettings.TTSMode = .appleSystem
    private var externalASR: (any LocalASRProvider)?
    private var externalTTS: (any LocalTTSProvider)?
    private var asrEndpoint: SpeechServiceEndpoint?
    private var ttsEndpoint: SpeechServiceEndpoint?
    private var asrConfigError: String?
    private var ttsConfigError: String?
    private var appleTTS: any LocalTTSProvider

    // Active turn & barge-in state
    private var phase: Phase = .idle
    private var turnGeneration: UInt64 = 0
    private(set) var activeTurnID: UUID?
    private var activeLink: RealtimeLink?
    private var pcm24kBuffer = Data()
    private var activeTask: Task<Void, Never>?
    private var activeAckTask: Task<Void, Never>?
    private var activeTTSTask: Task<Void, Error>?
    private var activeClauseContinuation: AsyncStream<String>.Continuation?

    // Background prewarm tasks (strictly non-blocking, DataPolicy-gated, debounced)
    private var ackPrewarmTask: Task<Void, Never>?
    private var asrPrewarmTask: Task<Void, Never>?
    private var lastASRActiveAt: ContinuousClock.Instant?

    // Streaming Apple on-device Mandarin ASR state
    private var appleASRContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var appleASRTask: Task<Utterance, Error>?

    // isReady also accepts configuration errors so the phone can receive an explanation.
    // Describe the selected providers separately without probing either service.
    enum Source {
        case apple, loopback, lan, external, unconfigured

        static func service(_ endpoint: SpeechServiceEndpoint?) -> Self {
            if endpoint?.isLoopback == true { return .loopback }
            if endpoint?.isLAN == true { return .lan }
            return .external
        }
    }

    var asrSource: Source {
        if asrMode == .appleOnDevice { return .apple }
        return externalASR == nil ? .unconfigured : .service(asrEndpoint)
    }

    var ttsSource: Source {
        if ttsMode == .appleSystem { return .apple }
        return externalTTS == nil ? .unconfigured : .service(ttsEndpoint)
    }

    var configuredASREndpoint: SpeechServiceEndpoint? { asrEndpoint }
    var configuredTTSEndpoint: SpeechServiceEndpoint? { ttsEndpoint }

    var isReady: Bool {
        let asrReady = asrMode == .appleOnDevice || externalASR != nil || asrConfigError != nil
        let ttsReady = ttsMode == .appleSystem || externalTTS != nil || ttsConfigError != nil
        return asrReady && ttsReady
    }

    var isActive: Bool {
        phase != .idle || activeTurnID != nil || activeTask != nil
    }

    var isSpeechHealthy: Bool {
        asrConfigError == nil && ttsConfigError == nil
    }

    init(
        controller: Controller,
        appleTTS: any LocalTTSProvider = AppleSystemTTSProvider(),
        ttsCache: LocalTTSAudioCache = LocalTTSAudioCache()
    ) {
        self.controller = controller
        self.appleTTS = appleTTS
        self.ttsCache = ttsCache
    }

    func configure(
        asrMode: LocalSpeechSettings.ASRMode,
        externalASR: (any LocalASRProvider)?,
        asrEndpoint: SpeechServiceEndpoint? = nil,
        asrError: String? = nil,
        ttsMode: LocalSpeechSettings.TTSMode,
        externalTTS: (any LocalTTSProvider)?,
        ttsEndpoint: SpeechServiceEndpoint? = nil,
        ttsError: String? = nil
    ) {
        self.asrMode = asrMode
        self.externalASR = externalASR
        self.asrEndpoint = asrEndpoint ?? (externalASR as? OpenAICompatibleASR)?.endpoint
        self.asrConfigError = asrError
        self.ttsMode = ttsMode
        self.externalTTS = externalTTS
        self.ttsEndpoint = ttsEndpoint ?? (externalTTS as? OpenAICompatibleTTS)?.endpoint
        self.ttsConfigError = ttsError

        if autoBackgroundPrewarmEnabled, ttsMode == .externalOpenAICompatible, externalTTS != nil, ttsError == nil {
            scheduleAckPrewarmIfNeeded()
        }
    }

    func setAppleTTSFallback(_ provider: any LocalTTSProvider) {
        self.appleTTS = provider
    }

    /// Invoked when an iPhone connects over the persistent local voice link.
    func onPhoneConnected() {
        guard autoBackgroundPrewarmEnabled else { return }
        if ttsMode == .externalOpenAICompatible, externalTTS != nil, ttsConfigError == nil {
            scheduleAckPrewarmIfNeeded()
        }
    }

    /// Returns the stable cache namespace isolating 24 kHz PCM by endpoint, model, voice, and speed.
    func cacheNamespace(for provider: any LocalTTSProvider) -> String {
        if let openAI = provider as? OpenAICompatibleTTS {
            return openAI.ttsCacheNamespace
        }
        if ttsMode == .externalOpenAICompatible, let ep = ttsEndpoint {
            return "\(ep.baseURL.absoluteString)|\(provider.ttsCacheNamespace)"
        }
        return provider.ttsCacheNamespace
    }

    /// Schedules background serial pre-synthesis of the 3–4 core Ack-First phrases into `ttsCache`.
    func scheduleAckPrewarmIfNeeded() {
        guard ackPrewarmTask == nil else { return }
        ackPrewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.ackPrewarmTask = nil }
            await self.prewarmAckPhrases()
        }
    }

    /// Serially synthesizes the core Ack-First short phrases into `ttsCache` while strictly obeying `DataPolicy`.
    /// Silently skips any phrase already cached or if a real voice turn becomes active.
    @discardableResult
    func prewarmAckPhrases(phrases: [String] = AckFirstVoicePolicy.corePrewarmPhrases) async -> Int {
        guard let controller else { return 0 }
        let ttsProvider: any LocalTTSProvider
        do {
            ttsProvider = try resolveAndValidateTTS(controller: controller)
        } catch {
            return 0
        }
        let namespace = cacheNamespace(for: ttsProvider)
        var newlyCached = 0
        for phrase in phrases {
            guard !Task.isCancelled, !isActive else { break }
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ttsCache.canCache(text: trimmed), !ttsCache.contains(namespace: namespace, text: trimmed) else {
                continue
            }
            var pcm = Data()
            do {
                for try await chunk in ttsProvider.synthesize(trimmed) {
                    if Task.isCancelled || isActive { break }
                    guard !chunk.isEmpty else { continue }
                    if pcm.count + chunk.count > ttsCache.maxTotalBytes {
                        pcm.removeAll()
                        break
                    }
                    pcm.append(chunk)
                }
            } catch {
                // Best-effort prewarm: never surface errors or retry aggressively.
                break
            }
            if !Task.isCancelled, !isActive, !pcm.isEmpty, pcm.count.isMultiple(of: 2) {
                ttsCache.set(namespace: namespace, text: trimmed, pcm24k: pcm)
                newlyCached += 1
            }
        }
        return newlyCached
    }

    /// Best-effort lightweight ASR prewarm triggered during `startTalk` (debounced by `asrPrewarmDebounceSeconds`)
    /// so macOS pages swapped-out whisper-server weights back into RAM while the user is speaking.
    /// Strictly enforces `DataPolicy`, hard <= 1.2s timeout, and never blocks audio capture or barge-in.
    @discardableResult
    func triggerASRPrewarmIfNeeded(force: Bool = false) -> Bool {
        guard asrMode == .externalOpenAICompatible,
              asrConfigError == nil,
              let asr = externalASR,
              let controller else {
            return false
        }
        if !force, let last = lastASRActiveAt,
           last.duration(to: .now) < .seconds(asrPrewarmDebounceSeconds) {
            return false
        }
        if let endpoint = asrEndpoint ?? (asr as? OpenAICompatibleASR)?.endpoint {
            guard (try? controller.dataPolicy.validateSpeechEndpoint(endpoint, allowLAN: controller.allowLAN)) != nil else {
                return false
            }
        }
        lastASRActiveAt = .now
        asrPrewarmTask?.cancel()
        asrPrewarmTask = Task { @MainActor [weak self] in
            await asr.prewarm(timeoutSeconds: 1.2)
            self?.asrPrewarmTask = nil
        }
        return true
    }

    private var announcementGeneration: UInt64 = 0

    func cancelAnnouncement() {
        announcementGeneration &+= 1
        controller?.wakeWordEngine.setPlaybackActive(false)
    }

    /// Synthesizes a spoken announcement (e.g., iPhone photo-ask answer or timer alert)
    /// into 24kHz PCM frames and streams them to target links, strictly enforcing `DataPolicy`
    /// and supporting clean barge-in cancellation. Returns true if at least one audio frame streamed.
    @discardableResult
    func speakAnnouncement(
        turnID: UUID,
        text: String,
        links: [RealtimeLink]
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !links.isEmpty, let controller else { return false }
        let ttsProvider: any LocalTTSProvider
        do {
            ttsProvider = try resolveAndValidateTTS(controller: controller)
        } catch {
            return false
        }

        announcementGeneration &+= 1
        let token = announcementGeneration
        var streamedAny = false
        defer {
            if streamedAny {
                controller.wakeWordEngine.setPlaybackActive(false)
            }
        }

        do {
            for segment in Self.splitTTSSentences(trimmed) {
                try Task.checkCancellation()
                guard announcementGeneration == token else { return streamedAny }
                for try await chunk in ttsProvider.synthesize(segment) {
                    try Task.checkCancellation()
                    guard announcementGeneration == token else { return streamedAny }
                    guard !chunk.isEmpty else { continue }
                    if !streamedAny {
                        streamedAny = true
                        controller.wakeWordEngine.setPlaybackActive(true)
                    }
                    for link in links {
                        link.sendAudioDown(chunk)
                    }
                }
            }
            if streamedAny, announcementGeneration == token, !Task.isCancelled {
                for link in links {
                    link.send(.assistantAudioDone(turnID: turnID))
                }
            }
            return streamedAny
        } catch {
            return streamedAny
        }
    }

    // MARK: - Persistent Link Lifecycle

    func startTalk(turnID: UUID, link: RealtimeLink, broadcast: (StreamEvent) -> Void) {
        // Strict barge-in: advance turn token and cancel any in-flight ASR/LLM/TTS turn before starting the new turn.
        announcementGeneration &+= 1
        turnGeneration &+= 1
        if isActive {
            let interruptedID = activeTurnID
            cancelActiveWork(notifyController: true, finishActiveTurnAsInterrupted: true)
            broadcast(.interrupted(turnID: interruptedID))
        }

        let token = turnGeneration
        phase = .recording
        activeTurnID = turnID
        activeLink = link
        pcm24kBuffer.removeAll(keepingCapacity: true)

        controller?.beginRealtimeTurn(id: turnID, request: "正在听…", stage: "我在听…", activity: .listening)

        if asrMode == .appleOnDevice, externalASR == nil {
            startAppleStreamingASR(turnID: turnID, token: token, link: link)
        } else if autoBackgroundPrewarmEnabled, asrMode == .externalOpenAICompatible {
            _ = triggerASRPrewarmIfNeeded()
        }
    }

    func appendAudioUp(_ pcm24k: Data, from link: RealtimeLink) {
        guard phase == .recording,
              activeTurnID != nil,
              activeLink?.id == link.id,
              !pcm24k.isEmpty else { return }

        let remaining = Self.maxInboundPCM24kBytes - pcm24kBuffer.count
        guard remaining >= 2 else { return }
        let usable = min(pcm24k.count, remaining)
        let aligned = usable - (usable % 2)
        guard aligned >= 2 else { return }

        let slice = aligned == pcm24k.count ? pcm24k : pcm24k.prefix(aligned)
        pcm24kBuffer.append(slice)

        if let continuation = appleASRContinuation {
            let pcm16k = LocalAudioCodec.resampleInt16Mono(
                slice,
                fromRate: LocalAudioCodec.ttsSampleRate,
                toRate: LocalAudioCodec.asrSampleRate
            )
            if !pcm16k.isEmpty {
                continuation.yield(pcm16k)
            }
        }
    }

    func cancelTalk(turnID: UUID, link: RealtimeLink) {
        guard activeTurnID == turnID else { return }
        turnGeneration &+= 1
        cancelActiveWork(notifyController: false, finishActiveTurnAsInterrupted: false)
        let feedback = Feedback("已取消收音", warning: true)
        controller?.finishRealtimeTurn(id: turnID, feedback: feedback, fromPhone: true)
        if let controller {
            controller.recordAuditEntry(AuditLogEntry(
                memberName: controller.memberName.isEmpty ? "默认成员" : controller.memberName,
                source: .iphone,
                route: .fastPath,
                outbound: .none,
                summary: "iPhone 语音已取消收音",
                actionsExecuted: [],
                verified: true,
                latencyMs: 0,
                canceled: true
            ))
        }
        link.send(.turnDone(turnID: turnID, feedback: feedback))
    }

    func interrupt(notifyLinks: Bool, broadcast: (StreamEvent) -> Void) {
        let hadActive = isActive
        let interruptedID = activeTurnID
        turnGeneration &+= 1
        cancelActiveWork(notifyController: true, finishActiveTurnAsInterrupted: true)
        if notifyLinks && hadActive {
            broadcast(.interrupted(turnID: interruptedID))
        }
    }

    func stopAll() {
        turnGeneration &+= 1
        ackPrewarmTask?.cancel()
        ackPrewarmTask = nil
        asrPrewarmTask?.cancel()
        asrPrewarmTask = nil
        cancelActiveWork(notifyController: false, finishActiveTurnAsInterrupted: false)
    }

    func linkDisconnected(_ linkID: ObjectIdentifier) {
        guard activeLink?.id == linkID else { return }
        turnGeneration &+= 1
        cancelActiveWork(notifyController: true, finishActiveTurnAsInterrupted: true)
    }

    private enum TurnInput {
        case audio(pcm24k: Data, appleStreamingTask: Task<Utterance, Error>?)
        case text(String, speakReply: Bool)
    }

    /// Runs a text turn (such as iPhone hands-free `.textTurn(..., speakReply: true)`) through the unified
    /// `Controller` pipeline and, when `speakReply == true`, synthesizes 24 kHz PCM `audioDown` with full
    /// 0 ms LRU PCM cache reuse and strict barge-in isolation.
    func startTextTurn(
        turnID: UUID,
        text: String,
        speakReply: Bool,
        link: RealtimeLink,
        broadcast: (StreamEvent) -> Void
    ) {
        announcementGeneration &+= 1
        turnGeneration &+= 1
        if isActive {
            let interruptedID = activeTurnID
            cancelActiveWork(notifyController: true, finishActiveTurnAsInterrupted: true)
            broadcast(.interrupted(turnID: interruptedID))
        }

        let token = turnGeneration
        phase = .processing
        activeTurnID = turnID
        activeLink = link
        pcm24kBuffer.removeAll(keepingCapacity: false)

        controller?.beginRealtimeTurn(id: turnID, request: text, stage: "我想想…", activity: .thinking)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runCommittedTurn(
                turnID: turnID,
                token: token,
                input: .text(text, speakReply: speakReply),
                link: link
            )
        }
    }

    func commitTalk(turnID: UUID, link: RealtimeLink) {
        guard phase == .recording, activeTurnID == turnID, activeLink?.id == link.id else { return }

        let token = turnGeneration
        let capturedPCM24k = pcm24kBuffer
        pcm24kBuffer.removeAll(keepingCapacity: false)
        phase = .processing

        guard capturedPCM24k.count >= 2 else {
            appleASRContinuation?.finish(throwing: CancellationError())
            appleASRContinuation = nil
            appleASRTask?.cancel()
            appleASRTask = nil
            finishTurnWithError(
                turnID: turnID,
                token: token,
                transcript: nil,
                message: "没有收到有效语音，请按住后再说话",
                link: link
            )
            return
        }

        // Signal end of audio to streaming Apple ASR if active.
        let streamingContinuation = appleASRContinuation
        // Keep the handle cancellable while runCommittedTurn awaits this unstructured task.
        let streamingTask = appleASRTask
        appleASRContinuation = nil
        streamingContinuation?.finish()

        // Spawn a dedicated turn task so RealtimeHub's incoming frame loop remains 100% responsive
        // to mid-ASR / mid-LLM / mid-TTS `.interrupt` and barge-in `.startTalk` frames.
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runCommittedTurn(
                turnID: turnID,
                token: token,
                input: .audio(pcm24k: capturedPCM24k, appleStreamingTask: streamingTask),
                link: link
            )
        }
    }

    // MARK: - Pipeline Execution

    private func runCommittedTurn(
        turnID: UUID,
        token: UInt64,
        input: TurnInput,
        link: RealtimeLink
    ) async {
        let turnStart = ContinuousClock.now
        var path = "llm"
        var asrMs = 0
        var planMs = 0
        var llmTTFTMs = -1
        var firstAudioMs = -1
        var ttsTTFBMs = -1
        var ttsTotalMs = 0
        var canceled = false
        var ackSpoken = false
        var ttsCacheHit = false
        var recognizedTranscript: String?
        var auditAnswer = ""
        var auditActions = [String]()
        var auditVerified = true

        func emitMetrics() {
            let e2eMs = Self.elapsedMs(since: turnStart)
            let metrics = TurnMetrics(
                path: path,
                asrMs: asrMs,
                planMs: planMs,
                llmTTFTMs: llmTTFTMs,
                firstAudioMs: firstAudioMs,
                ttsTTFBMs: ttsTTFBMs,
                ttsTotalMs: ttsTotalMs,
                e2eMs: e2eMs,
                canceled: canceled,
                ackSpoken: ackSpoken,
                ttsCacheHit: ttsCacheHit
            )
            lastTurnMetrics = metrics
            Self.latencyLogger.notice(
                "voice_turn path=\(metrics.path, privacy: .public) ack=\(metrics.ackSpoken) asr_ms=\(metrics.asrMs) plan_ms=\(metrics.planMs) llm_ttft_ms=\(metrics.llmTTFTMs) first_audio_ms=\(metrics.firstAudioMs) tts_ttfb_ms=\(metrics.ttsTTFBMs) tts_total_ms=\(metrics.ttsTotalMs) e2e_ms=\(metrics.e2eMs) canceled=\(metrics.canceled) tts_cache_hit=\(metrics.ttsCacheHit)"
            )
            if let controller, !controller.visionAuditRecordedThisTurn {
                let route: AuditRoute = path == "fast" ? .fastPath : controller.lastTurnRoute
                let outbound = controller.resolvedAuditOutbound(
                    route: route,
                    usedHomeAssistant: controller.lastTurnUsedHomeAssistant
                )
                let req = recognizedTranscript ?? "iPhone 语音"
                let summaryText = auditAnswer.isEmpty ? req : "\(req) → \(auditAnswer)"
                let requiresAction = recognizedTranscript.map {
                    CompatibleResponseGuard.detectActionIntent($0, bindings: controller.effectiveHomeBindings) != nil
                } ?? false
                let verified = AuditLogEntry.resolveVerified(
                    actionsExecuted: auditActions,
                    warning: !auditVerified,
                    canceled: canceled,
                    requiresActionExecution: requiresAction
                )
                controller.recordAuditEntry(AuditLogEntry(
                    memberName: controller.memberName.isEmpty ? "默认成员" : controller.memberName,
                    source: .iphone,
                    route: route,
                    outbound: outbound,
                    summary: summaryText,
                    actionsExecuted: auditActions,
                    verified: verified,
                    latencyMs: e2eMs,
                    canceled: canceled
                ))
            }
        }

        func cleanupStreamingTTS() {
            activeAckTask?.cancel()
            activeAckTask = nil
            activeClauseContinuation?.finish()
            activeClauseContinuation = nil
            activeTTSTask?.cancel()
            activeTTSTask = nil
            controller?.wakeWordEngine.setPlaybackActive(false)
        }

        func sendPCMChunk(_ chunk: Data, ttsStart: ContinuousClock.Instant) throws {
            try checkActive(token: token)
            guard !chunk.isEmpty else { return }
            if ttsTTFBMs < 0 {
                ttsTTFBMs = Self.elapsedMs(since: ttsStart)
            }
            if firstAudioMs < 0 {
                firstAudioMs = Self.elapsedMs(since: turnStart)
            }
            if chunk.count <= LocalAudioCodec.defaultTTSFrameBytes && chunk.count.isMultiple(of: 2) {
                controller?.wakeWordEngine.setPlaybackActive(true)
                link.sendAudioDown(chunk)
            } else {
                controller?.wakeWordEngine.setPlaybackActive(true)
                let slices = LocalAudioCodec.chunkPCM24k(chunk, frameBytes: LocalAudioCodec.defaultTTSFrameBytes)
                for slice in slices {
                    try checkActive(token: token)
                    link.sendAudioDown(slice)
                }
            }
        }

        func streamSegmentWithCache(
            _ segment: String,
            provider: any LocalTTSProvider,
            ttsStart: ContinuousClock.Instant
        ) async throws {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let namespace = cacheNamespace(for: provider)
            if let cachedPCM = ttsCache.get(namespace: namespace, text: trimmed) {
                ttsCacheHit = true
                let slices = LocalAudioCodec.chunkPCM24k(cachedPCM, frameBytes: LocalAudioCodec.defaultTTSFrameBytes)
                for slice in slices {
                    try sendPCMChunk(slice, ttsStart: ttsStart)
                }
                return
            }

            let shouldCache = ttsCache.canCache(text: trimmed)
            var assembled = Data()
            var exceededCap = false
            for try await chunk in provider.synthesize(trimmed) {
                try sendPCMChunk(chunk, ttsStart: ttsStart)
                if shouldCache && !exceededCap && !chunk.isEmpty {
                    if assembled.count + chunk.count <= ttsCache.maxTotalBytes {
                        assembled.append(chunk)
                    } else {
                        exceededCap = true
                        assembled.removeAll(keepingCapacity: false)
                    }
                }
            }
            try checkActive(token: token)
            if shouldCache && !exceededCap && !assembled.isEmpty && assembled.count.isMultiple(of: 2) {
                ttsCache.set(namespace: namespace, text: trimmed, pcm24k: assembled)
            }
        }

        do {
            try checkActive(token: token)
            guard let controller else { return }

            let transcript: String
            let shouldSpeakReply: Bool
            switch input {
            case .audio(let pcm24k, let appleStreamingTask):
                // Stage 1: Local ASR (24 kHz -> 16 kHz mono Int16)
                controller.recordRealtimeStatus(id: turnID, label: "正在识别语音…", activity: .listening, completed: false)
                link.send(.toolStatus(turnID: turnID, label: "正在识别语音…", activity: .listening, completed: false, observing: nil))

                let asrStart = ContinuousClock.now
                let rawTranscript = try await transcribeAudio(
                    pcm24k: pcm24k,
                    appleStreamingTask: appleStreamingTask,
                    controller: controller
                )
                asrMs = Self.elapsedMs(since: asrStart)
                try checkActive(token: token)

                let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw Problem.message("没有听清，请重说")
                }
                transcript = trimmed
                shouldSpeakReply = true
                controller.updateRealtimeUserTranscript(id: turnID, text: transcript)
                link.send(.userTranscript(turnID: turnID, text: transcript, isFinal: true))

            case .text(let rawText, let speakReply):
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw Problem.message("请输入有效指令")
                }
                transcript = trimmed
                shouldSpeakReply = speakReply
            }
            recognizedTranscript = transcript

            // Stage 2: Planning & execution through unified Controller pipeline
            // With compatible LLM streaming enabled, spoken clauses are piped directly into an ordered TTS queue
            // so the first 24 kHz PCM frame reaches iPhone while the LLM is still generating subsequent clauses.
            controller.recordRealtimeStatus(id: turnID, label: "我想想…", activity: .thinking, completed: false)
            link.send(.toolStatus(turnID: turnID, label: "我想想…", activity: .thinking, completed: false, observing: nil))

            let prefetchedTTS = shouldSpeakReply ? (try? resolveAndValidateTTS(controller: controller)) : nil
            let (clauseStream, clauseContinuation) = AsyncStream<String>.makeStream()
            activeClauseContinuation = clauseContinuation

            @MainActor final class TurnAckState {
                var streamedAnyText = false
                var streamedAnyClause = false
                var planningFinished = false
                var ackSpoken = false
            }
            let ackState = TurnAckState()
            var clauseBuffer = StreamingClauseBuffer()
            var streamingTTSStart: ContinuousClock.Instant?

            let ttsConsumerTask: Task<Void, Error>?
            if let ttsProvider = prefetchedTTS {
                let consumer = Task<Void, Error> { @MainActor [weak self] in
                    for await clause in clauseStream {
                        guard let self else { throw CancellationError() }
                        try self.checkActive(token: token)
                        if streamingTTSStart == nil {
                            streamingTTSStart = .now
                        }
                        let start = streamingTTSStart ?? .now
                        try await streamSegmentWithCache(clause, provider: ttsProvider, ttsStart: start)
                    }
                    guard let self else { throw CancellationError() }
                    try self.checkActive(token: token)
                }
                activeTTSTask = consumer
                ttsConsumerTask = consumer
            } else {
                ttsConsumerTask = nil
            }

            // Ack-First Zero-GPU-Contention Voice:
            // Skip immediate acknowledgement for 0ms fast-path turns (media/read-only status/strict home control/app open/veto)
            // or whenever the LLM responds within `ackDelayMs` (default 500 ms).
            // When triggered during a slow LLM turn, ONLY speak a cached Ack phrase from `LocalTTSAudioCache` (0ms, 0 HTTP,
            // 0 MPS GPU contention with Ollama). If uncached, skip Ack instead of competing with Ollama for GPU memory.
            let activeBindings = controller.effectiveHomeBindings
            let isLikelyFastPath: Bool = {
                if Controller.veto(transcript) { return true }
                let normalized = SpokenChineseNormalizer.normalize(transcript)
                if let fastTargets = try? HomeTargets(
                    normalized,
                    bindings: activeBindings,
                    rooms: controller.rooms,
                    catalog: controller.catalog,
                    roomAliases: controller.roomAliases
                ) {
                    if CompatibleFastPath.match(
                        normalized,
                        targets: fastTargets,
                        bindings: activeBindings,
                        rooms: controller.rooms,
                        catalog: controller.catalog,
                        roomAliases: controller.roomAliases
                    ) != nil {
                        return true
                    }
                    if CompatibleFastPath.matchStrictPreLLMHomeControl(
                        transcript,
                        targets: fastTargets,
                        bindings: activeBindings,
                        rooms: controller.rooms,
                        catalog: controller.catalog,
                        roomAliases: controller.roomAliases
                    ) != nil {
                        return true
                    }
                }
                return CompatibleFastPath.matchStrictPreLLMMacOpenApp(transcript, bindings: activeBindings) != nil
            }()

            if !isLikelyFastPath, let ttsProvider = prefetchedTTS, ackDelayMs >= 0 {
                let delayMs = ackDelayMs
                let ackCategory = AckFirstVoicePolicy.classify(transcript, bindings: activeBindings)
                let ttsNamespace = cacheNamespace(for: ttsProvider)
                activeAckTask = Task { @MainActor [weak self] in
                    if delayMs > 0 {
                        try? await Task.sleep(for: .milliseconds(delayMs))
                    }
                    guard let self,
                          self.turnGeneration == token,
                          !Task.isCancelled,
                          !ackState.streamedAnyText,
                          !ackState.planningFinished else { return }
                    guard let phrase = self.ackPolicy.nextCachedPhrase(for: ackCategory, isCached: { candidate in
                        self.ttsCache.contains(namespace: ttsNamespace, text: candidate)
                    }) else {
                        // Zero GPU contention rule: never fire an uncached Kokoro HTTP call while Ollama is running.
                        return
                    }
                    ackState.ackSpoken = true
                    ackSpoken = true
                    controller.recordRealtimeStatus(id: turnID, label: phrase, activity: .acting, completed: false)
                    link.send(.toolStatus(turnID: turnID, label: phrase, activity: .acting, completed: false, observing: nil))
                    clauseContinuation.yield(phrase)
                }
            }

            let planStart = ContinuousClock.now
            let reply = await controller.handle(.text(transcript), turnID: turnID, progress: { [weak self] update in
                guard let self, self.turnGeneration == token else { return }
                link.send(.toolStatus(
                    turnID: turnID,
                    label: update.message,
                    activity: update.activity ?? .acting,
                    completed: false,
                    observing: update.observing
                ))
            }, recordAudit: false, auditSource: .iphone, onAssistantDelta: { [weak self] delta in
                await MainActor.run {
                    guard let self, self.turnGeneration == token, !Task.isCancelled else { return }
                    self.activeAckTask?.cancel()
                    self.activeAckTask = nil
                    if llmTTFTMs < 0 {
                        llmTTFTMs = Self.elapsedMs(since: planStart)
                    }
                    ackState.streamedAnyText = true
                    link.send(.assistantTranscriptDelta(turnID: turnID, delta: delta))
                    if prefetchedTTS != nil {
                        let readyClauses = clauseBuffer.append(delta)
                        for clause in readyClauses {
                            ackState.streamedAnyClause = true
                            clauseContinuation.yield(clause)
                        }
                    }
                }
            })
            ackState.planningFinished = true
            activeAckTask?.cancel()
            activeAckTask = nil
            planMs = Self.elapsedMs(since: planStart)
            path = controller.lastTurnUsedFastPath ? "fast" : "llm"
            auditActions = reply.actions ?? []
            auditVerified = reply.warning != true
            auditAnswer = (reply.answer ?? reply.message).trimmingCharacters(in: .whitespacesAndNewlines)
            try checkActive(token: token)

            if let pendingID = reply.pending {
                link.send(.pending(id: pendingID, summary: reply.answer ?? reply.message))
            }
            if let scene = reply.phoneScene {
                link.send(.phoneScene(name: scene))
            }

            if let attachments = reply.attachments {
                for attachment in attachments {
                    _ = link.sendAttachment(turnID: turnID, attachment: attachment)
                }
            }

            let answerText = (reply.answer ?? reply.message).trimmingCharacters(in: .whitespacesAndNewlines)

            // Stage 3: Complete streaming TTS (including Ack-First FIFO continuation) or synthesize non-streamed reply
            if !shouldSpeakReply {
                cleanupStreamingTTS()
                if !ackState.streamedAnyText && !answerText.isEmpty {
                    link.send(.assistantTranscriptDelta(turnID: turnID, delta: answerText))
                }
            } else if ackState.streamedAnyText && prefetchedTTS != nil {
                for tail in clauseBuffer.flush() {
                    ackState.streamedAnyClause = true
                    clauseContinuation.yield(tail)
                }
                clauseContinuation.finish()
                activeClauseContinuation = nil

                if let ttsConsumerTask {
                    try await ttsConsumerTask.value
                    activeTTSTask = nil
                }

                if ackState.streamedAnyClause || ackState.ackSpoken {
                    if let start = streamingTTSStart {
                        ttsTotalMs = Self.elapsedMs(since: start)
                    }
                    try checkActive(token: token)
                    link.send(.assistantAudioDone(turnID: turnID))
                    controller.wakeWordEngine.setPlaybackActive(false)
                } else if !answerText.isEmpty {
                    let ttsProvider = try resolveAndValidateTTS(controller: controller)
                    try checkActive(token: token)
                    let ttsStart = ContinuousClock.now
                    for segment in Self.splitTTSSentences(answerText) {
                        try checkActive(token: token)
                        try await streamSegmentWithCache(segment, provider: ttsProvider, ttsStart: ttsStart)
                    }
                    ttsTotalMs = Self.elapsedMs(since: ttsStart)
                    try checkActive(token: token)
                    link.send(.assistantAudioDone(turnID: turnID))
                    controller.wakeWordEngine.setPlaybackActive(false)
                }
            } else if ackState.ackSpoken && prefetchedTTS != nil {
                // Ack phrase is already playing on the FIFO TTS queue; append the verified final answer
                // onto the exact same queue so it follows seamlessly with zero audio overlap.
                if !answerText.isEmpty {
                    link.send(.assistantTranscriptDelta(turnID: turnID, delta: answerText))
                    for segment in Self.splitTTSSentences(answerText) {
                        clauseContinuation.yield(segment)
                    }
                }
                clauseContinuation.finish()
                activeClauseContinuation = nil

                if let ttsConsumerTask {
                    try await ttsConsumerTask.value
                    activeTTSTask = nil
                }
                if let start = streamingTTSStart {
                    ttsTotalMs = Self.elapsedMs(since: start)
                }
                try checkActive(token: token)
                link.send(.assistantAudioDone(turnID: turnID))
                controller.wakeWordEngine.setPlaybackActive(false)
            } else {
                cleanupStreamingTTS()
                if !ackState.streamedAnyText && !answerText.isEmpty {
                    link.send(.assistantTranscriptDelta(turnID: turnID, delta: answerText))
                }
                if !answerText.isEmpty {
                    let ttsProvider = try resolveAndValidateTTS(controller: controller)
                    try checkActive(token: token)

                    let ttsStart = ContinuousClock.now
                    let segments = Self.splitTTSSentences(answerText)
                    for segment in segments {
                        try checkActive(token: token)
                        try await streamSegmentWithCache(segment, provider: ttsProvider, ttsStart: ttsStart)
                    }
                    ttsTotalMs = Self.elapsedMs(since: ttsStart)
                    try checkActive(token: token)
                    link.send(.assistantAudioDone(turnID: turnID))
                    controller.wakeWordEngine.setPlaybackActive(false)
                }
            }

            try checkActive(token: token)
            let finalFeedback = Feedback(
                reply.message,
                pending: reply.pending,
                transcript: transcript,
                confidence: reply.confidence,
                answer: answerText.isEmpty ? reply.message : answerText,
                actions: reply.actions,
                provider: reply.provider ?? controller.activeModelLabel,
                inProgress: false,
                warning: reply.warning == true,
                usage: reply.usage,
                phoneScene: reply.phoneScene,
                attachments: reply.attachments
            )
            controller.finishRealtimeTurn(id: turnID, feedback: finalFeedback, fromPhone: true)
            link.send(.turnDone(turnID: turnID, feedback: finalFeedback.withoutAttachments()))
            emitMetrics()
            clearTurnIfMatching(token: token)
        } catch is CancellationError {
            cleanupStreamingTTS()
            canceled = true
            emitMetrics()
            clearTurnIfMatching(token: token)
        } catch {
            cleanupStreamingTTS()
            guard turnGeneration == token, !Task.isCancelled else {
                canceled = true
                emitMetrics()
                return
            }
            auditVerified = false
            auditAnswer = error.localizedDescription
            emitMetrics()
            finishTurnWithError(
                turnID: turnID,
                token: token,
                transcript: recognizedTranscript,
                message: error.localizedDescription,
                link: link
            )
        }
    }

    /// Splits long multi-sentence replies into natural sentence chunks for lower TTS TTFB.
    /// Short single-sentence replies (<= 30 chars or single sentence) stay unsplit to avoid extra HTTP overhead.
    nonisolated static func splitTTSSentences(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > 30 else { return [trimmed] }

        let terminalPunctuation: Set<Character> = ["。", "！", "？", "!", "?"]
        let trailingClosers: Set<Character> = ["”", "」", "』", "’", "\"", "'", "）", ")"]

        var rawSegments = [String]()
        var current = ""
        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            current.append(ch)
            if terminalPunctuation.contains(ch) {
                while i + 1 < chars.count,
                      terminalPunctuation.contains(chars[i + 1]) || trailingClosers.contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    rawSegments.append(piece)
                }
                current = ""
            }
            i += 1
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            rawSegments.append(remainder)
        }

        guard rawSegments.count >= 2 else { return [trimmed] }

        // Merge an overly short opening sentence (< 8 chars) into the next sentence so the first TTS call is worthwhile.
        var merged = [String]()
        for segment in rawSegments {
            if let last = merged.last, merged.count == 1, last.count < 8 {
                merged[0] = last + segment
            } else {
                merged.append(segment)
            }
        }
        // Merge a tiny trailing fragment (< 6 chars) into the preceding sentence.
        if merged.count >= 2, let last = merged.last, last.count < 6 {
            merged[merged.count - 2] += last
            merged.removeLast()
        }

        guard merged.count >= 2, merged[0].count >= 8 else { return [trimmed] }
        return merged
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let comps = start.duration(to: .now).components
        return Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
    }

    // MARK: - ASR / TTS Resolution & DataPolicy Gates

    private func transcribeAudio(
        pcm24k: Data,
        appleStreamingTask: Task<Utterance, Error>?,
        controller: Controller
    ) async throws -> String {
        switch asrMode {
        case .externalOpenAICompatible:
            if let asrConfigError, externalASR == nil {
                throw Problem.message(asrConfigError)
            }
            guard let asr = externalASR else {
                throw Problem.message("外部语音识别服务未配置，请在 Mac 大脑设置中配置地址和模型")
            }
            // Live DataPolicy hard gate before ANY ASR network call (never falls back to cloud).
            if let endpoint = asrEndpoint ?? (asr as? OpenAICompatibleASR)?.endpoint {
                try controller.dataPolicy.validateSpeechEndpoint(endpoint, allowLAN: controller.allowLAN)
            }
            let pcm16k = LocalAudioCodec.resampleInt16Mono(
                pcm24k,
                fromRate: LocalAudioCodec.ttsSampleRate,
                toRate: LocalAudioCodec.asrSampleRate
            )
            guard pcm16k.count >= 2 else {
                throw Problem.message("没有收到有效语音，请按住后再说话")
            }
            let promptHint = Self.buildASRPromptHint(controller: controller)
            let result = try await asr.transcribe(pcm16k: pcm16k, language: LocalSpeechSettings.defaultASRLanguage, prompt: promptHint)
            lastASRActiveAt = .now
            return result

        case .appleOnDevice:
            if let injected = externalASR {
                let pcm16k = LocalAudioCodec.resampleInt16Mono(
                    pcm24k,
                    fromRate: LocalAudioCodec.ttsSampleRate,
                    toRate: LocalAudioCodec.asrSampleRate
                )
                return try await injected.transcribe(pcm16k: pcm16k, language: LocalSpeechSettings.defaultASRLanguage, prompt: nil)
            }
            if let appleStreamingTask {
                let utterance = try await appleStreamingTask.value
                guard utterance.hasSpeech else { throw Problem.message("没有听清，请重说") }
                return utterance.text
            }
            let pcm16k = LocalAudioCodec.resampleInt16Mono(
                pcm24k,
                fromRate: LocalAudioCodec.ttsSampleRate,
                toRate: LocalAudioCodec.asrSampleRate
            )
            let utterance = try await Mandarin.hear(pcm16k)
            guard utterance.hasSpeech else { throw Problem.message("没有听清，请重说") }
            return utterance.text
        }
    }

    /// Returns the configured external local ASR provider if enabled and permitted by `DataPolicy`.
    func validatedExternalASRProvider(controller: Controller) -> (any LocalASRProvider)? {
        guard asrMode == .externalOpenAICompatible,
              asrConfigError == nil,
              let asr = externalASR else { return nil }
        if let endpoint = asrEndpoint ?? (asr as? OpenAICompatibleASR)?.endpoint {
            guard (try? controller.dataPolicy.validateSpeechEndpoint(endpoint, allowLAN: controller.allowLAN)) != nil else {
                return nil
            }
        }
        return asr
    }

    /// Returns the configured external local TTS provider & cache namespace if enabled and permitted by `DataPolicy`.
    func validatedExternalTTSProvider(controller: Controller) -> (provider: any LocalTTSProvider, namespace: String)? {
        guard ttsMode == .externalOpenAICompatible,
              ttsConfigError == nil,
              let tts = externalTTS else { return nil }
        if let endpoint = ttsEndpoint ?? (tts as? OpenAICompatibleTTS)?.endpoint {
            guard (try? controller.dataPolicy.validateSpeechEndpoint(endpoint, allowLAN: controller.allowLAN)) != nil else {
                return nil
            }
        }
        return (tts, cacheNamespace(for: tts))
    }

    /// Splits a multi-clause announcement text into balanced short clauses (max 4 segments)
    /// so local Kokoro TTS can synthesize clauses concurrently and stitch them into one continuous PCM buffer.
    static func splitAnnouncementClauses(_ text: String, maxSegments: Int = 4) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > 18 else { return [trimmed] }

        // First split on strong sentence punctuation (。！？!?；;\n)
        let strongSet = CharacterSet(charactersIn: "。！？!?；;\n")
        var pieces = [String]()
        var current = ""
        for ch in trimmed {
            current.append(ch)
            if ch.unicodeScalars.allSatisfy({ strongSet.contains($0) }) {
                let clean = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { pieces.append(clean) }
                current = ""
            }
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { pieces.append(remainder) }

        // If still a single long clause (> 24 chars), split gently on Chinese/English commas
        if pieces.count == 1 && trimmed.count > 24 {
            let commaSet = CharacterSet(charactersIn: "，,")
            pieces.removeAll()
            var buf = ""
            for ch in trimmed {
                buf.append(ch)
                if ch.unicodeScalars.allSatisfy({ commaSet.contains($0) }) && buf.count >= 10 {
                    let clean = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { pieces.append(clean) }
                    buf = ""
                }
            }
            let tail = buf.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                if let last = pieces.last, tail.count < 6 {
                    pieces[pieces.count - 1] = last + tail
                } else {
                    pieces.append(tail)
                }
            }
        }

        // Merge tiny trailing pieces and bound to maxSegments to avoid overhead
        var merged = [String]()
        for piece in pieces {
            if let last = merged.last, (last.count < 8 || merged.count >= maxSegments) {
                merged[merged.count - 1] = last + piece
            } else {
                merged.append(piece)
            }
        }
        return merged.isEmpty ? [trimmed] : merged
    }

    /// Synthesizes a complete 24 kHz mono Int16 PCM buffer for Home Assistant `media_player` announcements,
    /// reusing Kokoro / configured local TTS (under live `DataPolicy`) with LRU cache reuse, concurrent
    /// clause synthesis + seamless stitching for multi-sentence broadcasts, and automatic offline fallback to Apple TTS.
    func synthesizeAnnouncementPCM24k(_ text: String, controller: Controller) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Problem.message("播报内容不能为空")
        }
        let maxBytes = 4 * 1024 * 1024
        let primary = try resolveAndValidateTTS(controller: controller)
        let namespace = cacheNamespace(for: primary)
        if let cached = ttsCache.get(namespace: namespace, text: trimmed) {
            return cached
        }

        @Sendable func collectSingle(_ segment: String, from provider: any LocalTTSProvider) async throws -> Data {
            var pcm = Data()
            for try await chunk in provider.synthesize(segment) {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                guard pcm.count + chunk.count <= maxBytes else {
                    throw Problem.message("播报音频过长，已中止合成")
                }
                pcm.append(chunk)
            }
            guard pcm.count >= 2 else {
                throw Problem.message("未能合成有效的播报语音")
            }
            // Guarantee even byte alignment (Int16 mono samples) so seamless stitching never corrupts PCM framing.
            if !pcm.count.isMultiple(of: 2) {
                pcm.removeLast()
            }
            return pcm
        }

        func synthesizeConcurrentIfMultiClause(from provider: any LocalTTSProvider) async throws -> Data {
            let clauses = Self.splitAnnouncementClauses(trimmed)
            guard clauses.count > 1, ttsMode == .externalOpenAICompatible else {
                return try await collectSingle(trimmed, from: provider)
            }

            // Synthesize all clauses concurrently (keep-alive URLSession), preserving exact order.
            var results = [Int: Data]()
            let cacheRef = ttsCache
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for (index, clause) in clauses.enumerated() {
                    if let cachedClause = cacheRef.get(namespace: namespace, text: clause) {
                        results[index] = cachedClause
                        continue
                    }
                    group.addTask {
                        let pcm = try await collectSingle(clause, from: provider)
                        if cacheRef.canCache(text: clause) {
                            cacheRef.set(namespace: namespace, text: clause, pcm24k: pcm)
                        }
                        return (index, pcm)
                    }
                }
                for try await (index, pcm) in group {
                    results[index] = pcm
                }
            }

            // Stitch seamlessly in original sentence order with a subtle 50 ms silence gap (2400 bytes @ 24kHz Int16)
            // between clauses so HomePod plays one continuous, pop-free WAV stream.
            let interClauseSilence = Data(repeating: 0, count: 2_400)
            var combined = Data()
            for idx in 0..<clauses.count {
                guard let seg = results[idx], !seg.isEmpty else {
                    throw Problem.message("分段合成播报音频缺失")
                }
                if idx > 0 {
                    combined.append(interClauseSilence)
                }
                guard combined.count + seg.count <= maxBytes else {
                    throw Problem.message("播报音频过长，已中止合成")
                }
                combined.append(seg)
            }
            guard combined.count >= 2 else {
                throw Problem.message("未能合成有效的播报语音")
            }
            return combined
        }

        do {
            let pcm = try await synthesizeConcurrentIfMultiClause(from: primary)
            if ttsCache.canCache(text: trimmed) {
                ttsCache.set(namespace: namespace, text: trimmed, pcm24k: pcm)
            }
            return pcm
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If external local TTS daemon is down (after passing DataPolicy), gracefully fall back to offline Apple TTS.
            if ttsMode == .externalOpenAICompatible {
                return try await collectSingle(trimmed, from: appleTTS)
            }
            throw error
        }
    }

    private func resolveAndValidateTTS(controller: Controller) throws -> any LocalTTSProvider {
        switch ttsMode {
        case .externalOpenAICompatible:
            if let ttsConfigError, externalTTS == nil {
                throw Problem.message(ttsConfigError)
            }
            guard let tts = externalTTS else {
                throw Problem.message("外部语音合成服务未配置，请在 Mac 大脑设置中配置地址、模型与音色")
            }
            // Live DataPolicy hard gate before ANY TTS network call (never falls back to cloud).
            if let endpoint = ttsEndpoint ?? (tts as? OpenAICompatibleTTS)?.endpoint {
                try controller.dataPolicy.validateSpeechEndpoint(endpoint, allowLAN: controller.allowLAN)
            }
            return tts

        case .appleSystem:
            return appleTTS
        }
    }

    /// Builds a concise Simplified-Chinese hint (<= 200 chars) for whisper-server `/v1/audio/transcriptions`
    /// combining effective home bindings (manual + HA auto-discovered), room aliases, built-in room names,
    /// high-frequency lighting verbs, and common screen-inspection / Mac app vocabulary.
    static func buildASRPromptHint(controller: Controller) -> String {
        let prefix = "简体中文："
        let maxTotalChars = 200
        let builtInRooms = ["卧室", "小房间", "衣帽间", "客厅", "厨房", "过道"]
        let controlVerbs = ["全关了", "都关掉", "打开", "调亮", "调暗", "暂停播放"]
        let visionAndAnnounceWords = ["客厅摄像头", "茶几", "播报", "默认音箱", "家庭影院"]
        let appAndScreenWords = ["浏览器", "Chrome", "Safari", "Orca", "优酷", "腾讯视频", "Infuse", "屏幕", "全屏", "生图", "画图", "涂鸦", "画板"]

        var fixedTerms = [String]()
        var seenFixed = Set<String>()
        for term in builtInRooms + controlVerbs + visionAndAnnounceWords + appAndScreenWords {
            if seenFixed.insert(term).inserted {
                fixedTerms.append(term)
            }
        }
        let fixedJoined = fixedTerms.joined(separator: "、")
        let reservedForFixed = fixedJoined.count + 1 // +1 for separator "、"

        var dynamicTerms = [String]()
        var seenDynamic = Set<String>()
        var dynamicChars = 0
        let dynamicBudget = max(0, maxTotalChars - prefix.count - reservedForFixed)

        func tryAddDynamic(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !seenFixed.contains(clean), seenDynamic.insert(clean).inserted else { return }
            let addedCost = dynamicTerms.isEmpty ? clean.count : (clean.count + 1)
            guard dynamicChars + addedCost <= dynamicBudget else { return }
            dynamicTerms.append(clean)
            dynamicChars += addedCost
        }

        // Prioritize configured cameras & announcement speakers so Whisper transcribes them accurately.
        for cam in controller.cameraBindings {
            tryAddDynamic(cam.alias)
            if !cam.room.isEmpty { tryAddDynamic(cam.room) }
        }
        for speaker in controller.effectiveHomeBindings where speaker.isMediaPlayer {
            tryAddDynamic(speaker.name)
        }
        for room in controller.roomAliases.keys.sorted() {
            tryAddDynamic(room)
        }
        for binding in controller.effectiveHomeBindings where !binding.isMediaPlayer {
            tryAddDynamic(binding.name)
        }

        let allTerms = dynamicTerms + fixedTerms
        let raw = prefix + allTerms.joined(separator: "、")
        return raw.count <= maxTotalChars ? raw : String(raw.prefix(maxTotalChars))
    }

    // MARK: - Helpers

    private func startAppleStreamingASR(turnID: UUID, token: UInt64, link: RealtimeLink) {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        appleASRContinuation = continuation
        appleASRTask = Task { [weak self] in
            try await Mandarin.hear(stream) { [weak self] partial in
                guard let self, self.turnGeneration == token, self.activeTurnID == turnID else { return }
                self.controller?.updateRealtimeUserTranscript(id: turnID, text: partial)
                link.send(.userTranscript(turnID: turnID, text: partial, isFinal: false))
            }
        }
    }

    private func checkActive(token: UInt64) throws {
        try Task.checkCancellation()
        guard turnGeneration == token else { throw CancellationError() }
    }

    private func cancelActiveWork(notifyController: Bool, finishActiveTurnAsInterrupted: Bool) {
        announcementGeneration &+= 1
        activeAckTask?.cancel()
        activeAckTask = nil
        activeClauseContinuation?.finish()
        activeClauseContinuation = nil
        activeTTSTask?.cancel()
        activeTTSTask = nil
        activeTask?.cancel()
        activeTask = nil
        appleASRContinuation?.finish(throwing: CancellationError())
        appleASRContinuation = nil
        appleASRTask?.cancel()
        appleASRTask = nil
        pcm24kBuffer.removeAll(keepingCapacity: false)

        let prevTurnID = activeTurnID
        activeTurnID = nil
        activeLink = nil
        phase = .idle

        if finishActiveTurnAsInterrupted, let prevTurnID {
            let fb = Feedback("已打断", answer: "已打断", warning: true)
            controller?.finishRealtimeTurn(id: prevTurnID, feedback: fb, fromPhone: true)
        }
        controller?.wakeWordEngine.setPlaybackActive(false)
        if notifyController {
            controller?.interrupt()
        }
    }

    private func clearTurnIfMatching(token: UInt64) {
        guard turnGeneration == token else { return }
        activeAckTask?.cancel()
        activeAckTask = nil
        activeClauseContinuation?.finish()
        activeClauseContinuation = nil
        activeTTSTask?.cancel()
        activeTTSTask = nil
        activeTask = nil
        appleASRTask = nil
        activeTurnID = nil
        activeLink = nil
        phase = .idle
    }

    private func finishTurnWithError(
        turnID: UUID,
        token: UInt64,
        transcript: String?,
        message: String,
        link: RealtimeLink
    ) {
        guard turnGeneration == token else { return }
        link.send(.error(message: message))
        let fb = Feedback(
            message,
            transcript: transcript,
            answer: message,
            provider: controller?.activeModelLabel ?? "本地模式",
            warning: true
        )
        controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
        link.send(.turnDone(turnID: turnID, feedback: fb))
        clearTurnIfMatching(token: token)
    }
}
