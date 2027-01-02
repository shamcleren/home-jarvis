import AVFoundation
import Foundation
import JarvisCore
import JarvisLink
import Observation

/// Bridges a real macOS microphone (`AVAudioEngine`, 16 kHz mono Int16 LE PCM) to `WakeWordEngine`
/// for living-room offline wake-word listening.
///
/// Safety guarantees:
/// - Default OFF (`wakeWordConfig.enabled == false`): never opens the microphone silently on startup.
/// - Never opens real audio hardware during automated unit tests (`LocalVoicePipeline.isRunningTests`).
/// - Gracefully degrades with a clear Chinese status message when no microphone is attached or permission is denied.
/// - Strictly obeys `DataPolicy` for local ASR (never secretly calls cloud ASR).
/// - Respects `WakeWordEngine.setPlaybackActive` (anti-self-wakeup during TTS playback) and mutually excludes
///   `MacVoice` / `HandsFree` so microphones never fight over hardware.
@Observable @MainActor
final class MacWakeWordListener {
    struct Hardware: Sendable {
        var hasAudioInputDevice: @Sendable () -> Bool
        var authorizationStatus: @Sendable () -> AVAuthorizationStatus
        var requestAccess: @Sendable () async -> Bool

        static let live = Hardware(
            hasAudioInputDevice: { AVCaptureDevice.default(for: .audio) != nil },
            authorizationStatus: { AVCaptureDevice.authorizationStatus(for: .audio) },
            requestAccess: { await AVCaptureDevice.requestAccess(for: .audio) }
        )
    }

    private weak var controller: Controller?
    private let hardware: Hardware
    private let allowLiveEngine: Bool

    @ObservationIgnored var asrOverride: (any LocalASRProvider)?
    @ObservationIgnored var commandHandlerOverride: (@MainActor (String) async -> String?)?
    @ObservationIgnored var onWakeAcknowledged: (@MainActor (String) -> Void)?

    private(set) var isListening = false
    private(set) var isPausedForExclusiveMic = false
    private(set) var statusText = "已关闭"

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var clip: AudioClip?
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var activeSegmentTask: Task<Void, Never>?
    @ObservationIgnored private var exclusivePauseReasons = Set<String>()
    @ObservationIgnored private var generation = UUID()

    init(
        controller: Controller,
        hardware: Hardware = .live,
        allowLiveEngine: Bool = !LocalVoicePipeline.isRunningTests
    ) {
        self.controller = controller
        self.hardware = hardware
        self.allowLiveEngine = allowLiveEngine
    }

    /// Reconciles live listening state with `controller.wakeWordConfig.enabled` and exclusive mic pauses.
    func syncWithConfig() {
        guard let controller else {
            stop()
            return
        }
        guard controller.wakeWordConfig.enabled else {
            stop(status: "已关闭")
            return
        }
        guard exclusivePauseReasons.isEmpty else {
            stopEngineOnly()
            isPausedForExclusiveMic = true
            statusText = "已暂停（麦克风被其他语音功能占用）"
            return
        }
        isPausedForExclusiveMic = false
        Task { @MainActor [weak self] in
            await self?.startListeningIfAuthorized()
        }
    }

    /// Pauses live capture while another local voice feature (`MacVoice` / `HandsFree`) owns the Mac microphone.
    func pauseForExclusiveMic(reason: String) {
        exclusivePauseReasons.insert(reason)
        isPausedForExclusiveMic = true
        stopEngineOnly()
        if controller?.wakeWordConfig.enabled == true {
            statusText = "已暂停（麦克风被\(reason)占用）"
        }
    }

    /// Releases an exclusive mic hold and resumes offline wake-word listening if still enabled.
    func resumeAfterExclusiveMic(reason: String) {
        exclusivePauseReasons.remove(reason)
        guard exclusivePauseReasons.isEmpty else { return }
        isPausedForExclusiveMic = false
        syncWithConfig()
    }

    func stop(status: String = "已关闭") {
        generation = UUID()
        activeSegmentTask?.cancel()
        activeSegmentTask = nil
        stopEngineOnly()
        isPausedForExclusiveMic = false
        statusText = status
        controller?.wakeWordEngine.reset()
    }

    private func stopEngineOnly() {
        pumpTask?.cancel()
        pumpTask = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        clip = nil
        isListening = false
    }

    func startListeningIfAuthorized() async {
        guard let controller, controller.wakeWordConfig.enabled else {
            stop(status: "已关闭")
            return
        }
        guard exclusivePauseReasons.isEmpty else {
            isPausedForExclusiveMic = true
            stopEngineOnly()
            return
        }
        guard !isListening else { return }

        let token = UUID()
        generation = token

        guard hardware.hasAudioInputDevice() else {
            stopEngineOnly()
            statusText = "未检测到麦克风，离线唤醒已暂停"
            return
        }

        var auth = hardware.authorizationStatus()
        if auth == .notDetermined {
            let granted = await hardware.requestAccess()
            guard generation == token, controller.wakeWordConfig.enabled, exclusivePauseReasons.isEmpty else { return }
            auth = granted ? .authorized : .denied
        }
        guard auth == .authorized else {
            stopEngineOnly()
            statusText = "请在系统设置允许麦克风以启用离线唤醒"
            return
        }

        guard allowLiveEngine else {
            // Headless unit test mode: mark active without touching real AVAudioEngine hardware.
            isListening = true
            statusText = controller.wakeWordEngine.state().badgeLabel
            return
        }

        let audioEngine = AVAudioEngine()
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let audioClip = AudioClip(format) else {
            statusText = "麦克风格式不可用，离线唤醒已暂停"
            return
        }
        audioClip.install(on: input, format: format)
        do {
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            statusText = "无法启动麦克风，离线唤醒已暂停"
            return
        }

        engine = audioEngine
        clip = audioClip
        isListening = true
        statusText = controller.wakeWordEngine.state().badgeLabel

        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.generation == token, self.isListening else { return }
                if let eng = self.engine, !eng.isRunning {
                    self.stopEngineOnly()
                    self.statusText = "麦克风输入中断，离线唤醒已暂停"
                    return
                }
                if let bytes = self.clip?.drain(), !bytes.isEmpty {
                    await self.ingestPCM16k(bytes)
                }
                if let wakeEngine = self.controller?.wakeWordEngine {
                    _ = wakeEngine.checkTimeout()
                    if self.activeSegmentTask == nil {
                        self.statusText = wakeEngine.state().badgeLabel
                    }
                }
            }
        }
    }

    /// Feeds a 16 kHz mono Int16 LE PCM chunk through `WakeWordEngine` -> local ASR -> `Controller`.
    /// Exposed internally so unit tests can drive the full closed loop with synthetic PCM without hardware mics.
    @discardableResult
    func ingestPCM16k(_ pcm: Data, now: Date = Date()) async -> WakeWordEvent? {
        guard let controller,
              controller.wakeWordConfig.enabled,
              exclusivePauseReasons.isEmpty else {
            return nil
        }
        if controller.wakeWordEngine.isPlaybackSuppressed(at: now) {
            _ = controller.wakeWordEngine.processPCM16k(pcm, now: now)
            statusText = WakeWordState.suppressed.badgeLabel
            return nil
        }
        guard let segment = controller.wakeWordEngine.processPCM16k(pcm, now: now) else {
            return nil
        }
        return await evaluateSegment(segment, now: now)
    }

    @discardableResult
    func flushPendingSpeech(now: Date = Date()) async -> WakeWordEvent? {
        guard let controller,
              controller.wakeWordConfig.enabled,
              exclusivePauseReasons.isEmpty else {
            return nil
        }
        guard let segment = controller.wakeWordEngine.flushVAD(now: now) else {
            return nil
        }
        return await evaluateSegment(segment, now: now)
    }

    private func evaluateSegment(_ segment: Data, now: Date) async -> WakeWordEvent? {
        guard let controller else { return nil }
        guard !controller.wakeWordEngine.isPlaybackSuppressed(at: now) else {
            return .ignored
        }

        let transcript: String
        do {
            transcript = try await transcribeOffline(pcm16k: segment, controller: controller)
        } catch {
            return .ignored
        }
        guard !Task.isCancelled else { return nil }

        let event = controller.wakeWordEngine.evaluateTranscript(transcript, now: now)
        switch event {
        case .wakeAcknowledged(let word):
            statusText = "已唤醒（\(word)）· 请说指令…"
            onWakeAcknowledged?(word)
            controller.speakMacReply("我在", respectTTSToggle: false)
        case .command(let command):
            statusText = "执行唤醒指令：\(String(command.prefix(24)))"
            controller.wakeWordEngine.setPlaybackActive(true, now: now)
            let replyText: String?
            if let override = commandHandlerOverride {
                replyText = await override(command)
            } else {
                let fb = await controller.handle(.text(command), auditSource: .mac)
                replyText = fb.answer ?? fb.message
            }
            if let replyText, !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                controller.speakMacReply(replyText, respectTTSToggle: false)
            } else {
                controller.wakeWordEngine.setPlaybackActive(false)
            }
            statusText = controller.wakeWordEngine.state().badgeLabel
        case .timeoutReturnedToIdle, .ignored:
            statusText = controller.wakeWordEngine.state().badgeLabel
        }
        return event
    }

    /// Transcribes a wake-word speech segment strictly using local ASR obeying `DataPolicy`.
    /// Never secretly routes audio to external cloud ASR.
    private func transcribeOffline(pcm16k: Data, controller: Controller) async throws -> String {
        if let asrOverride {
            return try await asrOverride.transcribe(
                pcm16k: pcm16k,
                language: LocalSpeechSettings.defaultASRLanguage,
                prompt: LocalVoicePipeline.buildASRPromptHint(controller: controller)
            )
        }
        if let localASR = controller.realtimeHub.localVoicePipeline.validatedExternalASRProvider(controller: controller) {
            return try await localASR.transcribe(
                pcm16k: pcm16k,
                language: LocalSpeechSettings.defaultASRLanguage,
                prompt: LocalVoicePipeline.buildASRPromptHint(controller: controller)
            )
        }
        let utterance = try await Mandarin.hear(pcm16k)
        guard utterance.hasSpeech else { throw Problem.message("未识别到有效语音") }
        return utterance.text
    }
}
