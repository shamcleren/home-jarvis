import Foundation
import Testing
@testable import JarvisCore
@testable import HomeJarvis

// MARK: - Test Helpers

private final class StubSpeechCredentialStore: @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]
    private(set) var loadedServices = [String]()
    private(set) var savedEntries = [(service: String, key: String)]()
    private(set) var deletedServices = [String]()

    init(initial: [String: String] = [:]) {
        self.secrets = initial
    }

    var totalCalls: Int {
        lock.withLock { loadedServices.count + savedEntries.count + deletedServices.count }
    }

    func secret(for service: String) -> String? {
        lock.withLock { secrets[service] }
    }

    var store: LocalSpeechSettings.CredentialStore {
        LocalSpeechSettings.CredentialStore(
            load: { [self] service in
                lock.withLock {
                    loadedServices.append(service)
                    return secrets[service]
                }
            },
            save: { [self] key, service in
                lock.withLock {
                    savedEntries.append((service: service, key: key))
                    secrets[service] = key
                }
            },
            delete: { [self] service in
                lock.withLock {
                    deletedServices.append(service)
                    secrets.removeValue(forKey: service)
                }
            }
        )
    }
}

private func makeIsolatedSpeechDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suite = "local.homejarvis.tests.localSpeech." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
}

private func makeSinePCM(
    sampleRate: Int,
    durationSeconds: Double,
    frequency: Double = 440.0,
    amplitude: Double = 12_000.0,
    channels: Int = 1,
    rightAmplitude: Double? = nil
) -> Data {
    let frames = Int((Double(sampleRate) * durationSeconds).rounded())
    var data = Data()
    data.reserveCapacity(frames * channels * 2)
    let ampR = rightAmplitude ?? amplitude
    for i in 0..<frames {
        let phase = 2.0 * Double.pi * frequency * Double(i) / Double(sampleRate)
        let sL = Int16(max(Double(Int16.min), min(Double(Int16.max), (sin(phase) * amplitude).rounded())))
        var leL = sL.littleEndian
        withUnsafeBytes(of: &leL) { data.append(contentsOf: $0) }
        if channels == 2 {
            let sR = Int16(max(Double(Int16.min), min(Double(Int16.max), (sin(phase) * ampR).rounded())))
            var leR = sR.littleEndian
            withUnsafeBytes(of: &leR) { data.append(contentsOf: $0) }
        }
    }
    return data
}

private func readInt16Samples(_ pcm: Data) -> [Int16] {
    let count = pcm.count / 2
    return pcm.withUnsafeBytes { raw in
        (0..<count).map { idx in
            Int16(littleEndian: raw.loadUnaligned(fromByteOffset: idx * 2, as: Int16.self))
        }
    }
}

private func makeStream(_ chunks: [Data]) -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        for chunk in chunks {
            continuation.yield(chunk)
        }
        continuation.finish()
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.withLock { flag = true }
    }

    var value: Bool {
        lock.withLock { flag }
    }
}

private final class CapturedRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?

    func store(_ request: URLRequest) {
        lock.withLock { self.request = request }
    }

    var value: URLRequest? {
        lock.withLock { request }
    }
}

@Suite struct LocalSpeechTests {
// MARK: - 1. SpeechServiceEndpoint Tests

@Suite struct SpeechServiceEndpointTests {
    @Test(arguments: [
        ("http://127.0.0.1:8080", "http://127.0.0.1:8080/v1"),
        ("http://127.0.0.1:8080/", "http://127.0.0.1:8080/v1"),
        ("http://127.0.0.1:8080/v1/", "http://127.0.0.1:8080/v1"),
        ("HTTP://LOCALHOST:8880", "http://localhost:8880/v1"),
        ("http://[::1]:8080", "http://[::1]:8080/v1"),
        ("  http://localhost:8080/custom/v1/  ", "http://localhost:8080/custom/v1")
    ])
    func acceptsLoopbackHTTPAndNormalizesPath(raw: String, expectedBase: String) throws {
        let endpoint = try SpeechServiceEndpoint(raw)
        #expect(endpoint.isLoopback)
        #expect(endpoint.baseURL.absoluteString == expectedBase)
        #expect(endpoint.transcriptionsURL.absoluteString == expectedBase + "/audio/transcriptions")
        #expect(endpoint.speechURL.absoluteString == expectedBase + "/audio/speech")
    }

    @Test func acceptsRemoteHTTPSAndIsolatesKeychainService() throws {
        let a = try SpeechServiceEndpoint("https://speech.example.org/team/v1/")
        let b = try SpeechServiceEndpoint("https://speech.example.org/other/v1")
        #expect(!a.isLoopback)
        #expect(a.baseURL.absoluteString == "https://speech.example.org/team/v1")
        #expect(a.transcriptionsURL.absoluteString == "https://speech.example.org/team/v1/audio/transcriptions")
        #expect(a.speechURL.absoluteString == "https://speech.example.org/team/v1/audio/speech")
        #expect(a.keychainService != b.keychainService)
        #expect(a.keychainService == "local.homejarvis.mac.speech.https://speech.example.org/team/v1")
        #expect(a.keychainService(role: "asr") != a.keychainService(role: "tts"))
    }

    @Test(arguments: [
        "",
        "   ",
        "http://speech.example.org/v1",
        "http://localhost.example.org/v1",
        "ftp://127.0.0.1:8080/v1",
        "file:///tmp/model",
        "https://user:pass@speech.example.org/v1",
        "https://user@speech.example.org/v1",
        "https://speech.example.org/v1?api_key=secret",
        "https://speech.example.org/v1#frag",
        "http://127.0.0.1:0/v1",
        "http://127.0.0.1:65536/v1",
        "https://speech.example.org/../v1",
        "https://speech.example.org/v1/./sub",
        "https://speech.example.org/%2e%2e/v1",
        "https://speech.example.org/v1%2f..%2fadmin",
        "http://127.0.0.1:8080/v1/audio/transcriptions",
        "http://127.0.0.1:8880/v1/audio/speech"
    ])
    func rejectsInvalidEndpoints(_ address: String) {
        #expect(throws: Problem.self) {
            _ = try SpeechServiceEndpoint(address)
        }
    }
}

// MARK: - 2. LocalAudioCodec Tests

@Suite struct LocalAudioCodecTests {
    @Test func wavEncodeDecodeRoundTripAt24kMono() throws {
        let original = makeSinePCM(sampleRate: 24_000, durationSeconds: 0.1, frequency: 440)
        let wav = LocalAudioCodec.encodeWAV(pcm: original, sampleRate: 24_000, channels: 1)

        #expect(wav.count == 44 + original.count)
        #expect(LocalAudioCodec.startsWithRIFF(wav))
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: wav[12..<16], as: UTF8.self) == "fmt ")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")

        let decoded = try LocalAudioCodec.decodeWAVToPCM24k(wav)
        #expect(decoded == original)
    }

    @Test(arguments: [16_000, 22_050, 48_000])
    func resamplesMonoWAVTo24kWithAccurateWaveform(sourceRate: Int) throws {
        let duration = 0.25
        let frequency = 400.0
        let sourcePCM = makeSinePCM(sampleRate: sourceRate, durationSeconds: duration, frequency: frequency, amplitude: 14_000)
        let wav = LocalAudioCodec.encodeWAV(pcm: sourcePCM, sampleRate: sourceRate, channels: 1)

        let pcm24k = try LocalAudioCodec.decodeWAVToPCM24k(wav)
        let samples = readInt16Samples(pcm24k)
        let expectedSamples = Int((24_000.0 * duration).rounded())

        #expect(pcm24k.count.isMultiple(of: 2))
        #expect(abs(samples.count - expectedSamples) <= 2)

        // Compare interior samples against ideal 24 kHz 400 Hz sine wave.
        var maxError: Double = 0
        for i in 10..<(samples.count - 10) {
            let expected = sin(2.0 * Double.pi * frequency * Double(i) / 24_000.0) * 14_000.0
            let err = abs(Double(samples[i]) - expected)
            if err > maxError { maxError = err }
        }
        // Linear interpolation of 400 Hz sine at >=16 kHz has very low amplitude error (< 2% of full scale).
        #expect(maxError < 350.0)
    }

    @Test func downmixes48kStereoWAVAndResamplesTo24kMono() throws {
        let sourcePCM = makeSinePCM(
            sampleRate: 48_000,
            durationSeconds: 0.1,
            frequency: 300,
            amplitude: 16_000,
            channels: 2,
            rightAmplitude: 4_000
        )
        let wav = LocalAudioCodec.encodeWAV(pcm: sourcePCM, sampleRate: 48_000, channels: 2)
        let pcm24k = try LocalAudioCodec.decodeWAVToPCM24k(wav)
        let samples = readInt16Samples(pcm24k)

        #expect(samples.count == 2_400)
        // Average of 16000 and 4000 is 10000 peak amplitude.
        let peak = samples.map { abs(Int($0)) }.max() ?? 0
        #expect((9_600...10_200).contains(peak))
    }

    @Test func decodesWAVWithExtraChunksAndStreamingUnknownDataLength() throws {
        let pcm = makeSinePCM(sampleRate: 16_000, durationSeconds: 0.05, frequency: 440)
        let standard = LocalAudioCodec.encodeWAV(pcm: pcm, sampleRate: 16_000, channels: 1)

        // Inject an odd-sized JUNK chunk before `data` and set `data` size to 0xFFFFFFFF (streaming WAV).
        var custom = Data()
        custom.append(standard[0..<36]) // RIFF + WAVE + fmt (24 bytes)
        custom.append(Data("JUNK".utf8))
        var junkSize = UInt32(5).littleEndian
        withUnsafeBytes(of: &junkSize) { custom.append(contentsOf: $0) }
        custom.append(Data([1, 2, 3, 4, 5, 0])) // 5 bytes + 1 RIFF pad byte
        custom.append(Data("data".utf8))
        var unknownSize = UInt32.max.littleEndian
        withUnsafeBytes(of: &unknownSize) { custom.append(contentsOf: $0) }
        custom.append(pcm)

        let decoded = try LocalAudioCodec.decodeWAVToPCM24k(custom)
        #expect(decoded.count == 2_400) // 0.05s @ 24kHz mono Int16 = 1200 samples = 2400 bytes
    }

    @Test func rejectsMalformedOrUnsupportedWAV() {
        #expect(throws: Problem.self) { _ = try LocalAudioCodec.decodeWAVToPCM24k(Data("not a wav".utf8)) }

        // Patch valid WAV header to claim 8-bit depth.
        var eightBit = LocalAudioCodec.encodeWAV(pcm: Data(count: 100), sampleRate: 16_000, channels: 1)
        eightBit[34] = 8
        eightBit[35] = 0
        #expect(throws: Problem.self) { _ = try LocalAudioCodec.decodeWAVToPCM24k(eightBit) }

        // Patch to claim IEEE float (format 3).
        var floatWAV = LocalAudioCodec.encodeWAV(pcm: Data(count: 100), sampleRate: 16_000, channels: 1)
        floatWAV[20] = 3
        floatWAV[21] = 0
        #expect(throws: Problem.self) { _ = try LocalAudioCodec.decodeWAVToPCM24k(floatWAV) }
    }

    @Test func chunkPCM24kGuaranteesEvenAlignment() {
        let oddData = Data((0..<4_001).map { UInt8($0 & 0xFF) })
        let chunks = LocalAudioCodec.chunkPCM24k(oddData, frameBytes: 1_921) // odd requested frame size -> rounded down to 1920
        #expect(chunks.map(\.count) == [1_920, 1_920, 160])
        #expect(chunks.allSatisfy { $0.count.isMultiple(of: 2) })
        let reassembled = chunks.reduce(into: Data()) { $0.append($1) }
        #expect(reassembled == oddData.prefix(4_000))
    }
}

// MARK: - 3. OpenAICompatibleASR Tests

@Suite struct OpenAICompatibleASRTests {
    @Test func sendsValidMultipartWAVAndParsesJSONResponse() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080")
        let captured = CapturedRequest()
        let pcm = makeSinePCM(sampleRate: 16_000, durationSeconds: 0.1, frequency: 440)

        let asr = try OpenAICompatibleASR(
            endpoint: endpoint,
            model: "whisper-1",
            key: "sk-local-asr",
            transport: { request in
                captured.store(request)
                return (Data(#"{"text":"  打开客厅灯\n"}"#.utf8), 200)
            }
        )

        let text = try await asr.transcribe(pcm16k: pcm)
        #expect(text == "打开客厅灯")

        let request = try #require(captured.value)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://127.0.0.1:8080/v1/audio/transcriptions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-local-asr")

        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))

        let body = try #require(request.httpBody)
        let bodyString = String(decoding: body, as: UTF8.self)
        #expect(bodyString.contains("name=\"model\"\r\n\r\nwhisper-1\r\n"))
        #expect(bodyString.contains("name=\"language\"\r\n\r\nzh\r\n"))
        #expect(bodyString.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(bodyString.contains("name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"))
        #expect(bodyString.contains("--\(boundary)--\r\n"))

        // Verify the embedded WAV bytes decode cleanly back to 16 kHz PCM length.
        let marker = Data("Content-Type: audio/wav\r\n\r\n".utf8)
        let markerRange = try #require(body.range(of: marker))
        let trailer = Data("\r\n--\(boundary)--\r\n".utf8)
        let trailerRange = try #require(body.range(of: trailer, options: .backwards))
        let embeddedWAV = Data(body[markerRange.upperBound..<trailerRange.lowerBound])
        #expect(embeddedWAV.count == 44 + pcm.count)
        #expect(LocalAudioCodec.startsWithRIFF(embeddedWAV))
        #expect(embeddedWAV.dropFirst(44) == pcm)
    }

    @Test func acceptsPlainTextUTF8ResponseAndKeylessRequest() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080/v1")
        let asr = try OpenAICompatibleASR(endpoint: endpoint, model: "sensevoice-small") { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data("  暂停一下\n".utf8), 200)
        }
        let text = try await asr.transcribe(pcm16k: Data(count: 3200), language: "zh")
        #expect(text == "暂停一下")
    }

    @Test func rejectsHTTPErrorsOversizeAndInvalidPayloads() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080/v1")
        let pcm = Data(count: 3200)

        // HTTP 401 must not echo server body.
        let unauthorized = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            (Data("secret-token-echo".utf8), 401)
        }
        do {
            _ = try await unauthorized.transcribe(pcm16k: pcm)
            Issue.record("HTTP 401 应抛出错误")
        } catch {
            #expect(error.localizedDescription.contains("401"))
            #expect(!error.localizedDescription.contains("secret-token-echo"))
        }

        // Oversize > 256 KB rejected.
        let oversize = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            (Data(repeating: 0x41, count: OpenAICompatibleASR.maxResponseBytes + 1), 200)
        }
        await #expect(throws: Problem.self) {
            _ = try await oversize.transcribe(pcm16k: pcm)
        }

        // Empty text rejected in transcribe().
        let empty = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            (Data(#"{"text":"   "}"#.utf8), 200)
        }
        await #expect(throws: Problem.self) {
            _ = try await empty.transcribe(pcm16k: pcm)
        }

        // Truncated JSON rejected instead of returned as plain text.
        let brokenJSON = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            (Data(#"{"text":"partial"#.utf8), 200)
        }
        await #expect(throws: Problem.self) {
            _ = try await brokenJSON.transcribe(pcm16k: pcm)
        }

        // Illegal NUL control char rejected.
        let badControl = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            (Data("{\"text\":\"ok\\u0000bad\"}".utf8), 200)
        }
        await #expect(throws: Problem.self) {
            _ = try await badControl.transcribe(pcm16k: pcm)
        }
    }

    @Test func honoursTaskCancellationBeforeTransport() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080/v1")
        let called = AtomicFlag()
        let asr = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            called.set()
            return (Data(#"{"text":"ok"}"#.utf8), 200)
        }

        let task = Task {
            try await asr.transcribe(pcm16k: Data(count: 3200))
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(!called.value)
    }

    @Test func honoursTaskCancellationDuringInFlightTransport() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080/v1")
        let started = AtomicFlag()
        let asr = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-1") { _ in
            started.set()
            try await Task.sleep(for: .seconds(10))
            return (Data(#"{"text":"late"}"#.utf8), 200)
        }

        let task = Task {
            try await asr.transcribe(pcm16k: Data(count: 3200))
        }
        for _ in 0..<50 where !started.value {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(started.value)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test func probeSendsSyntheticSilenceAndAcceptsEmptyWhisperReply() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8080/v1")
        let captured = CapturedRequest()
        let asr = try OpenAICompatibleASR(endpoint: endpoint, model: "whisper-large-v3-turbo") { request in
            captured.store(request)
            return (Data(#"{"text":""}"#.utf8), 200)
        }

        let summary = try await asr.probe()
        #expect(summary.contains("whisper-large-v3-turbo"))
        #expect(summary.contains("ms"))

        let request = try #require(captured.value)
        let body = try #require(request.httpBody)
        let marker = Data("Content-Type: audio/wav\r\n\r\n".utf8)
        let markerRange = try #require(body.range(of: marker))
        let wavStart = markerRange.upperBound
        let wavPayload = Data(body[wavStart..<(wavStart + 44 + OpenAICompatibleASR.probeSilenceBytes)])
        #expect(LocalAudioCodec.startsWithRIFF(wavPayload))
        // Synthetic silence must be all zero PCM bytes.
        #expect(wavPayload.dropFirst(44).allSatisfy { $0 == 0 })
    }
}

// MARK: - 4. OpenAICompatibleTTS Tests

@Suite struct OpenAICompatibleTTSTests {
    @Test func sendsExpectedJSONRequestAndClampsSpeed() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880")
        let captured = CapturedRequest()
        let pcm = Data((0..<1_920).map { UInt8($0 & 0xFF) })

        let slowTTS = try OpenAICompatibleTTS(endpoint: endpoint, model: "kokoro", voice: "zf_xiaobei", speed: 0.1)
        #expect(slowTTS.speed == 0.5)

        let fastTTS = try OpenAICompatibleTTS(
            endpoint: endpoint,
            model: "kokoro",
            voice: "zf_xiaobei",
            speed: 5.0,
            key: "sk-tts-key",
            responseFormat: .pcm
        ) { request in
            captured.store(request)
            return (makeStream([pcm]), 200)
        }
        #expect(fastTTS.speed == 2.0)

        var received = Data()
        for try await chunk in fastTTS.synthesize("你好，客厅灯已打开") {
            received.append(chunk)
        }
        #expect(received == pcm)

        let request = try #require(captured.value)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://127.0.0.1:8880/v1/audio/speech")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-tts-key")

        let requestBody = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        #expect(json["model"] as? String == "kokoro")
        #expect(json["input"] as? String == "你好，客厅灯已打开")
        #expect(json["voice"] as? String == "zf_xiaobei")
        #expect(json["response_format"] as? String == "pcm")
        #expect(json["speed"] as? Double == 2.0)
    }

    @Test func buffersOddByteBoundariesAcrossStreamingPCMChunks() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        // Build 5,000 bytes (2,500 Int16 samples) with a non-RIFF prefix.
        var fullPCM = Data((0..<5_000).map { UInt8(($0 * 7 + 3) & 0xFF) })
        fullPCM[0] = 0x10

        // Fragment across awkward odd-byte network boundaries.
        let splitSizes = [1, 2, 3, 957, 1, 1_003, 501, 502, 1_921, 109]
        #expect(splitSizes.reduce(0, +) == fullPCM.count)
        var fragments = [Data]()
        var cursor = 0
        for size in splitSizes {
            fragments.append(Data(fullPCM[cursor..<(cursor + size)]))
            cursor += size
        }

        let frozenFragments = fragments
        let tts = try OpenAICompatibleTTS(endpoint: endpoint, model: "kokoro", voice: "zf_xiaobei") { _ in
            (makeStream(frozenFragments), 200)
        }

        var chunks = [Data]()
        for try await chunk in tts.synthesize("测试流式奇数边界缓冲") {
            #expect(!chunk.isEmpty)
            #expect(chunk.count.isMultiple(of: 2))
            #expect(chunk.count <= LocalAudioCodec.defaultTTSFrameBytes)
            chunks.append(chunk)
        }

        #expect(chunks.count >= 3)
        let reassembled = chunks.reduce(into: Data()) { $0.append($1) }
        #expect(reassembled == fullPCM)
    }

    @Test func autoDetectsWAVHeaderEvenWhenPCMRequestedAndResamplesTo24k() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let sourcePCM = makeSinePCM(sampleRate: 16_000, durationSeconds: 0.1, frequency: 440, channels: 2)
        let wav = LocalAudioCodec.encodeWAV(pcm: sourcePCM, sampleRate: 16_000, channels: 2)

        // Split WAV right across the 4-byte "RIFF" header to test sniffing across fragments.
        let part1 = Data(wav.prefix(2))
        let part2 = Data(wav[2..<20])
        let part3 = Data(wav[20...])

        let tts = try OpenAICompatibleTTS(
            endpoint: endpoint,
            model: "kokoro",
            voice: "zf_xiaobei",
            responseFormat: .pcm
        ) { _ in
            (makeStream([part1, part2, part3]), 200)
        }

        var chunks = [Data]()
        for try await chunk in tts.synthesize("回退 WAV 自动识别") {
            #expect(chunk.count.isMultiple(of: 2))
            #expect(chunk.count <= LocalAudioCodec.defaultTTSFrameBytes)
            chunks.append(chunk)
        }

        let reassembled = chunks.reduce(into: Data()) { $0.append($1) }
        // 0.1s @ 24 kHz mono Int16 = 2,400 samples = 4,800 bytes.
        #expect(reassembled.count == 4_800)
    }

    @Test func immediateCancellationStopsUpstreamStream() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let upstreamCancelled = AtomicFlag()
        let secondChunkBlocked = AtomicFlag()

        let tts = try OpenAICompatibleTTS(endpoint: endpoint, model: "kokoro", voice: "zf_xiaobei") { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                let producer = Task {
                    var first = Data(repeating: 0x22, count: 1_920)
                    first[0] = 0x12
                    continuation.yield(first)
                    do {
                        try await Task.sleep(for: .seconds(10))
                        secondChunkBlocked.set()
                        continuation.yield(Data(repeating: 0x33, count: 1_920))
                        continuation.finish()
                    } catch {
                        upstreamCancelled.set()
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in
                    upstreamCancelled.set()
                    producer.cancel()
                }
            }
            return (stream, 200)
        }

        let consumer = Task {
            var count = 0
            for try await chunk in tts.synthesize("需要被立即打断的长播报") {
                #expect(chunk.count == 1_920)
                count += 1
                if count == 1 {
                    break
                }
            }
            return count
        }

        let count = try await consumer.value
        #expect(count == 1)

        // Allow a brief tick for onTermination propagation.
        for _ in 0..<20 where !upstreamCancelled.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(upstreamCancelled.value)
        #expect(!secondChunkBlocked.value)
    }

    @Test func probeSynthesizesReadyPhraseAndReportsMetrics() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let captured = CapturedRequest()
        let samplePCM = makeSinePCM(sampleRate: 24_000, durationSeconds: 0.1, frequency: 440)

        let tts = try OpenAICompatibleTTS(endpoint: endpoint, model: "kokoro", voice: "zf_xiaobei") { request in
            captured.store(request)
            return (makeStream([samplePCM]), 200)
        }

        let summary = try await tts.probe()
        #expect(summary.contains("kokoro"))
        #expect(summary.contains("zf_xiaobei"))
        #expect(summary.contains("ms"))
        #expect(summary.contains("\(samplePCM.count)"))

        let body = try #require(captured.value?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["input"] as? String == OpenAICompatibleTTS.probePhrase)
    }

    @Test func propagatesHTTPErrorInStream() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let tts = try OpenAICompatibleTTS(endpoint: endpoint, model: "kokoro", voice: "zf_xiaobei") { _ in
            (makeStream([]), 503)
        }

        do {
            for try await _ in tts.synthesize("你好") {}
            Issue.record("HTTP 503 应终止音频流并报错")
        } catch {
            #expect(error.localizedDescription.contains("503"))
        }
    }

    @Test func explicitWAVFormatRejectsNonWAVAndEmptyInput() async throws {
        let endpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let tts = try OpenAICompatibleTTS(
            endpoint: endpoint,
            model: "kokoro",
            voice: "zf_xiaobei",
            responseFormat: .wav
        ) { _ in
            (makeStream([Data("not-riff-data".utf8)]), 200)
        }

        await #expect(throws: Problem.self) {
            for try await _ in tts.synthesize("测试非 WAV 拒绝") {}
        }
        await #expect(throws: Problem.self) {
            for try await _ in tts.synthesize("   ") {}
        }
    }
}

// MARK: - 5. LocalSpeechSettings Tests

@Suite struct LocalSpeechSettingsTests {
    @Test func firstRunDefaultsToAppleFallbackWithoutTouchingKeychain() throws {
        let (defaults, cleanup) = try makeIsolatedSpeechDefaults()
        defer { cleanup() }
        let stub = StubSpeechCredentialStore()

        let savedASR = LocalSpeechSettings.savedASR(in: defaults)
        #expect(savedASR.mode == .appleOnDevice)
        #expect(!savedASR.enabled)
        #expect(savedASR.address == "http://127.0.0.1:8080/v1")
        #expect(savedASR.model == "whisper-1")
        #expect(!savedASR.hasKey)

        let savedTTS = LocalSpeechSettings.savedTTS(in: defaults)
        #expect(savedTTS.mode == .appleSystem)
        #expect(!savedTTS.enabled)
        #expect(savedTTS.address == "http://127.0.0.1:8880/v1")
        #expect(savedTTS.model == "kokoro")
        #expect(savedTTS.voice == "zf_xiaobei")
        #expect(savedTTS.speed == 1.0)
        #expect(savedTTS.responseFormat == .pcm)
        #expect(!savedTTS.hasKey)

        #expect(try LocalSpeechSettings.restoreASR(from: defaults, store: stub.store) == nil)
        #expect(try LocalSpeechSettings.restoreTTS(from: defaults, store: stub.store) == nil)
        #expect(stub.totalCalls == 0)
    }

    @Test func savesAndRestoresKeylessExternalASRAndTTSWithModeSwitching() async throws {
        let (defaults, cleanup) = try makeIsolatedSpeechDefaults()
        defer { cleanup() }
        let stub = StubSpeechCredentialStore(initial: [
            CloudModel.luna.service: "vendor-openai-secret"
        ])

        let savedASR = try LocalSpeechSettings.saveASR(
            address: "http://127.0.0.1:8080/",
            model: "  whisper-large-v3  ",
            enteredKey: "   ",
            in: defaults,
            store: stub.store
        )
        #expect(savedASR.endpoint.baseURL.absoluteString == "http://127.0.0.1:8080/v1")
        #expect(savedASR.model == "whisper-large-v3")

        let savedTTS = try LocalSpeechSettings.saveTTS(
            address: "http://127.0.0.1:8880/",
            model: "kokoro",
            voice: "zf_xiaobei",
            speed: 1.25,
            responseFormat: .wav,
            enteredKey: "",
            in: defaults,
            store: stub.store
        )
        #expect(savedTTS.endpoint.baseURL.absoluteString == "http://127.0.0.1:8880/v1")
        #expect(savedTTS.speed == 1.25)
        #expect(savedTTS.responseFormat == .wav)
        #expect(stub.totalCalls == 0)

        let restoredASR = try #require(try LocalSpeechSettings.restoreASR(from: defaults, store: stub.store) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(#"{"text":"已收到"}"#.utf8), 200)
        })
        #expect(try await restoredASR.transcribe(pcm16k: Data(count: 3200)) == "已收到")

        let restoredTTS = try #require(try LocalSpeechSettings.restoreTTS(from: defaults, store: stub.store) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let wav = LocalAudioCodec.encodeWAV(pcm: Data(count: 4800), sampleRate: 24_000, channels: 1)
            return (makeStream([wav]), 200)
        })
        #expect(restoredTTS.voice == "zf_xiaobei")
        #expect(restoredTTS.speed == 1.25)
        #expect(restoredTTS.responseFormat == .wav)
        #expect(stub.totalCalls == 0)

        // Switching back to Apple modes preserves saved external endpoint metadata while disabling restore.
        LocalSpeechSettings.setASRMode(.appleOnDevice, in: defaults)
        LocalSpeechSettings.setTTSMode(.appleSystem, in: defaults)
        #expect(try LocalSpeechSettings.restoreASR(from: defaults, store: stub.store) == nil)
        #expect(try LocalSpeechSettings.restoreTTS(from: defaults, store: stub.store) == nil)
        #expect(LocalSpeechSettings.savedASR(in: defaults).model == "whisper-large-v3")
        #expect(LocalSpeechSettings.savedTTS(in: defaults).voice == "zf_xiaobei")
    }

    @Test func isolatesCredentialsPerEndpointAndPerRoleOnAddressChange() async throws {
        let (defaults, cleanup) = try makeIsolatedSpeechDefaults()
        defer { cleanup() }
        let stub = StubSpeechCredentialStore()

        // Save both ASR and TTS against the SAME HTTPS gateway with distinct secrets.
        let asr = try LocalSpeechSettings.saveASR(
            address: "https://gateway.example.org/v1/",
            model: "whisper-1",
            enteredKey: "sk-asr-only",
            in: defaults,
            store: stub.store
        )
        let tts = try LocalSpeechSettings.saveTTS(
            address: "https://gateway.example.org/v1",
            model: "kokoro",
            voice: "zf_xiaobei",
            enteredKey: "sk-tts-only",
            in: defaults,
            store: stub.store
        )

        let asrService = LocalSpeechSettings.asrKeychainService(for: asr.endpoint)
        let ttsService = LocalSpeechSettings.ttsKeychainService(for: tts.endpoint)
        #expect(asrService != ttsService)
        #expect(stub.secret(for: asrService) == "sk-asr-only")
        #expect(stub.secret(for: ttsService) == "sk-tts-only")

        // Secrets must never appear in UserDefaults.
        let persistedValues = defaults.dictionaryRepresentation().values.map { String(describing: $0) }
        #expect(!persistedValues.contains { $0.contains("sk-asr-only") || $0.contains("sk-tts-only") })

        // Updating ASR address in draft clears typed key & clear flag.
        var asrDraft = LocalSpeechSettings.ASRDraft(
            address: "https://gateway.example.org/v1",
            model: "whisper-1",
            key: "unsaved-secret",
            clearSavedKey: true
        )
        asrDraft.updateAddress("http://127.0.0.1:8080/v1")
        #expect(asrDraft.key.isEmpty)
        #expect(!asrDraft.clearSavedKey)

        // Saving ASR with the new address must NOT load or reuse the old endpoint's key.
        let callsBeforeASRMigration = stub.totalCalls
        let migratedASR = try LocalSpeechSettings.saveASR(
            address: asrDraft.address,
            model: "whisper-1",
            enteredKey: asrDraft.key,
            in: defaults,
            store: stub.store
        ) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(#"{"text":"本机识别"}"#.utf8), 200)
        }
        #expect(stub.totalCalls == callsBeforeASRMigration)
        #expect(!LocalSpeechSettings.savedASR(in: defaults).hasKey)
        #expect(try await migratedASR.transcribe(pcm16k: Data(count: 3200)) == "本机识别")

        // TTS on the original gateway still retains its own credential untouched.
        let restoredTTS = try #require(try LocalSpeechSettings.restoreTTS(from: defaults, store: stub.store) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-tts-only")
            return (makeStream([Data(repeating: 0x10, count: 1_920)]), 200)
        })
        _ = try await restoredTTS.probe()

        // Updating TTS voice on the same endpoint with blank key reuses saved key without rewriting Keychain.
        let savesBeforeUpdate = stub.savedEntries.count
        let updatedTTS = try LocalSpeechSettings.saveTTS(
            address: "https://gateway.example.org/v1/",
            model: "kokoro",
            voice: "zm_yunxi",
            enteredKey: "",
            in: defaults,
            store: stub.store
        )
        #expect(updatedTTS.voice == "zm_yunxi")
        #expect(stub.savedEntries.count == savesBeforeUpdate)

        // Changing TTS draft address clears typed key and clear flag.
        var ttsDraft = LocalSpeechSettings.TTSDraft(
            address: "https://gateway.example.org/v1",
            model: "kokoro",
            voice: "zm_yunxi",
            key: "unsaved-tts-secret",
            clearSavedKey: true
        )
        ttsDraft.updateAddress("http://127.0.0.1:8880/v1")
        #expect(ttsDraft.key.isEmpty)
        #expect(!ttsDraft.clearSavedKey)
    }

    @Test func clearingSavedKeyOnlyDeletesTargetOnSave() throws {
        let (defaults, cleanup) = try makeIsolatedSpeechDefaults()
        defer { cleanup() }
        let stub = StubSpeechCredentialStore()

        let asr = try LocalSpeechSettings.saveASR(
            address: "https://speech.example.org/v1",
            model: "whisper-1",
            enteredKey: "sk-asr-delete",
            in: defaults,
            store: stub.store
        )
        let tts = try LocalSpeechSettings.saveTTS(
            address: "https://speech.example.org/v1",
            model: "kokoro",
            voice: "zf_xiaobei",
            enteredKey: "sk-tts-keep",
            in: defaults,
            store: stub.store
        )
        let asrService = LocalSpeechSettings.asrKeychainService(for: asr.endpoint)
        let ttsService = LocalSpeechSettings.ttsKeychainService(for: tts.endpoint)

        // prepareASR with clearSavedKey does not mutate Keychain yet.
        let prepared = try LocalSpeechSettings.prepareASR(
            address: "https://speech.example.org/v1",
            model: "whisper-1",
            enteredKey: "",
            clearSavedKey: true,
            in: defaults,
            store: stub.store
        )
        #expect(prepared.shouldDeleteKey)
        #expect(!prepared.hasKey)
        #expect(stub.deletedServices.isEmpty)
        #expect(stub.secret(for: asrService) == "sk-asr-delete")

        // saveASR deletes ONLY the ASR credential; TTS credential stays intact.
        _ = try LocalSpeechSettings.saveASR(
            address: "https://speech.example.org/v1",
            model: "whisper-1",
            enteredKey: "",
            clearSavedKey: true,
            in: defaults,
            store: stub.store
        )
        #expect(stub.deletedServices == [asrService])
        #expect(stub.secret(for: asrService) == nil)
        #expect(stub.secret(for: ttsService) == "sk-tts-keep")
        #expect(!LocalSpeechSettings.savedASR(in: defaults).hasKey)
        #expect(LocalSpeechSettings.savedTTS(in: defaults).hasKey)
    }

    @Test func invalidConfigThrowsAndFailedSaveDoesNotMutateState() throws {
        let (defaults, cleanup) = try makeIsolatedSpeechDefaults()
        defer { cleanup() }
        let stub = StubSpeechCredentialStore()

        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.saveASR(
                address: "http://remote.example.org/v1",
                model: "whisper-1",
                enteredKey: "sk-valid",
                in: defaults,
                store: stub.store
            )
        }
        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.saveTTS(
                address: "http://127.0.0.1:8880/v1",
                model: "kokoro",
                voice: "   ",
                enteredKey: "sk-valid",
                in: defaults,
                store: stub.store
            )
        }
        #expect(stub.totalCalls == 0)
        #expect(LocalSpeechSettings.asrMode(in: defaults) == .appleOnDevice)
        #expect(LocalSpeechSettings.ttsMode(in: defaults) == .appleSystem)

        // Missing Keychain item when hasKey == true throws on restore.
        defaults.set(LocalSpeechSettings.ASRMode.externalOpenAICompatible.rawValue, forKey: LocalSpeechSettings.asrModePreference)
        defaults.set("https://missing.example.org/v1", forKey: LocalSpeechSettings.asrAddressPreference)
        defaults.set("whisper-1", forKey: LocalSpeechSettings.asrModelPreference)
        defaults.set(true, forKey: LocalSpeechSettings.asrHasKeyPreference)
        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.restoreASR(from: defaults, store: stub.store)
        }

        defaults.set(LocalSpeechSettings.TTSMode.externalOpenAICompatible.rawValue, forKey: LocalSpeechSettings.ttsModePreference)
        defaults.set("https://missing.example.org/v1", forKey: LocalSpeechSettings.ttsAddressPreference)
        defaults.set("kokoro", forKey: LocalSpeechSettings.ttsModelPreference)
        defaults.set("zf_xiaobei", forKey: LocalSpeechSettings.ttsVoicePreference)
        defaults.set(true, forKey: LocalSpeechSettings.ttsHasKeyPreference)
        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.restoreTTS(from: defaults, store: stub.store)
        }
    }
}
}
