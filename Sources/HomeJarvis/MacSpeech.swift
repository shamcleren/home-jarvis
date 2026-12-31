import AVFoundation
import Foundation
import NaturalLanguage

/// Lightweight native macOS speech synthesizer for local (non-Realtime) Mac replies.
@MainActor final class MacSpeech: NSObject, @preconcurrency AVSpeechSynthesizerDelegate {
    var onSpeakingChanged: ((Bool) -> Void)?
    private(set) var isSpeaking = false {
        didSet {
            if oldValue != isSpeaking { onSpeakingChanged?(isSpeaking) }
        }
    }

    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, rate: Double = 1.0) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()

        let utterance = AVSpeechUtterance(string: trimmed)
        let clamped = Float(max(0.5, min(2.0, rate)))
        let base = AVSpeechUtteranceDefaultSpeechRate
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, base * clamped))
        utterance.pitchMultiplier = 1.0

        let lang = Self.detectLanguage(for: trimmed)
        utterance.voice = Self.bestVoice(forPrefix: lang) ?? AVSpeechSynthesisVoice(language: lang)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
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
