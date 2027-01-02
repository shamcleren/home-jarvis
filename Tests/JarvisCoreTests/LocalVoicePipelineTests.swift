import AVFoundation
import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private typealias JSONDict = [String: Any]

private func makeChatToolResponse(name: String, arguments: String) throws -> (Data, Int) {
    let payload: JSONDict = [
        "choices": [[
            "finish_reason": "tool_calls",
            "message": [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_1",
                    "type": "function",
                    "function": [
                        "name": name,
                        "arguments": arguments
                    ]
                ]]
            ]
        ]]
    ]
    return (try JSONSerialization.data(withJSONObject: payload), 200)
}

private func makeSyntheticPCM24k(seconds: Double = 0.25) -> Data {
    let samples = max(2, Int((Double(LocalAudioCodec.ttsSampleRate) * seconds).rounded()))
    var pcm = Data(capacity: samples * 2)
    for i in 0..<samples {
        let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(LocalAudioCodec.ttsSampleRate)
        let sample = Int16(max(-32767, min(32767, Int((sin(phase) * 12_000.0).rounded()))))
        var le = sample.littleEndian
        withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
    }
    return pcm
}

private actor Counter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor Recorder<T: Sendable> {
    private(set) var items = [T]()
    func append(_ value: T) { items.append(value) }
}

private final class MockHAMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let states: [String: String]
    private var writes = 0

    init(_ states: [String: String]) {
        self.states = states
    }

    var writeCount: Int {
        lock.withLock { writes }
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = request.url?.path ?? ""
        if method != "GET" {
            lock.withLock { writes += 1 }
            throw Problem.message("禁止写操作：\(method) \(path)")
        }
        guard path.hasPrefix("/api/states/") else {
            return (Data("{}".utf8), 404)
        }
        let entity = String(path.dropFirst("/api/states/".count))
        guard let state = states[entity] else {
            return (Data("{}".utf8), 404)
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "entity_id": entity,
            "state": state,
            "attributes": [:]
        ] as JSONDict)
        return (body, 200)
    }
}

private final class ForbiddenRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0

    var connectCount: Int { lock.withLock { attempts } }

    func connect(request: URLRequest) async throws {
        lock.withLock { attempts += 1 }
        throw Problem.message("Local 模式下严禁连接云端 Realtime")
    }
    func send(text: String) async throws {}
    func receive() async throws -> String { throw CancellationError() }
    func close() {}
}

private struct ScriptedASR: LocalASRProvider, Sendable {
    let reply: String
    let calls: Counter
    let receivedPrompts: Recorder<String?>
    let receivedPCMBytes: Recorder<Int>

    func transcribe(pcm16k: Data, language: String) async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: language, prompt: nil)
    }

    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String {
        await calls.increment()
        await receivedPrompts.append(prompt)
        await receivedPCMBytes.append(pcm16k.count)
        return reply
    }

    func probe() async throws -> String { "mock-asr ok" }
}

private struct ScriptedTTS: LocalTTSProvider, Sendable {
    let chunks: [Data]
    let chunkDelay: Duration?
    let calls: Counter
    let receivedTexts: Recorder<String>

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let chunks = self.chunks
        let delay = self.chunkDelay
        let calls = self.calls
        let receivedTexts = self.receivedTexts
        return AsyncThrowingStream { continuation in
            let task = Task {
                await calls.increment()
                await receivedTexts.append(text)
                for chunk in chunks {
                    if Task.isCancelled { break }
                    if let delay {
                        do { try await Task.sleep(for: delay) } catch { break }
                    }
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func probe() async throws -> String { "mock-tts ok" }
}

private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suite = "local.homejarvis.tests.localvoice.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
}

@Suite("LocalVoicePipeline & Wave 2 Integration Tests")
struct LocalVoicePipelineTests {

    private func speechBuffer(_ frames: Int, sample: Int16 = 1) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                                channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, frames))))
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { buffer.int16ChannelData?[0][i] = sample }
        return buffer
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func appleTTSDelegateOnlyDrainsLastPCM(earlyFinish: Bool) async throws {
        let synth = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        _ = AppleSystemTTSProvider.SynthesisState(synth, continuation: continuation, idleTimeout: .seconds(2))
        // As in production the writer and synthesizer hold only weak references.
        let bridge = try #require(synth.delegate as? AppleSystemTTSProvider.SynthesisState)
        bridge.receive(try speechBuffer(960))
        let utterance = AVSpeechUtterance(string: "尾音")
        if earlyFinish { bridge.speechSynthesizer(synth, didFinish: utterance) }
        bridge.receive(try speechBuffer(2, sample: 42))
        if !earlyFinish { bridge.speechSynthesizer(synth, didFinish: utterance) }
        var chunks = [Data]()
        for try await chunk in stream { chunks.append(chunk) }
        #expect(chunks.map(\.count) == [1920, 4])
        #expect(chunks.last == Data([42, 0, 42, 0]))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func appleTTSZeroAndDelegateFinishOnce(zeroFirst: Bool) async throws {
        let synth = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let bridge = AppleSystemTTSProvider.SynthesisState(synth, continuation: continuation)
        let utterance = AVSpeechUtterance(string: "测试")
        bridge.receive(try speechBuffer(1))
        if zeroFirst { bridge.receive(try speechBuffer(0)) }
        bridge.speechSynthesizer(synth, didFinish: utterance)
        if !zeroFirst { bridge.receive(try speechBuffer(0)) }
        bridge.receive(try speechBuffer(1, sample: 99))
        bridge.speechSynthesizer(synth, didCancel: utterance)
        var chunks = [Data]()
        for try await chunk in stream { chunks.append(chunk) }
        #expect(chunks == [Data([1, 0])])
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func appleTTSCancelDiscardsTailAndReleasesDelegate() async throws {
        let synth = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let bridge = AppleSystemTTSProvider.SynthesisState(synth, continuation: continuation)
        bridge.receive(try speechBuffer(3))
        bridge.speechSynthesizer(synth, didCancel: AVSpeechUtterance(string: "取消"))
        await #expect(throws: CancellationError.self) {
            for try await _ in stream { Issue.record("取消后不得发送尾音") }
        }
        for _ in 0..<100 where synth.delegate != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(synth.delegate == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func appleTTSConsumerCancellationReleasesBridgeWithoutCallbacks() async throws {
        let synth = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        _ = AppleSystemTTSProvider.SynthesisState(synth, continuation: continuation)
        let released = { [weak bridge = synth.delegate] in bridge == nil }
        try #require(!released())
        let consumer = Task {
            for try await _ in stream { Issue.record("取消后不得收到音频") }
        }
        await Task.yield()
        consumer.cancel()
        try await consumer.value
        for _ in 0..<100 where !released() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released())
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func appleTTSEmptyOrSilentWriterFails(didFinish: Bool) async {
        let synth = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let bridge = AppleSystemTTSProvider.SynthesisState(synth, continuation: continuation, idleTimeout: .milliseconds(250))
        if didFinish { bridge.speechSynthesizer(synth, didFinish: AVSpeechUtterance(string: "空")) }
        await #expect(throws: Problem.self) {
            for try await _ in stream { Issue.record("无有效 PCM") }
        }
    }

    @Test func streamEventReadyBackwardCompatibleCodableAndAllCases() throws {
        // Legacy wire payload without `localVoiceEnabled` must decode cleanly with default `false`.
        let legacyJSON = #"{"ready":{"model":"gpt-realtime-mini","realtimeEnabled":true}}"#
        let decodedLegacy = try JSONDecoder().decode(StreamEvent.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy == .ready(model: "gpt-realtime-mini", realtimeEnabled: true, localVoiceEnabled: false))

        // New payload with `localVoiceEnabled: true` round-trips cleanly.
        let localReady = StreamEvent.ready(model: "qwen3:8b", realtimeEnabled: false, localVoiceEnabled: true)
        let encoded = try JSONEncoder().encode(localReady)
        let decoded = try JSONDecoder().decode(StreamEvent.self, from: encoded)
        #expect(decoded == localReady)

        // Verify all other cases round-trip cleanly.
        let turnID = UUID()
        let cases: [StreamEvent] = [
            .pong,
            .userTranscript(turnID: turnID, text: "客厅灯开着吗", isFinal: true),
            .assistantTranscriptDelta(turnID: turnID, delta: "客厅灯开着呢。"),
            .assistantAudioDone(turnID: turnID),
            .toolStatus(turnID: turnID, label: "查询客厅灯", activity: .looking, completed: true, observing: nil),
            .turnDone(turnID: turnID, feedback: Feedback("客厅灯开着呢。", answer: "客厅灯开着呢。")),
            .pending(id: turnID, summary: "确认"),
            .phoneScene(name: "观影模式"),
            .interrupted(),
            .interrupted(turnID: turnID),
            .error(message: "测试错误")
        ]
        for event in cases {
            let data = try JSONEncoder().encode(event)
            #expect(try JSONDecoder().decode(StreamEvent.self, from: data) == event)
        }
    }

    @Test func interruptedWireSupportsBothGenerations() throws {
        enum LegacyEvent: Codable, Equatable { case interrupted }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let legacy = try encoder.encode(LegacyEvent.interrupted)
        #expect(try decoder.decode(StreamEvent.self, from: legacy) == .interrupted())
        #expect(try encoder.encode(StreamEvent.interrupted()) == legacy)
        let id = UUID()
        let tagged = try encoder.encode(StreamEvent.interrupted(turnID: id))
        #expect(try decoder.decode(LegacyEvent.self, from: tagged) == .interrupted)
        #expect(try decoder.decode(StreamEvent.self, from: tagged) == .interrupted(turnID: id))
    }

    @Test(arguments: [true, false])
    func lateInterruptCannotStealNewRecordingOrCommit(tagged: Bool) throws {
        let old = UUID(), new = UUID()
        var turn = PhoneTurnState()
        turn.begin(old, recording: false)
        turn.acknowledge(old)
        turn.begin(new, recording: true)
        let disposition = turn.interrupt(turnID: tagged ? old : nil)
        #expect(disposition == (tagged ? .ignore : .playbackOnly))
        #expect(turn.activeTurnID == new)
        #expect(turn.recording)
        let released = turn.end(cancel: false)
        let control = try #require(released)
        #expect(try StreamFrame.control(control).decodeControl() == .commitTalk(turnID: new))
        _ = turn.interrupt(turnID: tagged ? old : nil)
        #expect(turn.activeTurnID == new)
        #expect(!turn.recording)
        turn.acknowledge(old)
        #expect(!turn.acceptsPlayback)
        turn.acknowledge(new)
        #expect(turn.acceptsPlayback)
        let current = turn.interrupt(turnID: new)
        #expect(current == .finish)
        #expect(turn.activeTurnID == nil)
    }

    @Test func playbackInterruptDropsQueuedBuffersAndInFlightCompletion() {
        let gate = PlaybackGeneration()
        let old = gate.current
        let queue = DispatchQueue(label: "test.playback.backlog")
        queue.suspend()
        for _ in 0..<420 {
            queue.async {
                gate.ifCurrent(old) { Issue.record("scheduled stale playback") }
            }
        }
        var scheduled = [old]
        gate.interrupt { scheduled.removeAll() }
        #expect(scheduled.isEmpty)
        let new = gate.current
        gate.ifCurrent(new) { scheduled.append(new) }
        gate.ifCurrent(old) { scheduled.removeAll() }
        queue.resume()
        queue.sync {}
        #expect(scheduled == [new])
    }

    @Test func openAICompatibleASRSendsOptionalSimplifiedChinesePromptField() async throws {
        let capturedBodies = Recorder<Data>()
        let asr = try OpenAICompatibleASR(
            endpoint: SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            model: "whisper-large-v3"
        ) { request in
            if let body = request.httpBody {
                await capturedBodies.append(body)
            }
            return (Data(#"{"text":"客厅灯开着吗"}"#.utf8), 200)
        }

        let pcm16k = Data(repeating: 0x01, count: 3200)
        let text1 = try await asr.transcribe(pcm16k: pcm16k, language: "zh", prompt: "简体中文：客厅灯、厨房灯、暂停电影")
        #expect(text1 == "客厅灯开着吗")

        // Calling legacy 2-arg signature omits `prompt` cleanly.
        let text2 = try await asr.transcribe(pcm16k: pcm16k, language: "zh")
        #expect(text2 == "客厅灯开着吗")

        let bodies = await capturedBodies.items
        #expect(bodies.count == 2)
        let body1 = String(decoding: bodies[0], as: UTF8.self)
        let body2 = String(decoding: bodies[1], as: UTF8.self)
        #expect(body1.contains(#"name="prompt""#))
        #expect(body1.contains("简体中文：客厅灯、厨房灯、暂停电影"))
        #expect(!body2.contains(#"name="prompt""#))
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func endToEndLocalVoiceHomeStatusQueryStreamsAudioDown() async throws {
        let ha = MockHAMeter(["light.living": "on"])
        let asrCalls = Counter()
        let asrPrompts = Recorder<String?>()
        let asrBytes = Recorder<Int>()
        let ttsCalls = Counter()
        let ttsTexts = Recorder<String>()

        let ttsChunk1 = Data(repeating: 0x11, count: 1920)
        let ttsChunk2 = Data(repeating: 0x22, count: 1920)

        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.bindings = try HomeBinding.parse("客厅灯=light.living\n厨房灯=switch.kitchen")
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }
        let compatibleBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            policy: .local
        ) { _ in
            try makeChatToolResponse(name: CompatibleBrain.statusToolName, arguments: #"{"names":["客厅灯"]}"#)
        }
        controller.configureCompatible(compatibleBrain)

        let realtimeTransport = ForbiddenRealtimeTransport()
        controller.realtimeHub = RealtimeHub(
            controller: controller,
            metered: false,
            transportFactory: { realtimeTransport }
        )
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "客厅灯开着吗",
                calls: asrCalls,
                receivedPrompts: asrPrompts,
                receivedPCMBytes: asrBytes
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: [ttsChunk1, ttsChunk2],
                chunkDelay: nil,
                calls: ttsCalls,
                receivedTexts: ttsTexts
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioDownChunks = [Data]()
        phone.onEvent = { events.append($0) }
        phone.onAudioDown = { audioDownChunks.append($0) }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(.ready(model: "qwen3:8b", realtimeEnabled: false, localVoiceEnabled: true)) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(events.contains(.ready(model: "qwen3:8b", realtimeEnabled: false, localVoiceEnabled: true)))

        let turnID = UUID()
        let pcm24k = makeSyntheticPCM24k(seconds: 0.25) // 12,000 bytes @ 24kHz -> ~8,000 bytes @ 16kHz
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(pcm24k)
        phone.sendControl(.commitTalk(turnID: turnID))

        for _ in 0..<120 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // Verify ASR received 16kHz downsampled audio & simplified Chinese room/device hint
        #expect(await asrCalls.count == 1)
        let bytes16k = try #require((await asrBytes.items).first)
        #expect(bytes16k == 8000)
        let hint = try #require((await asrPrompts.items).first ?? nil)
        #expect(hint.contains("简体中文"))
        #expect(hint.contains("客厅灯"))

        // Verify user transcript, assistant audio chunks, audioDone, and turnDone arrived
        #expect(events.contains(.userTranscript(turnID: turnID, text: "客厅灯开着吗", isFinal: true)))
        #expect(events.contains(.assistantAudioDone(turnID: turnID)))
        let totalAudioDown = audioDownChunks.reduce(0) { $0 + $1.count }
        #expect(totalAudioDown == ttsChunk1.count + ttsChunk2.count)
        #expect(await ttsCalls.count == 1)
        let spokenText = try #require((await ttsTexts.items).first)
        #expect(spokenText.contains("客厅灯") && spokenText.contains("开着"))

        // Verify 0 HA writes and 0 cloud Realtime connections and single clean history turn
        #expect(ha.writeCount == 0)
        #expect(realtimeTransport.connectCount == 0)
        #expect(controller.history.turns.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func endToEndCompoundNegationPauseMovieZeroHAWritesAndStreamsTTS() async throws {
        let ha = MockHAMeter(["light.living": "on"])
        var mediaCalls = [ToolCall]()
        let asrCalls = Counter()
        let ttsCalls = Counter()
        let ttsTexts = Recorder<String>()

        let controller = Controller(
            hub: nil,
            media: { call, _ in
                mediaCalls.append(call)
                return "已暂停播放"
            }
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.automatic = true
        controller.bindings = try HomeBinding.parse("客厅灯=light.living")
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            policy: .local
        ) { _ in
            try makeChatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "先别关，暂停电影",
                calls: asrCalls,
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: [Data(repeating: 0x33, count: 1920)],
                chunkDelay: nil,
                calls: ttsCalls,
                receivedTexts: ttsTexts
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioDownBytes = 0
        phone.onEvent = { events.append($0) }
        phone.onAudioDown = { audioDownBytes += $0.count }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnID))

        for _ in 0..<120 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(mediaCalls == [ToolCall(.pause)])
        #expect(ha.writeCount == 0)
        #expect(audioDownBytes == 1920)
        #expect(events.contains(.assistantAudioDone(turnID: turnID)))
        #expect(await ttsCalls.count == 1)
        let spoken = try #require((await ttsTexts.items).first)
        #expect(spoken.contains("暂停"))
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func cancelTalkDropsBufferedAudioWithZeroASRLLMAndTTSCalls() async throws {
        let asrCalls = Counter()
        let llmCalls = Counter()
        let ttsCalls = Counter()

        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            policy: .local
        ) { _ in
            await llmCalls.increment()
            return try makeChatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "不应该被调用",
                calls: asrCalls,
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: [Data(repeating: 0x44, count: 1920)],
                chunkDelay: nil,
                calls: ttsCalls,
                receivedTexts: Recorder()
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioDownBytes = 0
        phone.onEvent = { events.append($0) }
        phone.onAudioDown = { audioDownBytes += $0.count }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.3))
        phone.sendControl(.cancelTalk(turnID: turnID))

        for _ in 0..<80 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(80))

        #expect(await asrCalls.count == 0)
        #expect(await llmCalls.count == 0)
        #expect(await ttsCalls.count == 0)
        #expect(audioDownBytes == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func midTTSInterruptAndBargeInLeakZeroStaleAudioDownBytes() async throws {
        let asrCalls = Counter()
        let ttsCalls = Counter()

        // 20 slow chunks (40 ms apart) so mid-TTS interrupt & barge-in reliably hit mid-stream.
        let slowChunks = (0..<20).map { i in Data(repeating: UInt8(0x50 + (i % 10)), count: 1920) }

        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            policy: .local
        ) { _ in
            let payload: JSONDict = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": [
                        "role": "assistant",
                        "content": "这是一段比较长的本地语音测试回复，用来验证打断和抢话隔离。"
                    ]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "讲个长一点的回复",
                calls: asrCalls,
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: slowChunks,
                chunkDelay: .milliseconds(45),
                calls: ttsCalls,
                receivedTexts: Recorder()
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var totalChunks = 0
        var interruptedReceived = false
        var staleBytesAfterInterrupt = 0
        phone.onEvent = { event in
            events.append(event)
            if case .interrupted = event {
                interruptedReceived = true
            }
        }
        phone.onAudioDown = { pcm in
            totalChunks += 1
            if interruptedReceived {
                staleBytesAfterInterrupt += pcm.count
            }
        }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // Case 1: Mid-TTS explicit `.interrupt`
        let turn1 = UUID()
        phone.sendControl(.startTalk(turnID: turn1))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turn1))

        for _ in 0..<120 where totalChunks < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(totalChunks >= 2)
        phone.sendControl(.interrupt)

        for _ in 0..<80 where !interruptedReceived {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(interruptedReceived)
        #expect(events.contains(.interrupted(turnID: turn1)))
        // Wait longer than several TTS chunk intervals to prove 0 stale bytes leak after `.interrupted`.
        try await Task.sleep(for: .milliseconds(260))
        #expect(staleBytesAfterInterrupt == 0)

        // Case 2: Barge in during turn2 and commit turn3 after the old interrupt arrives.
        interruptedReceived = false
        staleBytesAfterInterrupt = 0
        let chunksBeforeTurn2 = totalChunks
        let turn2 = UUID()
        phone.sendControl(.startTalk(turnID: turn2))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turn2))

        for _ in 0..<120 where totalChunks < chunksBeforeTurn2 + 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let turn3 = UUID()
        var recording = PhoneTurnState()
        recording.begin(turn3, recording: true)
        phone.sendControl(.startTalk(turnID: turn3))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        for _ in 0..<80 where !interruptedReceived {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(interruptedReceived)
        let index = try #require(events.lastIndex(of: .interrupted(turnID: turn2)))
        if case .interrupted(let id) = events[index] { _ = recording.interrupt(turnID: id) }
        try await Task.sleep(for: .milliseconds(260))
        #expect(staleBytesAfterInterrupt == 0)
        #expect(recording.recording && recording.activeTurnID == turn3)
        interruptedReceived = false
        let beforeCommit = totalChunks
        let released = recording.end(cancel: false)
        let commit = try #require(released)
        #expect(commit == .commitTalk(turnID: turn3))
        phone.sendControl(commit)
        for _ in 0..<120 where !events.contains(.assistantAudioDone(turnID: turn3)) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(totalChunks - beforeCommit == slowChunks.count)
        #expect(events.contains(.assistantAudioDone(turnID: turn3)))
        for event in events.dropFirst(index + 1) {
            switch event {
            case .userTranscript(let id, _, _), .assistantTranscriptDelta(let id, _),
                 .assistantAudioDone(let id), .turnDone(let id, _), .toolStatus(let id, _, _, _, _):
                #expect(id == turn3)
            default: break
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func dataPolicyLocalRejectsPublicSpeechEndpointsAndNeverTouchesCloudOrRealtime() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let speechStubStore = LocalSpeechSettings.CredentialStore(
            load: { _ in Issue.record("Local blocked endpoint must not read Keychain"); return nil },
            save: { _, _ in Issue.record("Local blocked endpoint must not write Keychain") },
            delete: { _ in Issue.record("Local blocked endpoint must not delete Keychain") }
        )
        let compatibleStubStore = CompatibleSettings.CredentialStore(
            load: { _ in Issue.record("Must not read compatible Keychain"); return nil },
            save: { _, _ in Issue.record("Must not write compatible Keychain") },
            delete: { _ in Issue.record("Must not delete compatible Keychain") }
        )

        // Even when cloud keys exist in loader, DataPolicy.local refuses cloud and Realtime on restoreBrain.
        BrainSettings.saveDataPolicy(.local, allowLAN: false, to: defaults)
        defaults.set(CloudModel.luna.rawValue, forKey: BrainSettings.preference)
        defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)

        // Saving public ASR/TTS endpoints under .local fails before touching Keychain.
        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.saveASR(
                address: "https://api.openai.com/v1",
                model: "whisper-1",
                enteredKey: "sk-public",
                in: defaults,
                store: speechStubStore
            )
        }
        #expect(throws: Problem.self) {
            _ = try LocalSpeechSettings.saveTTS(
                address: "https://api.openai.com/v1",
                model: "tts-1",
                voice: "alloy",
                enteredKey: "sk-public",
                in: defaults,
                store: speechStubStore
            )
        }

        let cloudQueries = Counter()
        let controller = Controller(hub: nil)
        let forbiddenRealtime = ForbiddenRealtimeTransport()
        controller.realtimeHub = RealtimeHub(
            controller: controller,
            metered: false,
            transportFactory: { forbiddenRealtime }
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: compatibleStubStore,
            speechStore: speechStubStore,
            cloudKeyLoader: { _ in
                Task { await cloudQueries.increment() }
                return "sk-should-never-be-used-in-local"
            }
        )
        #expect(controller.dataPolicy == .local)
        #expect(controller.brain == nil)
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)
        #expect(forbiddenRealtime.connectCount == 0)

        // Even if a public OpenAICompatibleASR was previously constructed without policy and attached,
        // LocalVoicePipeline enforces live controller.dataPolicy == .local BEFORE any network transport call.
        let asrTransportCalls = Counter()
        let publicASR = try OpenAICompatibleASR(
            endpoint: SpeechServiceEndpoint("https://public-asr.example.org/v1"),
            model: "whisper-1"
        ) { _ in
            await asrTransportCalls.increment()
            return (Data(#"{"text":"不应发送"}"#.utf8), 200)
        }
        let ttsTransportCalls = Counter()
        let publicTTS = try OpenAICompatibleTTS(
            endpoint: SpeechServiceEndpoint("https://public-tts.example.org/v1"),
            model: "tts-1",
            voice: "alloy"
        ) { _ in
            await ttsTransportCalls.increment()
            return (AsyncThrowingStream { $0.finish() }, 200)
        }

        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: publicASR,
            ttsMode: .externalOpenAICompatible,
            externalTTS: publicTTS
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        phone.onEvent = { events.append($0) }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // Test 1: Public ASR blocked by live DataPolicy.local with 0 network calls.
        let turnASR = UUID()
        phone.sendControl(.startTalk(turnID: turnASR))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnASR))
        for _ in 0..<100 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnASR }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await asrTransportCalls.count == 0)
        let asrErrEvent = events.first { if case .error(let m) = $0 { return m.contains("本地数据策略") }; return false }
        #expect(asrErrEvent != nil)

        // Test 2: Loopback ASR allowed, but public TTS blocked by live DataPolicy.local with 0 TTS network calls.
        let loopbackASR = ScriptedASR(
            reply: "暂停",
            calls: Counter(),
            receivedPrompts: Recorder(),
            receivedPCMBytes: Recorder()
        )
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: loopbackASR,
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: publicTTS
        )
        events.removeAll()
        let turnTTS = UUID()
        phone.sendControl(.startTalk(turnID: turnTTS))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnTTS))
        for _ in 0..<100 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnTTS }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await ttsTransportCalls.count == 0)
        let ttsErrEvent = events.first { if case .error(let m) = $0 { return m.contains("本地数据策略") }; return false }
        #expect(ttsErrEvent != nil)

        // Switching from .realtime to .local cleanly shuts down active Realtime cloud session.
        let switcher = Controller()
        switcher.applyDataPolicy(.realtime, allowLAN: false)
        switcher.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")
        #expect(switcher.realtimeEnabled)
        #expect(switcher.realtimeHub.isRealtimeReady)

        switcher.applyDataPolicy(.local, allowLAN: false)
        #expect(!switcher.realtimeEnabled)
        #expect(!switcher.realtimeHub.isRealtimeReady)
        #expect(switcher.realtimeHub.isLocalVoiceReady)
    }

    @Test func splitTTSSentencesPreservesShortRepliesAndSplitsLongMultiSentenceReplies() {
        // Short single or multi-sentence replies (<= 30 chars) stay unsplit to avoid extra HTTP round-trips.
        #expect(LocalVoicePipeline.splitTTSSentences("客厅灯开着呢。") == ["客厅灯开着呢。"])
        #expect(LocalVoicePipeline.splitTTSSentences("客厅灯开着呢。厨房灯关着。") == ["客厅灯开着呢。厨房灯关着。"])

        // Long single sentence without terminal split stays unsplit.
        let singleLong = "这是一段超过三十个字符但是没有中间句号问号感叹号的长单句回复内容"
        #expect(LocalVoicePipeline.splitTTSSentences(singleLong) == [singleLong])

        // Long multi-sentence reply splits cleanly into natural chunks with first sentence >= 8 chars.
        let multiLong = "客厅灯现在是开着的，你可以放心。厨房灯目前处于关闭状态，需要我再帮你确认其他房间吗？"
        let parts = LocalVoicePipeline.splitTTSSentences(multiLong)
        #expect(parts == [
            "客厅灯现在是开着的，你可以放心。",
            "厨房灯目前处于关闭状态，需要我再帮你确认其他房间吗？"
        ])

        // Very short opening sentence (< 8 chars) merges into the second sentence.
        let shortLead = "好的！客厅灯现在已经查清楚是开着的。厨房灯和过道灯目前都是关闭状态。"
        let mergedParts = LocalVoicePipeline.splitTTSSentences(shortLead)
        #expect(mergedParts == [
            "好的！客厅灯现在已经查清楚是开着的。",
            "厨房灯和过道灯目前都是关闭状态。"
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func longMultiSentenceTTSStreamsBySentenceAndInterruptAfterFirstLeavesZeroResidual() async throws {
        let asrCalls = Counter()
        let ttsCalls = Counter()
        let ttsTexts = Recorder<String>()
        let slowChunks = (0..<6).map { i in Data(repeating: UInt8(0x60 + i), count: 1920) }

        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        let longReply = "客厅灯现在是开着的，你可以放心。厨房灯目前处于关闭状态，需要我再帮你确认其他房间吗？"
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b",
            policy: .local
        ) { _ in
            let payload: JSONDict = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": longReply]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "给我详细介绍一下情况",
                calls: asrCalls,
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: slowChunks,
                chunkDelay: .milliseconds(35),
                calls: ttsCalls,
                receivedTexts: ttsTexts
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioChunks = 0
        var interrupted = false
        var staleAfterInterrupt = 0
        phone.onEvent = { ev in
            events.append(ev)
            if case .interrupted = ev { interrupted = true }
        }
        phone.onAudioDown = { pcm in
            audioChunks += 1
            if interrupted { staleAfterInterrupt += pcm.count }
        }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1. Full turn streams both sentences sequentially and records structured latency metrics.
        let turnFull = UUID()
        phone.sendControl(.startTalk(turnID: turnFull))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnFull))
        for _ in 0..<160 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnFull }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await ttsCalls.count == 2)
        #expect(await ttsTexts.items == [
            "客厅灯现在是开着的，你可以放心。",
            "厨房灯目前处于关闭状态，需要我再帮你确认其他房间吗？"
        ])
        #expect(audioChunks == slowChunks.count * 2)
        let fullMetrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(fullMetrics.path == "llm")
        #expect(!fullMetrics.canceled)
        #expect(fullMetrics.asrMs >= 0 && fullMetrics.planMs >= 0 && fullMetrics.ttsTTFBMs >= 0 && fullMetrics.ttsTotalMs >= 0 && fullMetrics.e2eMs >= 0)

        // 2. Clear TTS cache so turnCut exercises live multi-sentence streaming; interrupt right after first sentence chunks start:
        //    second sentence is never synthesized and 0 stale bytes leak.
        controller.realtimeHub.localVoicePipeline.ttsCache.removeAll()
        let callsBeforeInterrupt = await ttsCalls.count
        let chunksBeforeInterrupt = audioChunks
        interrupted = false
        staleAfterInterrupt = 0
        let turnCut = UUID()
        phone.sendControl(.startTalk(turnID: turnCut))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnCut))
        for _ in 0..<120 where audioChunks < chunksBeforeInterrupt + 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        phone.sendControl(.interrupt)
        for _ in 0..<80 where !interrupted {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(260))
        #expect(staleAfterInterrupt == 0)
        #expect(await ttsCalls.count == callsBeforeInterrupt + 1)
        let canceledMetrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(canceledMetrics.canceled)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func fastPathVoiceTurnRecordsFastMetricsWithZeroLLMCalls() async throws {
        let ha = MockHAMeter(["light.living": "on"])
        let llmCalls = Counter()
        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.bindings = try HomeBinding.parse("客厅灯=light.living")
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b",
            policy: .local
        ) { _ in
            await llmCalls.increment()
            return try makeChatToolResponse(name: CompatibleBrain.statusToolName, arguments: #"{"names":["客厅灯"]}"#)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "客厅灯开着吗",
                calls: Counter(),
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: [Data(repeating: 0x12, count: 1920)],
                chunkDelay: nil,
                calls: Counter(),
                receivedTexts: Recorder()
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)
        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        phone.onEvent = { events.append($0) }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makeSyntheticPCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnID))
        for _ in 0..<120 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(await llmCalls.count == 0)
        #expect(ha.writeCount == 0)
        let metrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(metrics.path == "fast")
        #expect(!metrics.canceled)
        #expect(metrics.ttsTTFBMs >= 0)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func localTextTurnRespectsSpeakReplyCacheAndZeroResidualInterrupt() async throws {
        let ttsCalls = Counter()
        let ttsTexts = Recorder<String>()
        let slowChunks = (0..<6).map { i in Data(repeating: UInt8(0x40 + i), count: 1920) }

        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b",
            policy: .local
        ) { _ in
            let payload: JSONDict = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "今天天气很舒服，适合出门散步。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: ScriptedASR(
                reply: "unused",
                calls: Counter(),
                receivedPrompts: Recorder(),
                receivedPCMBytes: Recorder()
            ),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: ScriptedTTS(
                chunks: slowChunks,
                chunkDelay: .milliseconds(30),
                calls: ttsCalls,
                receivedTexts: ttsTexts
            ),
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioChunks = 0
        var interrupted = false
        var staleAfterInterrupt = 0
        phone.onEvent = { ev in
            events.append(ev)
            if case .interrupted = ev { interrupted = true }
        }
        phone.onAudioDown = { pcm in
            audioChunks += 1
            if interrupted { staleAfterInterrupt += pcm.count }
        }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1. Keyboard textTurn (speakReply: false) stays 100% silent (0 TTS calls, 0 audioDown frames)
        let silentTurn = UUID()
        phone.sendControl(.textTurn(turnID: silentTurn, text: "今天天气怎么样", speakReply: false))
        for _ in 0..<120 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == silentTurn }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await ttsCalls.count == 0)
        #expect(audioChunks == 0)

        // 2. Hands-free textTurn (speakReply: true) streams 24kHz PCM audioDown + assistantAudioDone
        let spokenTurn1 = UUID()
        phone.sendControl(.textTurn(turnID: spokenTurn1, text: "今天天气怎么样", speakReply: true))
        for _ in 0..<160 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == spokenTurn1 }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await ttsCalls.count == 1)
        #expect(audioChunks == slowChunks.count)
        #expect(events.contains(.assistantAudioDone(turnID: spokenTurn1)))

        // 3. Second identical spoken textTurn hits 0ms PCM cache (0 additional TTS calls, same 24kHz audioDown)
        let spokenTurn2 = UUID()
        phone.sendControl(.textTurn(turnID: spokenTurn2, text: "今天天气怎么样", speakReply: true))
        for _ in 0..<120 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == spokenTurn2 }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await ttsCalls.count == 1)
        #expect(audioChunks == slowChunks.count * 2)
        let cachedMetrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(cachedMetrics.ttsCacheHit)

        // 4. Clear cache and verify immediate barge-in interrupt leaves 0 residual audioDown bytes
        controller.realtimeHub.localVoicePipeline.ttsCache.removeAll()
        let beforeCut = audioChunks
        interrupted = false
        staleAfterInterrupt = 0
        let cutTurn = UUID()
        phone.sendControl(.textTurn(turnID: cutTurn, text: "今天天气怎么样", speakReply: true))
        for _ in 0..<120 where audioChunks < beforeCut + 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        phone.sendControl(.interrupt)
        for _ in 0..<80 where !interrupted {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(240))
        #expect(staleAfterInterrupt == 0)
        let canceledMetrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(canceledMetrics.canceled)
    }
}
