import Foundation
import JarvisLink

// MARK: - Offline Wake Word Configuration

public struct WakeWordConfig: Equatable, Sendable {
    public static let enabledPreference = "jarvis.wakeword.enabled"
    public static let wordsPreference = "jarvis.wakeword.words"
    public static let commandTimeoutPreference = "jarvis.wakeword.commandTimeout"
    public static let playbackCooldownMsPreference = "jarvis.wakeword.playbackCooldownMs"

    public static let defaultWakeWords: [String] = ["嘿 Jarvis", "你好 Jarvis", "小贾", "贾维斯"]
    public static let defaultVADEnergyThreshold: Double = 0.02
    public static let defaultSilenceTailMs: Int = 600
    public static let defaultMinSpeechMs: Int = 200
    public static let defaultMaxSpeechMs: Int = 10_000
    public static let defaultCommandTimeoutSeconds: TimeInterval = 8.0
    public static let defaultPlaybackCooldownMs: Int = 600

    /// Always defaults to `false` so the microphone is NEVER opened silently on startup.
    public var enabled: Bool
    public var wakeWords: [String]
    public var vadEnergyThreshold: Double
    public var silenceTailMs: Int
    public var minSpeechMs: Int
    public var maxSpeechMs: Int
    public var commandTimeoutSeconds: TimeInterval
    public var playbackCooldownMs: Int

    public init(
        enabled: Bool = false,
        wakeWords: [String] = WakeWordConfig.defaultWakeWords,
        vadEnergyThreshold: Double = WakeWordConfig.defaultVADEnergyThreshold,
        silenceTailMs: Int = WakeWordConfig.defaultSilenceTailMs,
        minSpeechMs: Int = WakeWordConfig.defaultMinSpeechMs,
        maxSpeechMs: Int = WakeWordConfig.defaultMaxSpeechMs,
        commandTimeoutSeconds: TimeInterval = WakeWordConfig.defaultCommandTimeoutSeconds,
        playbackCooldownMs: Int = WakeWordConfig.defaultPlaybackCooldownMs
    ) {
        self.enabled = enabled
        let cleaned = wakeWords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.wakeWords = cleaned.isEmpty ? Self.defaultWakeWords : cleaned
        self.vadEnergyThreshold = max(0.001, min(0.5, vadEnergyThreshold))
        self.silenceTailMs = max(100, min(5_000, silenceTailMs))
        self.minSpeechMs = max(40, min(3_000, minSpeechMs))
        self.maxSpeechMs = max(1_000, min(30_000, maxSpeechMs))
        self.commandTimeoutSeconds = max(1.0, min(30.0, commandTimeoutSeconds))
        self.playbackCooldownMs = max(0, min(5_000, playbackCooldownMs))
    }

    public static func load(from defaults: UserDefaults = .standard) -> WakeWordConfig {
        let enabled = defaults.bool(forKey: enabledPreference)
        let savedWords = defaults.stringArray(forKey: wordsPreference) ?? defaultWakeWords
        let timeout = defaults.object(forKey: commandTimeoutPreference) as? Double ?? defaultCommandTimeoutSeconds
        let cooldown = defaults.object(forKey: playbackCooldownMsPreference) as? Int ?? defaultPlaybackCooldownMs
        return WakeWordConfig(
            enabled: enabled,
            wakeWords: savedWords,
            commandTimeoutSeconds: timeout,
            playbackCooldownMs: cooldown
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Self.enabledPreference)
        defaults.set(wakeWords, forKey: Self.wordsPreference)
        defaults.set(commandTimeoutSeconds, forKey: Self.commandTimeoutPreference)
        defaults.set(playbackCooldownMs, forKey: Self.playbackCooldownMsPreference)
    }

    public static func parseWakeWordsInput(_ raw: String) -> [String] {
        let parts = raw
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? defaultWakeWords : parts
    }
}

// MARK: - Wake Word State & Events

public enum WakeWordState: Equatable, Sendable {
    case idle
    case listeningCommand(expiresAt: Date)
    case suppressed

    public var badgeLabel: String {
        switch self {
        case .idle: "待唤醒（离线监听中）"
        case .listeningCommand: "已唤醒 · 等待指令"
        case .suppressed: "播报防自唤醒中"
        }
    }
}

public enum WakeWordEvent: Equatable, Sendable {
    case wakeAcknowledged(wakeWord: String)
    case command(String)
    case timeoutReturnedToIdle
    case ignored
}

// MARK: - Pure Native Zero-Dependency Offline Wake Word Engine

/// Pure native, zero-dependency offline wake word detector & state machine built on `SatelliteAudio` (16kHz PCM).
///
/// Responsibilities:
/// 1. Front-end RMS energy VAD with trailing silence segmentation (idle silence never triggers ASR).
/// 2. Configurable Chinese/English wake word matching with built-in homophone/case/punctuation normalization.
/// 3. Full `idle` <-> `listeningCommand` state machine with configurable command timeout.
/// 4. Echo / TTS playback suppression (`setPlaybackActive`) with post-playback cooldown to prevent self-waking.
public final class WakeWordEngine: @unchecked Sendable {
    /// 16 kHz mono Int16 LE = 32 bytes per millisecond.
    public static let bytesPerMillisecond = (SatelliteAudio.satelliteSampleRate * 2) / 1000

    /// Built-in Mandarin/English homophone variants mapped to their canonical wake intent.
    private static let builtinHomophones: [String] = [
        "嘿jarvis", "heyjarvis", "hijarvis",
        "你好jarvis", "hellojarvis",
        "嘿贾维斯", "黑贾维斯", "嘿加维斯", "嘿嘉维斯", "嘿甲维斯", "嘿贾维丝", "嘿贾维思",
        "你好贾维斯", "你好加维斯", "你好嘉维斯", "你好贾维丝", "你好贾维思",
        "小贾", "小假", "小甲",
        "贾维斯", "加维斯", "嘉维斯", "甲维斯", "贾维丝", "贾维思",
        "jarvis"
    ]

    private static let wakeOnlyFillers: Set<String> = [
        "在吗", "在不在", "你在吗", "你好", "哈喽", "喂", "嗯"
    ]

    private let lock = NSLock()
    private var config: WakeWordConfig
    private var normalizedPatterns: [String] = []

    // State machine
    private var internalState: WakeWordState = .idle

    // Echo / TTS suppression
    private var playbackActive = false
    private var cooldownUntil: Date?

    // Front-end energy VAD buffer (16kHz mono Int16 LE)
    private var vadActive = false
    private var speechBuffer = Data()
    private var speechDurationMs = 0
    private var trailingSilenceMs = 0

    public init(config: WakeWordConfig = WakeWordConfig()) {
        self.config = config
        self.normalizedPatterns = Self.compilePatterns(from: config.wakeWords)
    }

    public var currentConfig: WakeWordConfig {
        lock.withLock { config }
    }

    public func updateConfig(_ next: WakeWordConfig) {
        lock.withLock {
            config = next
            normalizedPatterns = Self.compilePatterns(from: next.wakeWords)
        }
    }

    /// Returns the effective state at `now`, accounting for playback suppression and command timeout.
    public func state(at now: Date = Date()) -> WakeWordState {
        lock.withLock {
            if isSuppressedLocked(at: now) {
                return .suppressed
            }
            if case .listeningCommand(let expiresAt) = internalState, now >= expiresAt {
                internalState = .idle
            }
            return internalState
        }
    }

    /// Advances timeout check explicitly; returns `.timeoutReturnedToIdle` if a listening window expired.
    @discardableResult
    public func checkTimeout(now: Date = Date()) -> WakeWordEvent? {
        lock.withLock {
            if case .listeningCommand(let expiresAt) = internalState, now >= expiresAt {
                internalState = .idle
                return .timeoutReturnedToIdle
            }
            return nil
        }
    }

    /// Resets state machine and VAD buffers cleanly back to `.idle`.
    public func reset() {
        lock.withLock {
            internalState = .idle
            playbackActive = false
            cooldownUntil = nil
            clearVADLocked()
        }
    }

    // MARK: - Echo / TTS Suppression

    /// Notifies the engine when assistant TTS playback starts (`true`) or finishes (`false`).
    /// While active and throughout `playbackCooldownMs` afterwards, all microphone PCM and transcripts are dropped.
    public func setPlaybackActive(_ active: Bool, now: Date = Date()) {
        lock.withLock {
            playbackActive = active
            if active {
                cooldownUntil = nil
                clearVADLocked()
            } else {
                let cooldown = Double(config.playbackCooldownMs) / 1000.0
                cooldownUntil = cooldown > 0 ? now.addingTimeInterval(cooldown) : nil
                clearVADLocked()
            }
        }
    }

    public func isPlaybackSuppressed(at now: Date = Date()) -> Bool {
        lock.withLock { isSuppressedLocked(at: now) }
    }

    private func isSuppressedLocked(at now: Date) -> Bool {
        if playbackActive { return true }
        if let cooldownUntil, now < cooldownUntil { return true }
        return false
    }

    // MARK: - Front-End Energy VAD (16 kHz Mono Int16 LE PCM)

    /// Feeds a 16 kHz mono Int16 LE PCM chunk through the RMS energy VAD.
    /// - Returns a complete segmented speech PCM buffer ready for local ASR when an utterance ends,
    ///   or `nil` during silence / ongoing speech / TTS suppression.
    public func processPCM16k(_ pcm: Data, now: Date = Date()) -> Data? {
        let alignedCount = pcm.count - (pcm.count % 2)
        guard alignedCount >= 2 else { return nil }
        let chunk = alignedCount == pcm.count ? pcm : pcm.prefix(alignedCount)
        let energy = SatelliteAudio.rmsEnergy(chunk)
        let chunkMs = max(1, chunk.count / Self.bytesPerMillisecond)

        return lock.withLock {
            if isSuppressedLocked(at: now) {
                clearVADLocked()
                return nil
            }

            if energy >= config.vadEnergyThreshold {
                vadActive = true
                trailingSilenceMs = 0
                speechBuffer.append(chunk)
                speechDurationMs += chunkMs
                if speechDurationMs >= config.maxSpeechMs {
                    let segment = speechBuffer
                    clearVADLocked()
                    return segment
                }
                return nil
            }

            guard vadActive else {
                // Idle silence: never allocate or trigger ASR.
                return nil
            }

            speechBuffer.append(chunk)
            trailingSilenceMs += chunkMs
            if trailingSilenceMs >= config.silenceTailMs {
                let valid = speechDurationMs >= config.minSpeechMs
                let segment = valid ? speechBuffer : nil
                clearVADLocked()
                return segment
            }
            return nil
        }
    }

    /// Flushes any accumulated active speech segment (e.g., when a stream closes).
    public func flushVAD(now: Date = Date()) -> Data? {
        lock.withLock {
            guard !isSuppressedLocked(at: now), vadActive, speechDurationMs >= config.minSpeechMs else {
                clearVADLocked()
                return nil
            }
            let segment = speechBuffer
            clearVADLocked()
            return segment
        }
    }

    private func clearVADLocked() {
        vadActive = false
        speechBuffer.removeAll(keepingCapacity: false)
        speechDurationMs = 0
        trailingSilenceMs = 0
    }

    // MARK: - Wake Word Matching & State Machine

    /// Evaluates a local ASR transcript against the wake word list and state machine.
    public func evaluateTranscript(_ rawTranscript: String, now: Date = Date()) -> WakeWordEvent {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignored }

        return lock.withLock {
            if isSuppressedLocked(at: now) {
                return .ignored
            }

            if case .listeningCommand(let expiresAt) = internalState, now >= expiresAt {
                internalState = .idle
            }

            switch internalState {
            case .listeningCommand:
                internalState = .idle
                // Strip any repeated wake prefix if the user said it again.
                if let match = Self.matchWakePrefix(in: trimmed, patterns: normalizedPatterns) {
                    let remainder = match.remainder
                    if remainder.isEmpty || Self.wakeOnlyFillers.contains(Self.compactNormalized(remainder)) {
                        let nextExpiry = now.addingTimeInterval(config.commandTimeoutSeconds)
                        internalState = .listeningCommand(expiresAt: nextExpiry)
                        return .wakeAcknowledged(wakeWord: match.matchedPattern)
                    }
                    return .command(remainder)
                }
                let cleaned = Self.stripLeadingConnectors(trimmed)
                guard !cleaned.isEmpty else { return .ignored }
                return .command(cleaned)

            case .idle, .suppressed:
                guard let match = Self.matchWakePrefix(in: trimmed, patterns: normalizedPatterns) else {
                    return .ignored
                }
                let remainder = match.remainder
                let compactRemainder = Self.compactNormalized(remainder)
                if remainder.isEmpty || Self.wakeOnlyFillers.contains(compactRemainder) {
                    let expiresAt = now.addingTimeInterval(config.commandTimeoutSeconds)
                    internalState = .listeningCommand(expiresAt: expiresAt)
                    return .wakeAcknowledged(wakeWord: match.matchedPattern)
                }
                internalState = .idle
                return .command(remainder)
            }
        }
    }

    // MARK: - Normalization & Prefix Stripping

    private struct WakeMatch {
        let matchedPattern: String
        let remainder: String
    }

    private static func compilePatterns(from userWakeWords: [String]) -> [String] {
        var set = Set<String>()
        for word in userWakeWords {
            let norm = compactNormalized(word)
            if !norm.isEmpty { set.insert(norm) }
        }
        for variant in builtinHomophones {
            let norm = compactNormalized(variant)
            if !norm.isEmpty { set.insert(norm) }
        }
        // Longest patterns first so "嘿jarvis" matches before "jarvis" and "你好贾维斯" before "贾维斯".
        return set.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    static func compactNormalized(_ text: String) -> String {
        let noise = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        let lower = text.lowercased()
        let scalars = lower.unicodeScalars.filter { !noise.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func matchWakePrefix(in raw: String, patterns: [String]) -> WakeMatch? {
        let compact = compactNormalized(raw)
        guard !compact.isEmpty else { return nil }
        guard let matched = patterns.first(where: { compact.hasPrefix($0) }) else {
            return nil
        }

        // Walk the original string and consume exactly `matched.count` non-noise characters
        // so punctuation/casing in the user's command remainder is cleanly preserved.
        let noise = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        var consumed = 0
        var idx = raw.startIndex
        while idx < raw.endIndex, consumed < matched.count {
            let ch = raw[idx]
            let nonNoiseCount = ch.unicodeScalars.filter { !noise.contains($0) }.count
            if nonNoiseCount > 0 {
                consumed += nonNoiseCount
            }
            idx = raw.index(after: idx)
        }
        let tail = String(raw[idx...])
        let remainder = stripLeadingConnectors(tail)
        return WakeMatch(matchedPattern: matched, remainder: remainder)
    }

    private static func stripLeadingConnectors(_ text: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ",，。.!！?？:：;；、~～-—"))
        return text.trimmingCharacters(in: trimSet)
    }
}

// MARK: - Satellite Mic Offline Wake Closed-Loop Driver

/// Connects a hardware/living-room 16kHz PCM satellite stream through `WakeWordEngine` -> local ASR -> command handler,
/// with automatic TTS playback suppression and zero cloud network access.
public actor SatelliteWakeLoop {
    public typealias CommandHandler = @Sendable (String) async -> String?

    private let engine: WakeWordEngine
    private let asr: any LocalASRProvider
    private let onWakeAcknowledged: (@Sendable (String) async -> Void)?
    private let onCommand: CommandHandler

    public init(
        engine: WakeWordEngine,
        asr: any LocalASRProvider,
        onWakeAcknowledged: (@Sendable (String) async -> Void)? = nil,
        onCommand: @escaping CommandHandler
    ) {
        self.engine = engine
        self.asr = asr
        self.onWakeAcknowledged = onWakeAcknowledged
        self.onCommand = onCommand
    }

    /// Feeds a 16kHz mono Int16 LE PCM chunk from a satellite mic.
    /// Returns the resulting `WakeWordEvent` if a complete speech segment was evaluated, or `nil` otherwise.
    @discardableResult
    public func ingestPCM16k(_ pcm: Data, now: Date = Date()) async throws -> WakeWordEvent? {
        guard let segment = engine.processPCM16k(pcm, now: now) else {
            return nil
        }
        return try await evaluateSegment(segment, now: now)
    }

    /// Flushes any remaining speech segment at end-of-stream.
    @discardableResult
    public func finishStream(now: Date = Date()) async throws -> WakeWordEvent? {
        guard let segment = engine.flushVAD(now: now) else {
            return nil
        }
        return try await evaluateSegment(segment, now: now)
    }

    private func evaluateSegment(_ segment: Data, now: Date) async throws -> WakeWordEvent {
        let transcript = try await asr.transcribe(pcm16k: segment, language: "zh", prompt: nil)
        let event = engine.evaluateTranscript(transcript, now: now)
        switch event {
        case .wakeAcknowledged(let word):
            await onWakeAcknowledged?(word)
        case .command(let cmd):
            engine.setPlaybackActive(true, now: now)
            _ = await onCommand(cmd)
            engine.setPlaybackActive(false, now: Date())
        case .timeoutReturnedToIdle, .ignored:
            break
        }
        return event
    }
}
