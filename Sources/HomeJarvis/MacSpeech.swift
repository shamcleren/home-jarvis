import AVFoundation
import Foundation
import JarvisCore
import NaturalLanguage

/// Playback sink for 24 kHz mono Int16 LE PCM audio on macOS (injectable for unit tests without touching real speakers).
@MainActor protocol MacPCMPlayer: AnyObject {
    func enqueue(_ pcm24k: Data, onDrained: @escaping @MainActor () -> Void)
    func markStreamDone()
    func stop()
}

/// Native macOS `AVAudioEngine` + `AVAudioPlayerNode` 24 kHz PCM player for high-quality local TTS (e.g. Kokoro).
@MainActor final class NativeMacPCMPlayer: MacPCMPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private var attached = false
    private var pendingBuffers = 0
    private var streamDone = false
    private var drainCallback: (@MainActor () -> Void)?
    private var generation: UInt64 = 0

    func enqueue(_ pcm24k: Data, onDrained: @escaping @MainActor () -> Void) {
        guard JarvisStorage.allowsLiveGUISideEffects() else {
            onDrained()
            return
        }
        let sampleCount = pcm24k.count / 2
        guard sampleCount > 0 else { return }
        drainCallback = onDrained
        streamDone = false

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcm24k.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[i] = Float(Int16(littleEndian: src[i])) * scale
            }
        }

        if !attached {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { return }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }

        pendingBuffers += 1
        let expectedGen = generation
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.pendingBuffers == 0 && self.streamDone {
                    let cb = self.drainCallback
                    self.drainCallback = nil
                    cb?()
                }
            }
        }
    }

    func markStreamDone() {
        streamDone = true
        if pendingBuffers == 0 {
            let cb = drainCallback
            drainCallback = nil
            cb?()
        }
    }

    func stop() {
        generation &+= 1
        pendingBuffers = 0
        streamDone = false
        drainCallback = nil
        if attached {
            playerNode.stop()
            playerNode.reset()
        }
        if engine.isRunning {
            engine.stop()
        }
    }
}

/// Native macOS speech player for local (non-Realtime) Mac replies.
///
/// Prefers the configured, `DataPolicy`-validated high-quality local TTS provider (e.g. Kokoro `zf_xiaoxiao`,
/// reusing `LocalTTSAudioCache` 24 kHz PCM) and seamlessly falls back to `AVSpeechSynthesizer` when unavailable
/// or if local TTS fails. Supports instant barge-in interruption and synchronizes `WakeWordEngine.setPlaybackActive`.
@MainActor final class MacSpeech: NSObject, @preconcurrency AVSpeechSynthesizerDelegate {
    var onSpeakingChanged: ((Bool) -> Void)?
    var localTTSResolver: (() -> (provider: any LocalTTSProvider, namespace: String)?)?
    var ttsCache: LocalTTSAudioCache?
    weak var wakeWordEngine: WakeWordEngine?
    var pcmPlayerFactory: () -> any MacPCMPlayer = { NativeMacPCMPlayer() }
    /// Hook for unit tests to observe or intercept Apple `AVSpeechSynthesizer` fallback without triggering OS audio.
    var systemSpeakOverride: ((String) -> Void)?

    private(set) var usedLocalTTSLastTurn = false
    private(set) var usedSystemFallbackLastTurn = false
    private(set) var isSpeaking = false {
        didSet {
            if oldValue != isSpeaking {
                wakeWordEngine?.setPlaybackActive(isSpeaking)
                onSpeakingChanged?(isSpeaking)
            }
        }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var pcmPlayer: (any MacPCMPlayer)?
    private var synthesisTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, rate: Double = 1.0) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()

        let token = generation
        if let resolved = localTTSResolver?() {
            isSpeaking = true
            usedLocalTTSLastTurn = true
            usedSystemFallbackLastTurn = false
            synthesisTask = Task { @MainActor [weak self] in
                await self?.speakWithLocalTTS(
                    trimmed,
                    rate: rate,
                    provider: resolved.provider,
                    namespace: resolved.namespace,
                    token: token
                )
            }
            return
        }

        speakWithSystemSynthesizer(trimmed, rate: rate)
    }

    private func speakWithLocalTTS(
        _ text: String,
        rate: Double,
        provider: any LocalTTSProvider,
        namespace: String,
        token: UInt64
    ) async {
        let player = pcmPlayer ?? pcmPlayerFactory()
        pcmPlayer = player
        var playedAnyAudio = false

        do {
            for segment in LocalVoicePipeline.splitTTSSentences(text) {
                try Task.checkCancellation()
                guard generation == token else { return }

                if let cached = ttsCache?.get(namespace: namespace, text: segment), !cached.isEmpty {
                    playedAnyAudio = true
                    player.enqueue(cached) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.isSpeaking = false
                    }
                    continue
                }

                let shouldCache = ttsCache?.canCache(text: segment) == true
                var assembled = Data()
                var exceededCap = false
                for try await chunk in provider.synthesize(segment) {
                    try Task.checkCancellation()
                    guard generation == token else { return }
                    guard !chunk.isEmpty else { continue }
                    playedAnyAudio = true
                    player.enqueue(chunk) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.isSpeaking = false
                    }
                    if shouldCache && !exceededCap, let cache = ttsCache {
                        if assembled.count + chunk.count <= cache.maxTotalBytes {
                            assembled.append(chunk)
                        } else {
                            exceededCap = true
                            assembled.removeAll(keepingCapacity: false)
                        }
                    }
                }
                if shouldCache && !exceededCap && !assembled.isEmpty && assembled.count.isMultiple(of: 2) {
                    ttsCache?.set(namespace: namespace, text: segment, pcm24k: assembled)
                }
            }

            guard generation == token, !Task.isCancelled else { return }
            if playedAnyAudio {
                player.markStreamDone()
            } else {
                // Local TTS returned empty stream -> fall back silently to system synthesizer.
                usedLocalTTSLastTurn = false
                speakWithSystemSynthesizer(text, rate: rate)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            if !playedAnyAudio {
                // Local TTS unreachable/failed before playback -> silent fallback to system synthesizer.
                usedLocalTTSLastTurn = false
                speakWithSystemSynthesizer(text, rate: rate)
            } else {
                player.markStreamDone()
            }
        }
    }

    private func speakWithSystemSynthesizer(_ text: String, rate: Double) {
        usedSystemFallbackLastTurn = true
        if let systemSpeakOverride {
            isSpeaking = true
            systemSpeakOverride(text)
            return
        }
        guard JarvisStorage.allowsLiveGUISideEffects() else {
            isSpeaking = false
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        let clamped = Float(max(0.5, min(2.0, rate)))
        let base = AVSpeechUtteranceDefaultSpeechRate
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, base * clamped))
        utterance.pitchMultiplier = 1.0

        let lang = Self.detectLanguage(for: text)
        utterance.voice = Self.bestVoice(forPrefix: lang) ?? AVSpeechSynthesisVoice(language: lang)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        generation &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        pcmPlayer?.stop()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        isSpeaking = false
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        isSpeaking = false
    }

    private static func detectLanguage(for text: String) -> String {
        let hasCJK = text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
        if hasCJK { return "zh-CN" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        switch recognizer.dominantLanguage {
        case .simplifiedChinese: return "zh-CN"
        case .traditionalChinese: return "zh-TW"
        case .japanese: return "ja-JP"
        case .korean: return "ko-KR"
        default: return "en-US"
        }
    }

    private static func bestVoice(forPrefix prefix: String) -> AVSpeechSynthesisVoice? {
        let normalized = prefix.lowercased()
        let matches = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(normalized)
        }
        let sorted = matches.sorted { a, b in
            if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
            return a.name < b.name
        }
        return sorted.first
    }
}
