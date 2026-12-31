import AVFoundation
import Foundation
import Speech

public struct Utterance: Sendable {
    public let text: String
    public let scores: [Double]

    private static let minimum = 0.55
    private static let average = 0.85
    public var confidenceSummary: String {
        guard let low = scores.min() else { return "无置信分数" }
        return String(format: "最低 %.3f（阈值 %.2f），平均 %.3f（阈值 %.2f）",
                      low, Self.minimum, scores.reduce(0, +) / Double(scores.count), Self.average)
    }

    public var hasSpeech: Bool { text.contains { $0.isLetter || $0.isNumber } }
    public var cloudSummary: String {
        guard let low = scores.min() else { return "无置信分数" }
        return String(format:"最低 %.3f · 平均 %.3f", low, scores.reduce(0,+) / Double(scores.count))
    }

    public var clear: Bool {
        guard !text.isEmpty, !scores.isEmpty, scores.allSatisfy({ (Self.minimum...1).contains($0) }) else {
            return false
        }
        return scores.reduce(0, +) / Double(scores.count) >= Self.average
    }
}

public enum Mandarin {
    public static var ready: Bool {
        get async {
            guard SpeechTranscriber.isAvailable else { return false }
            return await SpeechTranscriber.installedLocales.contains { $0.identifier == "zh_CN" }
        }
    }

    public static func install() async throws {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier:"zh_CN"))
        else { throw Problem.message("此 Mac 不支持设备端普通话识别") }
        let module = SpeechTranscriber(locale:locale, transcriptionOptions:[], reportingOptions:[], attributeOptions:[])
        if let request = try await AssetInventory.assetInstallationRequest(supporting:[module]) {
            try await request.downloadAndInstall()
        }
        guard await ready else { throw Problem.message("未检测到普通话模型，请检查网络和可用空间后重试") }
    }

    // 16 kHz, one channel, signed 16-bit little-endian PCM. No recording file.
    public static func hear(_ pcm: Data) async throws -> Utterance {
        let (stream,input) = AsyncThrowingStream<Data,Error>.makeStream()
        input.yield(pcm)
        input.finish()
        return try await hear(stream,partial:nil)
    }

    private static func buffer(_ pcm:Data) throws -> AVAudioPCMBuffer {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(pcm.count / 2)),
              let samples = buffer.int16ChannelData?[0] else { throw Problem.message("音频长度或格式错误") }
        buffer.frameLength = buffer.frameCapacity
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
        return buffer
    }

    public typealias Partial = @MainActor @Sendable (String) async -> Void
    public static func hear(_ chunks:AsyncThrowingStream<Data,Error>, partial:Partial?) async throws -> Utterance {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.installedLocales.first(where: { $0.identifier == "zh_CN" })
        else { throw Problem.message("设备端普通话模型不可用") }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: partial == nil ? [] : [.volatileResults,.fastResults], attributeOptions: [.transcriptionConfidence])
        // The phone already sends the transcriber's native 16 kHz PCM format.
        // Confirm the selected speech asset accepts it before starting a stream.
        guard let format = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:16000, channels:1, interleaved:false),
              await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module],considering:format) == format
        else { throw Problem.message("当前语音模型不支持 16 kHz 单声道输入") }
        let engine = SpeechAnalyzer(modules: [module])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        try await engine.start(inputSequence: stream)
        let result = Task {
            var text = ""
            var scores = [Double]()
            var last = ""
            for try await piece in module.results {
                let live = text + String(piece.text.characters)
                if live != last, !live.isEmpty { await partial?(live); last = live }
                guard piece.isFinal else { continue }
                text = live
                for run in piece.text.runs {
                    if piece.text[run.range].characters.contains(where: { $0.isLetter || $0.isNumber }) {
                        scores.append(run.transcriptionConfidence ?? 0)
                    }
                }
            }
            return Utterance(text: text, scores: scores)
        }
        do {
            var count = 0
            for try await pcm in chunks {
                try Task.checkCancellation()
                count += pcm.count
                guard count <= 384000 else { throw Problem.message("音频长度或格式错误") }
                input.yield(AnalyzerInput(buffer:try buffer(pcm)))
            }
            guard count >= 8000 else { throw Problem.message("音频长度或格式错误") }
            input.finish()
            try await engine.finalizeAndFinishThroughEndOfInput()
            return try await result.value
        } catch {
            input.finish()
            result.cancel()
            await engine.cancelAndFinishNow()
            throw error
        }
    }
}
