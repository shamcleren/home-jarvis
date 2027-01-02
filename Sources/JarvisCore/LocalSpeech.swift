import Foundation

/// Validated base endpoint for an OpenAI-compatible local or remote speech service (ASR / TTS).
/// Accepts loopback `http://` or any `https://`, normalizes empty paths to `/v1`,
/// and rejects credentials, query strings, fragments, path traversal, and full endpoint suffixes.
public struct SpeechServiceEndpoint: Equatable, Sendable {
    public let baseURL: URL
    public let isLoopback: Bool

    public var isLAN: Bool { DataPolicy.isLANHost(baseURL.host ?? "") }
    public var transcriptionsURL: URL { baseURL.appending(path: "audio/transcriptions") }
    public var speechURL: URL { baseURL.appending(path: "audio/speech") }
    public var keychainService: String { "local.homejarvis.mac.speech." + baseURL.absoluteString }

    public func isAllowed(by policy: DataPolicy, allowLAN: Bool = false) -> Bool {
        policy.allowsSpeechEndpoint(self, allowLAN: allowLAN)
    }

    public func validate(against policy: DataPolicy, allowLAN: Bool = false) throws {
        try policy.validateSpeechEndpoint(self, allowLAN: allowLAN)
    }

    public func keychainService(role: String) -> String {
        let normalizedRole = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedRole.isEmpty else { return keychainService }
        return "local.homejarvis.mac.speech.\(normalizedRole)." + baseURL.absoluteString
    }

    public init(_ address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var parts = URLComponents(string: trimmed, encodingInvalidCharacters: false),
              let rawHost = parts.host, !rawHost.isEmpty,
              let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? (scheme == "https" ? 443 : 80)) else {
            throw Problem.message("请填写语音服务基础地址，不要包含账号、密码、查询参数或片段")
        }

        let host = rawHost.lowercased()
        isLoopback = DataPolicy.isLoopbackHost(host)
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            throw Problem.message("仅本机回环地址可使用 HTTP，其他语音服务请使用 HTTPS")
        }

        let encodedSegments = parts.percentEncodedPath.lowercased().split(separator: "/")
        let decodedSegments = parts.path.split(separator: "/")
        let hasTraversal = encodedSegments.contains(where: Self.isTraversalSegment)
            || decodedSegments.contains(where: Self.isTraversalSegment)
            || parts.percentEncodedPath.lowercased().contains("%2f")
            || parts.percentEncodedPath.lowercased().contains("%5c")
            || parts.path.contains("\\")
        guard !hasTraversal else {
            throw Problem.message("语音服务地址包含非法路径跳转，请填写有效的 API 基础地址")
        }

        let normalizedPath = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedPath.hasSuffix("audio/transcriptions"),
              !normalizedPath.hasSuffix("audio/speech") else {
            throw Problem.message("请填写 API 基础地址（例如 http://127.0.0.1:8080/v1），不要包含接口路径")
        }

        parts.scheme = scheme
        parts.host = host
        parts.path = normalizedPath.isEmpty ? "/v1" : "/" + normalizedPath
        guard let url = parts.url else {
            throw Problem.message("语音服务地址无效")
        }
        baseURL = url
    }

    private static func isTraversalSegment(_ segment: Substring) -> Bool {
        segment == "." || segment == ".."
            || segment == "%2e" || segment == "%2e%2e"
            || segment == ".%2e" || segment == "%2e."
    }
}

// MARK: - Audio Codec & Resampling Helpers

/// Pure Swift 16-bit little-endian PCM / RIFF-WAVE codec and linear resampler.
public enum LocalAudioCodec {
    public static let asrSampleRate = 16_000
    public static let ttsSampleRate = 24_000
    public static let defaultTTSFrameBytes = 1_920 // 40 ms @ 24 kHz mono Int16
    public static let minimumTTSFrameBytes = 960   // 20 ms @ 24 kHz mono Int16

    private static let riffMagic: [UInt8] = [0x52, 0x49, 0x46, 0x46] // "RIFF"
    private static let waveMagic: [UInt8] = [0x57, 0x41, 0x56, 0x45] // "WAVE"
    private static let fmtMagic: [UInt8]  = [0x66, 0x6D, 0x74, 0x20] // "fmt "
    private static let dataMagic: [UInt8] = [0x64, 0x61, 0x74, 0x61] // "data"
    // KSDATAFORMAT_SUBTYPE_PCM GUID: 00000001-0000-0010-8000-00aa00389b71
    private static let extensiblePCMSubtype: [UInt8] = [
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71
    ]

    /// Returns true if `data` starts with the 4-byte `"RIFF"` signature.
    public static func startsWithRIFF(_ data: Data) -> Bool {
        data.count >= 4 && data.prefix(4).elementsEqual(riffMagic)
    }

    /// Wraps raw signed 16-bit little-endian PCM bytes in a standard 44-byte RIFF/WAVE header.
    public static func encodeWAV(pcm: Data, sampleRate: Int = 16_000, channels: Int = 1) -> Data {
        let rate = max(1, sampleRate)
        let ch = max(1, min(2, channels))
        let blockAlign = ch * 2
        let alignedCount = pcm.count - (pcm.count % blockAlign)
        let payload = alignedCount == pcm.count ? pcm : pcm.prefix(alignedCount)

        let byteRate = UInt32(rate * blockAlign)
        let dataSize = UInt32(min(payload.count, Int(UInt32.max) - 36))
        let riffSize = UInt32(36) &+ dataSize

        var header = Data()
        header.reserveCapacity(44 + payload.count)
        header.append(contentsOf: riffMagic)
        appendLE(riffSize, to: &header)
        header.append(contentsOf: waveMagic)
        header.append(contentsOf: fmtMagic)
        appendLE(UInt32(16), to: &header)           // PCM fmt chunk size
        appendLE(UInt16(1), to: &header)            // AudioFormat = 1 (linear PCM)
        appendLE(UInt16(ch), to: &header)           // NumChannels
        appendLE(UInt32(rate), to: &header)         // SampleRate
        appendLE(byteRate, to: &header)             // ByteRate
        appendLE(UInt16(blockAlign), to: &header)   // BlockAlign
        appendLE(UInt16(16), to: &header)           // BitsPerSample
        header.append(contentsOf: dataMagic)
        appendLE(dataSize, to: &header)
        header.append(payload)
        return header
    }

    /// Decodes a 16-bit PCM RIFF/WAVE payload (mono or stereo, 8–192 kHz) into 24 kHz mono Int16 LE PCM.
    public static func decodeWAVToPCM24k(_ wav: Data) throws -> Data {
        guard wav.count >= 44,
              wav.prefix(4).elementsEqual(riffMagic),
              wav[wav.startIndex + 8 ..< wav.startIndex + 12].elementsEqual(waveMagic) else {
            throw Problem.message("WAV 音频头部无效")
        }

        let bytes = [UInt8](wav)
        var offset = 12
        var sampleRate: Int?
        var channels: Int?
        var bitsPerSample: Int?
        var pcmPayload: Data?

        while offset + 8 <= bytes.count {
            let chunkID = Array(bytes[offset ..< offset + 4])
            let rawChunkSize = Int(readUInt32LE(bytes, at: offset + 4))
            offset += 8

            if chunkID == fmtMagic {
                guard rawChunkSize >= 16, offset + rawChunkSize <= bytes.count else {
                    throw Problem.message("WAV 格式块损坏")
                }
                let audioFormat = readUInt16LE(bytes, at: offset)
                let numChannels = Int(readUInt16LE(bytes, at: offset + 2))
                let rate = Int(readUInt32LE(bytes, at: offset + 4))
                let bits = Int(readUInt16LE(bytes, at: offset + 14))

                let isPCM: Bool
                if audioFormat == 1 {
                    isPCM = true
                } else if audioFormat == 0xFFFE, rawChunkSize >= 40 {
                    isPCM = Array(bytes[offset + 24 ..< offset + 40]) == extensiblePCMSubtype
                } else {
                    isPCM = false
                }
                guard isPCM else {
                    throw Problem.message("仅支持 16-bit PCM 编码的 WAV 音频")
                }
                guard numChannels == 1 || numChannels == 2 else {
                    throw Problem.message("仅支持单声道或双声道 WAV 音频")
                }
                guard bits == 16 else {
                    throw Problem.message("仅支持 16-bit 位深的 WAV 音频")
                }
                guard (8_000...192_000).contains(rate) else {
                    throw Problem.message("WAV 采样率超出支持范围（\(rate) Hz）")
                }
                sampleRate = rate
                channels = numChannels
                bitsPerSample = bits
            } else if chunkID == dataMagic {
                let remaining = bytes.count - offset
                // Streaming WAV servers often write 0, 0x7FFFFFFF, or 0xFFFFFFFF for unknown length.
                let actualSize: Int
                if rawChunkSize == 0 || rawChunkSize == 0x7FFF_FFFF || UInt32(truncatingIfNeeded: rawChunkSize) == UInt32.max || rawChunkSize > remaining {
                    actualSize = remaining
                } else {
                    actualSize = rawChunkSize
                }
                pcmPayload = Data(bytes[offset ..< offset + actualSize])
                break
            }

            // RIFF chunks are word-aligned (padded with 1 byte if chunk size is odd).
            let advance = rawChunkSize + (rawChunkSize & 1)
            guard advance >= 0, offset + advance <= bytes.count else { break }
            offset += advance
        }

        guard let rate = sampleRate, let ch = channels, bitsPerSample == 16, let rawPCM = pcmPayload else {
            throw Problem.message("WAV 音频缺少必要的格式或数据块")
        }

        let frameBytes = ch * 2
        let usableCount = rawPCM.count - (rawPCM.count % frameBytes)
        guard usableCount >= frameBytes else {
            throw Problem.message("WAV 音频不包含有效 PCM 采样")
        }

        let mono: Data
        if ch == 1 {
            mono = usableCount == rawPCM.count ? rawPCM : Data(rawPCM.prefix(usableCount))
        } else {
            mono = downmixStereoInt16ToMono(rawPCM, byteCount: usableCount)
        }
        return resampleInt16Mono(mono, fromRate: rate, toRate: ttsSampleRate)
    }

    /// Linearly resamples mono signed 16-bit little-endian PCM between sample rates.
    public static func resampleInt16Mono(_ pcm: Data, fromRate: Int, toRate: Int) -> Data {
        guard fromRate > 0, toRate > 0 else { return Data() }
        let inputSamples = pcm.count / 2
        guard inputSamples > 0 else { return Data() }

        let alignedBytes = inputSamples * 2
        if fromRate == toRate {
            return alignedBytes == pcm.count ? pcm : Data(pcm.prefix(alignedBytes))
        }

        let source: [Int16] = pcm.withUnsafeBytes { raw in
            var result = [Int16]()
            result.reserveCapacity(inputSamples)
            for i in 0..<inputSamples {
                let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                result.append(Int16(littleEndian: sample))
            }
            return result
        }

        let ratio = Double(fromRate) / Double(toRate)
        let outputSamples = max(1, Int((Double(inputSamples) * Double(toRate) / Double(fromRate)).rounded()))
        var output = Data()
        output.reserveCapacity(outputSamples * 2)

        for outIndex in 0..<outputSamples {
            let srcPos = Double(outIndex) * ratio
            let idx0 = min(Int(srcPos), inputSamples - 1)
            let idx1 = min(idx0 + 1, inputSamples - 1)
            let frac = srcPos - Double(idx0)
            let s0 = Double(source[idx0])
            let s1 = Double(source[idx1])
            let interpolated = (s0 + (s1 - s0) * frac).rounded()
            let clamped = Int16(max(Double(Int16.min), min(Double(Int16.max), interpolated)))
            appendLE(clamped, to: &output)
        }
        return output
    }

    /// Splits 24 kHz mono Int16 PCM into guaranteed even-aligned slices for `StreamFrame.audioDown` / `VoiceEngine`.
    public static func chunkPCM24k(_ pcm: Data, frameBytes: Int = defaultTTSFrameBytes) -> [Data] {
        let step = max(2, frameBytes - (frameBytes % 2))
        let alignedTotal = pcm.count - (pcm.count % 2)
        guard alignedTotal >= 2 else { return [] }

        var chunks = [Data]()
        chunks.reserveCapacity((alignedTotal + step - 1) / step)
        var offset = pcm.startIndex
        let end = pcm.startIndex + alignedTotal
        while offset < end {
            let next = min(offset + step, end)
            chunks.append(Data(pcm[offset..<next]))
            offset = next
        }
        return chunks
    }

    private static func downmixStereoInt16ToMono(_ stereo: Data, byteCount: Int) -> Data {
        let frames = byteCount / 4
        var mono = Data()
        mono.reserveCapacity(frames * 2)
        stereo.withUnsafeBytes { raw in
            for i in 0..<frames {
                let left = Int32(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self)))
                let right = Int32(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self)))
                let avg = Int16((left + right) / 2)
                appendLE(avg, to: &mono)
            }
        }
        return mono
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

// MARK: - Local ASR Provider & OpenAI-Compatible Adapter

public protocol LocalASRProvider: Sendable {
    func transcribe(pcm16k: Data, language: String) async throws -> String
    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String
    func probe() async throws -> String
    func prewarm(timeoutSeconds: TimeInterval) async
}

public extension LocalASRProvider {
    func transcribe(pcm16k: Data) async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: "zh", prompt: nil)
    }

    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: language)
    }

    func prewarm(timeoutSeconds: TimeInterval = 1.2) async {}
}

/// Adapter for OpenAI-compatible `/v1/audio/transcriptions` services
/// (e.g. whisper.cpp, faster-whisper-server / Speaches, SenseVoice, vLLM, LocalAI).
public struct OpenAICompatibleASR: LocalASRProvider, Sendable {
    public static let maxResponseBytes = 262_144          // 256 KB
    public static let maxAudioBytes = 32 * 1024 * 1024    // 32 MB (~17 min @ 16 kHz mono Int16)
    public static let probeSilenceBytes = 16_000          // 0.5 s @ 16 kHz mono Int16
    public static let prewarmSilenceBytes = 3_200         // 100 ms @ 16 kHz mono Int16

    public let endpoint: SpeechServiceEndpoint
    public let model: String
    public let defaultLanguage: String
    private let key: String
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private let transport: CloudBrain.Transport?

    public init(
        endpoint: SpeechServiceEndpoint,
        model: String,
        key: String = "",
        language: String = "zh",
        policy: DataPolicy? = nil,
        allowLAN: Bool = false,
        transport: CloudBrain.Transport? = nil
    ) throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLang = rawLang.isEmpty ? "zh" : rawLang

        guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("请填写有效的语音识别模型名称")
        }
        guard !token.contains(where: \.isWhitespace),
              !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("语音识别服务的 API Key 格式无效")
        }
        guard !resolvedLang.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !resolvedLang.contains("\"") else {
            throw Problem.message("语音识别语言参数无效")
        }
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }

        self.endpoint = endpoint
        self.model = name
        self.defaultLanguage = resolvedLang
        self.key = token
        self.policy = policy
        self.allowLAN = allowLAN
        self.transport = transport
    }

    public func transcribe(pcm16k: Data, language: String = "zh") async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: language, prompt: nil)
    }

    public func transcribe(pcm16k: Data, language: String = "zh", prompt: String?) async throws -> String {
        try await sendTranscription(pcm16k: pcm16k, language: language, prompt: prompt, allowEmptyText: false)
    }

    /// Sends 0.5 s of synthetic 16 kHz silence to verify HTTP 200 reachability without sending real user speech.
    public func probe() async throws -> String {
        try Task.checkCancellation()
        let silence = Data(count: Self.probeSilenceBytes)
        let start = ContinuousClock.now
        let text = try await sendTranscription(pcm16k: silence, language: defaultLanguage, prompt: nil, allowEmptyText: true)
        try Task.checkCancellation()
        let ms = Self.elapsedMilliseconds(since: start)
        if text.isEmpty {
            return "语音识别测试通过 · \(model) · \(ms) ms"
        }
        let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
        return "语音识别测试通过 · \(model) · \(ms) ms · \(preview)"
    }

    /// Best-effort lightweight 100 ms silence warm-up sent while the user is speaking so macOS pages
    /// swapped-out whisper-server weights back into RAM before `commitTalk`. Never throws and strictly
    /// enforces `DataPolicy` and a hard <= 1.2 s timeout.
    public func prewarm(timeoutSeconds: TimeInterval = 1.2) async {
        guard !Task.isCancelled else { return }
        if let policy {
            guard (try? endpoint.validate(against: policy, allowLAN: allowLAN)) != nil else { return }
        }
        let clampedTimeout = min(1.2, max(0.2, timeoutSeconds))
        let silence = Data(count: Self.prewarmSilenceBytes)
        _ = try? await sendTranscription(
            pcm16k: silence,
            language: defaultLanguage,
            prompt: nil,
            allowEmptyText: true,
            timeoutInterval: clampedTimeout
        )
    }

    private func sendTranscription(
        pcm16k: Data,
        language: String,
        prompt: String?,
        allowEmptyText: Bool,
        timeoutInterval: TimeInterval = 30
    ) async throws -> String {
        try Task.checkCancellation()
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }
        guard !pcm16k.isEmpty, pcm16k.count.isMultiple(of: 2), pcm16k.count <= Self.maxAudioBytes else {
            throw Problem.message("待识别音频长度或格式无效")
        }

        let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLang = trimmedLang.isEmpty ? defaultLanguage : trimmedLang
        guard !resolvedLang.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !resolvedLang.contains("\"") else {
            throw Problem.message("语音识别语言参数无效")
        }

        let sanitizedPrompt = Self.sanitizePrompt(prompt)
        let wav = LocalAudioCodec.encodeWAV(pcm: pcm16k, sampleRate: LocalAudioCodec.asrSampleRate, channels: 1)
        let boundary = "HomeJarvisBoundary-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            model: model,
            language: resolvedLang,
            prompt: sanitizedPrompt,
            wavData: wav
        )

        var request = URLRequest(url: endpoint.transcriptionsURL, timeoutInterval: timeoutInterval)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let data = try await SpeechHTTP.fetch(request, transport: transport)
        try Task.checkCancellation()
        return try Self.parseTranscriptionResponse(data, allowEmptyText: allowEmptyText)
    }

    private static func sanitizePrompt(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(240))
    }

    private static func buildMultipartBody(
        boundary: String,
        model: String,
        language: String,
        prompt: String?,
        wavData: Data
    ) -> Data {
        var body = Data()
        body.reserveCapacity(wavData.count + 512)

        func appendField(_ name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField("model", value: model)
        appendField("language", value: language)
        appendField("response_format", value: "json")
        if let prompt, !prompt.isEmpty {
            appendField("prompt", value: prompt)
        }

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    private static func parseTranscriptionResponse(_ data: Data, allowEmptyText: Bool) throws -> String {
        guard data.count <= maxResponseBytes else {
            throw Problem.message("语音识别返回内容过大，已拒绝")
        }

        let rawText: String
        if let json = try? JSONSerialization.jsonObject(with: data) {
            guard let root = json as? [String: Any] else {
                throw Problem.message("语音识别返回格式无效")
            }
            if let errorValue = root["error"], !(errorValue is NSNull) {
                throw Problem.message("语音识别服务返回错误")
            }
            guard let text = root["text"] as? String else {
                throw Problem.message("语音识别返回缺少文本字段")
            }
            rawText = text
        } else {
            guard let plain = String(data: data, encoding: .utf8) else {
                throw Problem.message("语音识别返回内容无法解码")
            }
            let trimmedPlain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            // Reject truncated/malformed JSON objects instead of surfacing them as speech.
            if trimmedPlain.hasPrefix("{") || trimmedPlain.hasPrefix("[") {
                throw Problem.message("语音识别返回 JSON 格式损坏")
            }
            rawText = plain
        }

        guard !containsIllegalControlCharacter(rawText) else {
            throw Problem.message("语音识别结果包含非法控制字符")
        }

        let normalized = rawText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        if normalized.isEmpty && !allowEmptyText {
            throw Problem.message("未识别到有效语音内容")
        }
        return normalized
    }

    private static func containsIllegalControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            guard CharacterSet.controlCharacters.contains(scalar) else { return false }
            return scalar != "\n" && scalar != "\r" && scalar != "\t"
        }
    }

    fileprivate static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = start.duration(to: .now).components
        return max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Local TTS Provider & OpenAI-Compatible Adapter

public protocol LocalTTSProvider: Sendable {
    /// Streams 24 kHz mono signed 16-bit little-endian PCM chunks ready for `StreamFrame.audioDown` / `VoiceEngine`.
    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error>
    func probe() async throws -> String
    /// Stable namespace isolating cached 24 kHz PCM by endpoint, model, voice, and speed.
    var ttsCacheNamespace: String { get }
}

public extension LocalTTSProvider {
    var ttsCacheNamespace: String {
        String(reflecting: Self.self)
    }
}

/// Thread-safe in-memory LRU cache for short 24 kHz mono Int16 PCM phrases (e.g. Ack-First fillers & crisp replies).
///
/// Keyed by `(cacheNamespace, trimmedText)` so switching endpoint, model, voice, or speed never serves stale audio.
/// Bounded by both entry count (`maxEntries`, default 64) and total PCM byte size (`maxTotalBytes`, default 16 MiB),
/// and restricted to short phrases (`text.count <= maxTextLength`, default 28).
public final class LocalTTSAudioCache: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public let cacheNamespace: String
        public let text: String

        public init(cacheNamespace: String, text: String) {
            self.cacheNamespace = cacheNamespace
            self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public static let defaultMaxEntries = 64
    public static let defaultMaxTotalBytes = 16 * 1024 * 1024 // 16 MiB
    public static let defaultMaxTextLength = 28

    public static func makeNamespace(
        endpoint: String,
        model: String,
        voice: String,
        speed: Double
    ) -> String {
        let normalizedSpeed = String(format: "%.2f", speed.isFinite ? speed : 1.0)
        return "\(endpoint)|\(model)|\(voice)|\(normalizedSpeed)"
    }

    public let maxEntries: Int
    public let maxTotalBytes: Int
    public let maxTextLength: Int

    private let lock = NSLock()
    private var storage = [Key: Data]()
    /// Ordered oldest (LRU, index 0) -> newest (MRU, last).
    private var lruOrder = [Key]()
    private var currentBytes = 0

    public init(
        maxEntries: Int = defaultMaxEntries,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxTextLength: Int = defaultMaxTextLength
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxTotalBytes = max(2, maxTotalBytes)
        self.maxTextLength = max(1, maxTextLength)
    }

    public var count: Int {
        lock.withLock { storage.count }
    }

    public var totalBytes: Int {
        lock.withLock { currentBytes }
    }

    public func canCache(text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= maxTextLength
    }

    public func contains(namespace: String, text: String) -> Bool {
        let key = Key(cacheNamespace: namespace, text: text)
        guard !key.text.isEmpty else { return false }
        return lock.withLock { storage[key] != nil }
    }

    /// Looks up cached 24 kHz PCM for `(namespace, text)` and promotes the entry to MRU on hit.
    public func get(namespace: String, text: String) -> Data? {
        let key = Key(cacheNamespace: namespace, text: text)
        guard !key.text.isEmpty else { return nil }
        return lock.withLock {
            guard let pcm = storage[key] else { return nil }
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
            lruOrder.append(key)
            return pcm
        }
    }

    /// Inserts or replaces a short-phrase 24 kHz PCM entry and evicts LRU entries to respect
    /// both `maxEntries` and `maxTotalBytes`.
    public func set(namespace: String, text: String, pcm24k: Data) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxTextLength,
              !pcm24k.isEmpty,
              pcm24k.count.isMultiple(of: 2),
              pcm24k.count <= maxTotalBytes else {
            return
        }
        let key = Key(cacheNamespace: namespace, text: trimmed)
        lock.withLock {
            if let existing = storage[key] {
                currentBytes -= existing.count
                if let idx = lruOrder.firstIndex(of: key) {
                    lruOrder.remove(at: idx)
                }
            }
            storage[key] = pcm24k
            lruOrder.append(key)
            currentBytes += pcm24k.count

            while (storage.count > maxEntries || currentBytes > maxTotalBytes), !lruOrder.isEmpty {
                let oldest = lruOrder.removeFirst()
                if let removed = storage.removeValue(forKey: oldest) {
                    currentBytes -= removed.count
                }
            }
        }
    }

    public func removeAll() {
        lock.withLock {
            storage.removeAll(keepingCapacity: false)
            lruOrder.removeAll(keepingCapacity: false)
            currentBytes = 0
        }
    }

    /// Returns a 0 ms streaming `AsyncThrowingStream` of 40 ms 24 kHz PCM frames on cache hit,
    /// checking cancellation before every yielded frame so barge-in stops with 0 residual bytes.
    public func cachedStream(
        namespace: String,
        text: String,
        frameBytes: Int = LocalAudioCodec.defaultTTSFrameBytes
    ) -> AsyncThrowingStream<Data, Error>? {
        guard let pcm = get(namespace: namespace, text: text) else { return nil }
        let slices = LocalAudioCodec.chunkPCM24k(pcm, frameBytes: frameBytes)
        guard !slices.isEmpty else { return nil }
        return AsyncThrowingStream { continuation in
            let feeder = Task {
                for slice in slices {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(slice)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                feeder.cancel()
            }
        }
    }
}

/// Adapter for OpenAI-compatible `/v1/audio/speech` services
/// (e.g. Kokoro-FastAPI, CosyVoice, Qwen3-TTS, Speaches, Piper-OpenAI).
public struct OpenAICompatibleTTS: LocalTTSProvider, Sendable {
    public enum ResponseFormat: String, CaseIterable, Codable, Sendable {
        case pcm = "pcm"
        case wav = "wav"
    }

    public typealias StreamTransport = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, Int)

    public static let maxInputLength = 4_096
    public static let maxWAVResponseBytes = 32 * 1024 * 1024 // 32 MB
    public static let probePhrase = "已就绪"

    public let endpoint: SpeechServiceEndpoint
    public let model: String
    public let voice: String
    public let speed: Double
    public let responseFormat: ResponseFormat
    private let key: String
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private let streamTransport: StreamTransport?

    public var ttsCacheNamespace: String {
        LocalTTSAudioCache.makeNamespace(
            endpoint: endpoint.baseURL.absoluteString,
            model: model,
            voice: voice,
            speed: speed
        )
    }

    public init(
        endpoint: SpeechServiceEndpoint,
        model: String,
        voice: String,
        speed: Double = 1.0,
        key: String = "",
        responseFormat: ResponseFormat = .pcm,
        policy: DataPolicy? = nil,
        allowLAN: Bool = false,
        transport: StreamTransport? = nil
    ) throws {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleanModel.isEmpty, !cleanModel.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("请填写有效的语音合成模型名称")
        }
        guard !cleanVoice.isEmpty, !cleanVoice.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("请填写有效的语音合成音色名称")
        }
        guard !cleanKey.contains(where: \.isWhitespace),
              !cleanKey.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("语音合成服务的 API Key 格式无效")
        }
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }

        self.endpoint = endpoint
        self.model = cleanModel
        self.voice = cleanVoice
        self.speed = speed.isFinite ? min(2.0, max(0.5, speed)) : 1.0
        self.responseFormat = responseFormat
        self.key = cleanKey
        self.policy = policy
        self.allowLAN = allowLAN
        self.streamTransport = transport
    }

    private struct SpeechRequestBody: Encodable {
        let model: String
        let input: String
        let voice: String
        let response_format: String
        let speed: Double
    }

    public func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let endpoint = self.endpoint
        let model = self.model
        let voice = self.voice
        let speed = self.speed
        let responseFormat = self.responseFormat
        let key = self.key
        let policy = self.policy
        let allowLAN = self.allowLAN
        let streamTransport = self.streamTransport

        return AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    try Task.checkCancellation()
                    if let policy {
                        try endpoint.validate(against: policy, allowLAN: allowLAN)
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed.count <= Self.maxInputLength,
                          !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t" }) else {
                        throw Problem.message("待合成文本无效")
                    }

                    let payload = SpeechRequestBody(
                        model: model,
                        input: trimmed,
                        voice: voice,
                        response_format: responseFormat.rawValue,
                        speed: speed
                    )
                    let bodyData = try JSONEncoder().encode(payload)

                    var request = URLRequest(url: endpoint.speechURL, timeoutInterval: 45)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if !key.isEmpty {
                        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
                    }
                    request.httpBody = bodyData

                    let upstream = try await SpeechHTTP.stream(request, transport: streamTransport)
                    try await Self.pumpAudio(
                        upstream: upstream,
                        requestedFormat: responseFormat,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let problem as Problem {
                    continuation.finish(throwing: problem)
                } catch {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: Problem.message("语音合成流中断，请检查服务状态"))
                    }
                }
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    /// Synthesizes `"已就绪"` and verifies non-empty, even-aligned 24 kHz PCM bytes are returned.
    public func probe() async throws -> String {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        var totalBytes = 0
        for try await chunk in synthesize(Self.probePhrase) {
            try Task.checkCancellation()
            guard chunk.count.isMultiple(of: 2) else {
                throw Problem.message("语音合成测试返回了未对齐的音频帧")
            }
            totalBytes += chunk.count
        }
        try Task.checkCancellation()
        guard totalBytes >= 2 else {
            throw Problem.message("语音合成测试未返回有效音频数据")
        }
        let ms = OpenAICompatibleASR.elapsedMilliseconds(since: start)
        return "语音合成测试通过 · \(model) / \(voice) · \(ms) ms · \(totalBytes) 字节"
    }

    private enum StreamMode {
        case detecting
        case rawPCM
        case wav
    }

    private static func pumpAudio(
        upstream: AsyncThrowingStream<Data, Error>,
        requestedFormat: ResponseFormat,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) async throws {
        var mode: StreamMode = .detecting
        var buffer = Data()
        var emittedBytes = 0

        for try await incoming in upstream {
            try Task.checkCancellation()
            guard !incoming.isEmpty else { continue }
            buffer.append(incoming)

            if mode == .detecting {
                guard buffer.count >= 4 else { continue }
                if LocalAudioCodec.startsWithRIFF(buffer) {
                    mode = .wav
                } else if requestedFormat == .wav {
                    throw Problem.message("语音合成服务返回的 WAV 音频格式无效")
                } else {
                    mode = .rawPCM
                }
            }

            switch mode {
            case .detecting:
                continue
            case .wav:
                guard buffer.count <= maxWAVResponseBytes else {
                    throw Problem.message("语音合成返回的 WAV 音频过大，已拒绝")
                }
            case .rawPCM:
                emittedBytes += try flushRawPCM(&buffer, final: false, continuation: continuation)
            }
        }

        try Task.checkCancellation()

        switch mode {
        case .detecting:
            if requestedFormat == .wav {
                throw Problem.message("语音合成服务未返回有效 WAV 音频数据")
            }
            emittedBytes += try flushRawPCM(&buffer, final: true, continuation: continuation)
        case .rawPCM:
            emittedBytes += try flushRawPCM(&buffer, final: true, continuation: continuation)
        case .wav:
            let pcm24k = try LocalAudioCodec.decodeWAVToPCM24k(buffer)
            let slices = LocalAudioCodec.chunkPCM24k(pcm24k, frameBytes: LocalAudioCodec.defaultTTSFrameBytes)
            for slice in slices {
                try Task.checkCancellation()
                continuation.yield(slice)
                emittedBytes += slice.count
            }
        }

        guard emittedBytes >= 2 else {
            throw Problem.message("语音合成服务未返回有效音频数据")
        }
    }

    private static func flushRawPCM(
        _ buffer: inout Data,
        final: Bool,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) throws -> Int {
        var emitted = 0
        let target = LocalAudioCodec.defaultTTSFrameBytes
        let minimum = LocalAudioCodec.minimumTTSFrameBytes

        while buffer.count >= target {
            try Task.checkCancellation()
            continuation.yield(Data(buffer.prefix(target)))
            buffer.removeFirst(target)
            emitted += target
        }

        if buffer.count >= minimum {
            try Task.checkCancellation()
            let evenCount = buffer.count - (buffer.count % 2)
            continuation.yield(Data(buffer.prefix(evenCount)))
            buffer.removeFirst(evenCount)
            emitted += evenCount
        }

        if final && buffer.count >= 2 {
            try Task.checkCancellation()
            let evenCount = buffer.count - (buffer.count % 2)
            continuation.yield(Data(buffer.prefix(evenCount)))
            buffer.removeFirst(evenCount)
            emitted += evenCount
        }

        return emitted
    }
}

// MARK: - Local TTS Presets

/// Curated local Chinese TTS presets for zero-dependency OpenAI-compatible speech endpoints
/// and native Apple system speech fallback.
public struct LocalTTSPreset: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let usesAppleSystem: Bool
    public let address: String
    public let model: String
    public let voice: String
    public let responseFormat: OpenAICompatibleTTS.ResponseFormat
    public let speed: Double
    public let note: String

    public static let kokoroXiaoxiao = LocalTTSPreset(
        id: "kokoro_zf_xiaoxiao",
        title: "Kokoro-FastAPI（标准普通话女声 zf_xiaoxiao）",
        usesAppleSystem: false,
        address: "http://127.0.0.1:8880/v1",
        model: "kokoro",
        voice: "zf_xiaoxiao",
        responseFormat: .pcm,
        speed: 1.0,
        note: "默认推荐（Mac mini 16 GiB 已实测）：Apache-2.0、支持流式 24kHz PCM，RSS ~600–880 MB、TTFB ~230–335 ms。"
    )

    public static let kokoroYunxi = LocalTTSPreset(
        id: "kokoro_zm_yunxi",
        title: "Kokoro-FastAPI（标准普通话男声 zm_yunxi）",
        usesAppleSystem: false,
        address: "http://127.0.0.1:8880/v1",
        model: "kokoro",
        voice: "zm_yunxi",
        responseFormat: .pcm,
        speed: 1.0,
        note: "Kokoro-82M 标准普通话男声，与 zf_xiaoxiao 共用同一本机 Kokoro-FastAPI 服务。"
    )

    public static let cosyVoice2 = LocalTTSPreset(
        id: "cosyvoice2_openai_bridge",
        title: "CosyVoice2 / 拟人口语中文（OpenAI 兼容桥接）",
        usesAppleSystem: false,
        address: "http://127.0.0.1:8881/v1",
        model: "cosyvoice2-0.5b",
        voice: "zh_female_natural",
        responseFormat: .pcm,
        speed: 1.0,
        note: "待实机验证候选：通过本机 OpenAI 兼容 /v1/audio/speech 桥接接入，可按实际服务调整端口与音色名。"
    )

    public static let qwen3TTSMLX = LocalTTSPreset(
        id: "qwen3_tts_mlx_audio",
        title: "Qwen3-TTS / MLX-Audio（Apple Silicon 本地）",
        usesAppleSystem: false,
        address: "http://127.0.0.1:8882/v1",
        model: "mlx-community/Qwen3-TTS",
        voice: "zh_female_warm",
        responseFormat: .pcm,
        speed: 1.0,
        note: "待实机验证候选：面向 Apple Silicon MLX-Audio 的 OpenAI 兼容服务模板，请按本机服务调整模型与音色名。"
    )

    public static let appleSystem = LocalTTSPreset(
        id: "apple_system_enhanced",
        title: "Apple 本机系统语音（需安装非 Siri 增强包）",
        usesAppleSystem: true,
        address: "",
        model: "",
        voice: "",
        responseFormat: .pcm,
        speed: 1.0,
        note: "macOS 对第三方签名 App 隐藏 Siri 音色，建议在「系统设置 → 辅助功能 → 朗读内容 → 系统声音」下载增强/优质中文包后启用。"
    )

    public static let recommended: LocalTTSPreset = .kokoroXiaoxiao

    public static let all: [LocalTTSPreset] = [
        .kokoroXiaoxiao,
        .kokoroYunxi,
        .cosyVoice2,
        .qwen3TTSMLX,
        .appleSystem
    ]
}

// MARK: - Ephemeral HTTP Transport

private enum SpeechHTTP {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config, delegate: NoCloudRedirect(), delegateQueue: nil)
    }()

    static func fetch(_ request: URLRequest, transport: CloudBrain.Transport?) async throws -> Data {
        try Task.checkCancellation()
        let data: Data
        let status: Int
        do {
            if let transport {
                (data, status) = try await transport(request)
            } else {
                let response = try await session.data(for: request)
                data = response.0
                status = (response.1 as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch is URLError {
            try Task.checkCancellation()
            throw Problem.message("无法连接语音识别服务，请检查地址、服务状态及超时设置")
        }
        try Task.checkCancellation()
        guard status == 200 else {
            throw Problem.message("语音识别服务请求失败（HTTP \(status)），请检查地址、模型名和访问权限")
        }
        return data
    }

    static func stream(
        _ request: URLRequest,
        transport: OpenAICompatibleTTS.StreamTransport?
    ) async throws -> AsyncThrowingStream<Data, Error> {
        try Task.checkCancellation()
        let upstream: AsyncThrowingStream<Data, Error>
        let status: Int
        do {
            if let transport {
                (upstream, status) = try await transport(request)
            } else {
                let (bytes, response) = try await session.bytes(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                upstream = makeByteChunkStream(from: bytes)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch is URLError {
            try Task.checkCancellation()
            throw Problem.message("无法连接语音合成服务，请检查地址、服务状态及超时设置")
        }
        try Task.checkCancellation()
        guard status == 200 else {
            throw Problem.message("语音合成服务请求失败（HTTP \(status)），请检查地址、模型名和音色")
        }
        return upstream
    }

    private static func makeByteChunkStream(from bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(LocalAudioCodec.defaultTTSFrameBytes)
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        chunk.append(byte)
                        if chunk.count >= LocalAudioCodec.defaultTTSFrameBytes {
                            continuation.yield(chunk)
                            chunk = Data()
                            chunk.reserveCapacity(LocalAudioCodec.defaultTTSFrameBytes)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
            }
        }
    }
}
