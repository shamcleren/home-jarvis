import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private actor EventTimeline {
    private(set) var events = [String]()
    func record(_ event: String) { events.append(event) }
}

private actor AsyncGate {
    private var opened = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private actor SafeCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor SafeRecorder<T: Sendable> {
    private(set) var items = [T]()
    func append(_ value: T) { items.append(value) }
}

private struct MockASR: LocalASRProvider, Sendable {
    let transcript: String
    func transcribe(pcm16k: Data, language: String) async throws -> String { transcript }
    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String { transcript }
    func probe() async throws -> String { "mock-asr ok" }
}

private struct GatedTTS: LocalTTSProvider, Sendable {
    let chunks: [Data]
    let chunkDelay: Duration?
    let calls: SafeCounter
    let receivedClauses: SafeRecorder<String>
    let onFirstChunk: (@Sendable () async -> Void)?

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let chunks = self.chunks
        let delay = self.chunkDelay
        let calls = self.calls
        let receivedClauses = self.receivedClauses
        let onFirstChunk = self.onFirstChunk

        return AsyncThrowingStream { continuation in
            let task = Task {
                await calls.increment()
                await receivedClauses.append(text)
                for (idx, chunk) in chunks.enumerated() {
                    if Task.isCancelled { break }
                    if let delay {
                        do { try await Task.sleep(for: delay) } catch { break }
                    }
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                    if idx == 0, let onFirstChunk {
                        await onFirstChunk()
                    }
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

private func makePCM24k(seconds: Double = 0.2) -> Data {
    let samples = max(2, Int((Double(LocalAudioCodec.ttsSampleRate) * seconds).rounded()))
    var pcm = Data(capacity: samples * 2)
    for i in 0..<samples {
        let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(LocalAudioCodec.ttsSampleRate)
        let sample = Int16(max(-32767, min(32767, Int((sin(phase) * 10_000.0).rounded()))))
        var le = sample.littleEndian
        withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
    }
    return pcm
}

private func makeSSELine(_ jsonObject: [String: Any]) throws -> Data {
    let json = try JSONSerialization.data(withJSONObject: jsonObject)
    let text = String(decoding: json, as: UTF8.self)
    return Data("data: \(text)\n\n".utf8)
}

@Suite("v0.4.6 Streaming Voice & TTS Preset Tests")
struct StreamingVoiceTests {

    // MARK: - 1. CompatibleEndpoint SSE Parsing, Fallback, Cancellation, DataPolicy

    @Test func sseParsesChunkedUTF8ContentAndDone() async throws {
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let line1 = try makeSSELine([
            "choices": [["delta": ["role": "assistant", "content": "今晚客厅温度"], "finish_reason": NSNull()]]
        ])
        let line2 = try makeSSELine([
            "choices": [["delta": ["content": "很舒服，需要开灯吗？"], "finish_reason": NSNull()]]
        ])
        let line3 = try makeSSELine([
            "choices": [["delta": [:], "finish_reason": "stop"]]
        ])
        let fullPayload = Data(": keep-alive\r\n".utf8) + line1 + line2 + line3 + Data("data: [DONE]\r\n".utf8)

        // Split into awkward 7-byte slices to verify multi-byte UTF-8 safety across chunk boundaries.
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { request in
                #expect(request.url == endpoint.chatURL)
                let bodyJSON = try #require(request.httpBody).withUnsafeBytes { _ in
                    try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                }
                #expect(bodyJSON?["stream"] as? Bool == true)
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    var offset = fullPayload.startIndex
                    while offset < fullPayload.endIndex {
                        let next = fullPayload.index(offset, offsetBy: min(7, fullPayload.distance(from: offset, to: fullPayload.endIndex)))
                        continuation.yield(Data(fullPayload[offset..<next]))
                        offset = next
                    }
                    continuation.finish()
                }
                return (stream, 200, "text/event-stream; charset=utf-8")
            }
        )

        let deltas = SafeRecorder<String>()
        let plan = try await brain.planStreaming(
            "你好",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: nil,
            onContentDelta: { delta in
                await deltas.append(delta)
            }
        )

        #expect(plan.steps.isEmpty)
        #expect(plan.reply == "今晚客厅温度很舒服，需要开灯吗？")
        #expect(await deltas.items == ["今晚客厅温度", "很舒服，需要开灯吗？"])
    }

    @Test func sseAssemblesIncrementalToolCallsAndMutesSpokenDeltas() async throws {
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let chunk1 = try makeSSELine([
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_home_1",
                        "type": "function",
                        "function": ["name": "home_control", "arguments": "{\"action\":\"turn_"]
                    ]]
                ],
                "finish_reason": NSNull()
            ]]
        ])
        let chunk2 = try makeSSELine([
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "function": ["arguments": "on\",\"target\":\"客厅灯\"}"]
                    ]]
                ],
                "finish_reason": NSNull()
            ]]
        ])
        // Even if a quirky model emits stray text after tool_calls, it must never reach spoken deltas.
        let chunk3 = try makeSSELine([
            "choices": [[
                "delta": ["content": "这段不应被提前朗读"],
                "finish_reason": "tool_calls"
            ]]
        ])

        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(chunk1)
                    continuation.yield(chunk2)
                    continuation.yield(chunk3)
                    continuation.yield(Data("data: [DONE]\n".utf8))
                    continuation.finish()
                }
                return (stream, 200, "text/event-stream")
            }
        )

        let spokenDeltas = SafeRecorder<String>()
        let plan = try await brain.planStreaming(
            "打开客厅灯",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: ["客厅灯"],
            onContentDelta: { delta in
                await spokenDeltas.append(delta)
            }
        )

        #expect(await spokenDeltas.items.isEmpty)
        #expect(plan.steps == [ToolCall(.homeOn, text: "客厅灯")])
    }

    @Test func sseFallsBackGracefullyOnPlainJSONResponse() async throws {
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let plainJSON = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "finish_reason": "stop",
                "message": [
                    "role": "assistant",
                    "content": "好的，这是普通 JSON 降级回复。"
                ]
            ]]
        ])

        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(plainJSON)
                    continuation.finish()
                }
                return (stream, 200, "application/json")
            }
        )

        let deltas = SafeRecorder<String>()
        let plan = try await brain.planStreaming(
            "在吗",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: nil,
            onContentDelta: { delta in await deltas.append(delta) }
        )

        #expect(plan.steps.isEmpty)
        #expect(plan.reply == "好的，这是普通 JSON 降级回复。")
        #expect(await deltas.items.isEmpty)
    }

    @Test func sseCancellationStopsUnderlyingStreamImmediately() async throws {
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let terminated = AsyncGate()
        let firstDeltaReceived = AsyncGate()

        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.onTermination = { _ in
                        Task { await terminated.open() }
                    }
                    if let first = try? makeSSELine([
                        "choices": [["delta": ["content": "先吐出第一段，"], "finish_reason": NSNull()]]
                    ]) {
                        continuation.yield(first)
                    }
                    // Intentionally keep stream open until cancelled.
                }
                return (stream, 200, "text/event-stream")
            }
        )

        let task = Task {
            try await brain.planStreaming(
                "讲个长故事",
                context: [],
                state: "",
                mediaOnly: false,
                fixtures: nil,
                onContentDelta: { _ in
                    await firstDeltaReceived.open()
                }
            )
        }

        await firstDeltaReceived.wait()
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("取消后的流式任务不应正常完成")
        } catch is CancellationError {
            // Expected
        }
        await terminated.wait()
    }

    @Test func sseEnforcesDataPolicyLocalBlockingPublicHost() async throws {
        let publicEndpoint = try CompatibleEndpoint("https://api.example.com/v1")
        #expect(throws: Problem.self) {
            _ = try CompatibleBrain(endpoint: publicEndpoint, model: "gpt-4o-mini", policy: .local)
        }
    }

    // MARK: - 2. StreamingClauseBuffer Tests

    @Test func clauseBufferSplitsFirstClauseEarlyAtSoftPauseAndPreservesAllChars() {
        var buffer = StreamingClauseBuffer()
        var clauses = [String]()

        // Under 10 effective chars before comma -> should not split yet.
        clauses.append(contentsOf: buffer.append("你好，"))
        #expect(clauses.isEmpty)

        // Accumulate >= 10 effective chars and hit a soft pause comma -> emit first clause early!
        clauses.append(contentsOf: buffer.append("今天家里客厅的温度很舒服，"))
        #expect(clauses == ["你好，今天家里客厅的温度很舒服，"])

        // Subsequent clause should wait for strong sentence-ending punctuation (not short comma).
        clauses.append(contentsOf: buffer.append("不用开空调，"))
        #expect(clauses.count == 1)

        clauses.append(contentsOf: buffer.append("放心吧。"))
        #expect(clauses == [
            "你好，今天家里客厅的温度很舒服，",
            "不用开空调，放心吧。"
        ])

        // Trailing fragment without terminal punctuation is emitted cleanly on flush().
        clauses.append(contentsOf: buffer.append("晚点我再提醒你"))
        #expect(clauses.count == 2)
        clauses.append(contentsOf: buffer.flush())
        #expect(clauses == [
            "你好，今天家里客厅的温度很舒服，",
            "不用开空调，放心吧。",
            "晚点我再提醒你"
        ])
        #expect(clauses.joined() == "你好，今天家里客厅的温度很舒服，不用开空调，放心吧。晚点我再提醒你")
        // Second flush must yield nothing (no duplication).
        #expect(buffer.flush().isEmpty)
    }

    @Test func clauseBufferProtectsDecimalsClockTimesAndUnclosedQuotes() {
        var buffer = StreamingClauseBuffer()
        var clauses = [String]()

        // Decimal 20.5 and streaming clock time 7:30 split across chunks must never break mid-token.
        clauses.append(contentsOf: buffer.append("现在室内温度大约是 20.5 度且闹钟设在明天早上 7:"))
        #expect(clauses.isEmpty)
        clauses.append(contentsOf: buffer.append("30 响铃，"))
        #expect(clauses == ["现在室内温度大约是 20.5 度且闹钟设在明天早上 7:30 响铃，"])

        // Unclosed quote/bracket must not split on inner comma or inner punctuation.
        var quoteBuffer = StreamingClauseBuffer()
        let duringQuote = quoteBuffer.append("我刚刚帮你查了一下「客厅灯、厨房灯和过道灯，")
        #expect(duringQuote.isEmpty)
        let afterClose = quoteBuffer.append("目前全部都是关闭状态」。")
        #expect(afterClose == ["我刚刚帮你查了一下「客厅灯、厨房灯和过道灯，目前全部都是关闭状态」。"])

        // Pure punctuation or empty deltas are filtered out.
        var punctBuffer = StreamingClauseBuffer()
        #expect(punctBuffer.append("   ...！？\n").isEmpty)
        #expect(punctBuffer.flush().isEmpty)
    }

    // MARK: - 3. LocalVoicePipeline Parallel Streaming Proof & 0-Leak Barge-In

    @Test(.timeLimit(.minutes(1)))
    @MainActor func pipelineEmitsFirstAudioBeforeLLMFinishesFinalDelta() async throws {
        let timeline = EventTimeline()
        let firstAudioSentGate = AsyncGate()
        let ttsCalls = SafeCounter()
        let ttsClauses = SafeRecorder<String>()

        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    let producer = Task {
                        // First clause (>= 10 effective chars + comma) -> triggers immediate parallel TTS!
                        if let c1 = try? makeSSELine([
                            "choices": [["delta": ["content": "今晚客厅已经帮你整理好了，"], "finish_reason": NSNull()]]
                        ]) {
                            continuation.yield(c1)
                        }
                        // Block LLM until iPhone has actually received the first 24 kHz audioDown frame!
                        await firstAudioSentGate.wait()
                        await timeline.record("llm_final_delta_sent")
                        if let c2 = try? makeSSELine([
                            "choices": [["delta": ["content": "电影随时可以开始播放。"], "finish_reason": "stop"]]
                        ]) {
                            continuation.yield(c2)
                        }
                        continuation.yield(Data("data: [DONE]\n".utf8))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in producer.cancel() }
                }
                return (stream, 200, "text/event-stream")
            }
        )

        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: MockASR(transcript: "客厅准备好了吗"),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: GatedTTS(
                chunks: [Data(repeating: 0x11, count: 1920)],
                chunkDelay: nil,
                calls: ttsCalls,
                receivedClauses: ttsClauses,
                onFirstChunk: nil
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
        phone.onEvent = { ev in events.append(ev) }
        phone.onAudioDown = { _ in
            audioChunks += 1
            if audioChunks == 1 {
                Task {
                    await timeline.record("audio_first_chunk")
                    await firstAudioSentGate.open()
                }
            }
        }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makePCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnID))

        for _ in 0..<200 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // Strict proof: first audioDown frame arrived at iPhone BEFORE LLM emitted its final text delta!
        #expect(await timeline.events == ["audio_first_chunk", "llm_final_delta_sent"])
        #expect(await ttsCalls.count == 2)
        #expect(await ttsClauses.items == [
            "今晚客厅已经帮你整理好了，",
            "电影随时可以开始播放。"
        ])
        #expect(audioChunks == 2)

        let metrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(metrics.path == "llm")
        #expect(!metrics.canceled)
        #expect(metrics.llmTTFTMs >= 0)
        #expect(metrics.firstAudioMs >= 0)
        #expect(metrics.ttsTTFBMs >= 0)
        #expect(metrics.e2eMs >= 0)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func bargeInInterruptDuringFirstClauseAbortsLLMAndTTSWithZeroLeakedBytes() async throws {
        let llmTerminated = AsyncGate()
        let ttsCalls = SafeCounter()
        let ttsClauses = SafeRecorder<String>()

        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.onTermination = { _ in
                        Task { await llmTerminated.open() }
                    }
                    let producer = Task {
                        if let c1 = try? makeSSELine([
                            "choices": [["delta": ["content": "这是一段很长的第一句播报内容，"], "finish_reason": NSNull()]]
                        ]) {
                            continuation.yield(c1)
                        }
                        // Pause before second clause so interrupt happens mid-first-clause.
                        try? await Task.sleep(for: .seconds(5))
                        if !Task.isCancelled, let c2 = try? makeSSELine([
                            "choices": [["delta": ["content": "第二句绝对不应该被播报出来。"], "finish_reason": "stop"]]
                        ]) {
                            continuation.yield(c2)
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in
                        producer.cancel()
                        Task { await llmTerminated.open() }
                    }
                }
                return (stream, 200, "text/event-stream")
            }
        )

        let slowChunks = (0..<8).map { Data(repeating: UInt8(0x20 + $0), count: 1920) }
        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: MockASR(transcript: "给我讲一段长内容"),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: GatedTTS(
                chunks: slowChunks,
                chunkDelay: .milliseconds(35),
                calls: ttsCalls,
                receivedClauses: ttsClauses,
                onFirstChunk: nil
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
        var staleBytesAfterInterrupt = 0
        phone.onEvent = { ev in
            events.append(ev)
            if case .interrupted = ev { interrupted = true }
        }
        phone.onAudioDown = { pcm in
            audioChunks += 1
            if interrupted { staleBytesAfterInterrupt += pcm.count }
        }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makePCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnID))

        // Wait until first 1-2 audio chunks of clause 1 arrive, then barge-in interrupt.
        for _ in 0..<120 where audioChunks < 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        phone.sendControl(.interrupt)
        for _ in 0..<80 where !interrupted {
            try await Task.sleep(for: .milliseconds(20))
        }
        await llmTerminated.wait()
        try await Task.sleep(for: .milliseconds(260))

        #expect(staleBytesAfterInterrupt == 0)
        #expect(await ttsCalls.count == 1)
        let metrics = try #require(controller.realtimeHub.localVoicePipeline.lastTurnMetrics)
        #expect(metrics.canceled)
    }

    // MARK: - 4. Streaming Tool Call Guard + Unified ExecutionPolicy & Verification

    @Test(.timeLimit(.minutes(1)))
    @MainActor func streamingHomeControlToolCallNeverSpeaksFragmentAndVerifiesState() async throws {
        let haCalls = SafeRecorder<String>()
        let ha = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "test-token",
            verificationDelaysMs: [1],
            transport: { request in
                let method = (request.httpMethod ?? "GET").uppercased()
                let path = request.url?.path ?? ""
                await haCalls.append("\(method) \(path)")
                if method == "POST", path == "/api/services/light/turn_on" {
                    return (Data("[]".utf8), 200)
                }
                if method == "GET", path == "/api/states/light.living" {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "entity_id": "light.living",
                        "state": "on",
                        "attributes": [:]
                    ])
                    return (body, 200)
                }
                return (Data("{}".utf8), 404)
            }
        )

        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    if let c1 = try? makeSSELine([
                        "choices": [[
                            "delta": [
                                "tool_calls": [[
                                    "index": 0,
                                    "id": "call_1",
                                    "type": "function",
                                    "function": ["name": "home_control", "arguments": "{\"action\":\"turn_on\",\"target\":\"客厅灯\"}"]
                                ]]
                            ],
                            "finish_reason": "tool_calls"
                        ]]
                    ]) {
                        continuation.yield(c1)
                    }
                    continuation.yield(Data("data: [DONE]\n".utf8))
                    continuation.finish()
                }
                return (stream, 200, "text/event-stream")
            }
        )

        let ttsCalls = SafeCounter()
        let ttsClauses = SafeRecorder<String>()
        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.hub = ha
        controller.bindings = [HomeBinding(name: "客厅灯", entity: "light.living")]
        controller.configureCompatible(brain)
        controller.configureLocalSpeech(
            asrMode: .externalOpenAICompatible,
            externalASR: MockASR(transcript: "帮我把客厅灯打开"),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: GatedTTS(
                chunks: [Data(repeating: 0x33, count: 1920)],
                chunkDelay: nil,
                calls: ttsCalls,
                receivedClauses: ttsClauses,
                onFirstChunk: nil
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
        phone.onEvent = { ev in events.append(ev) }
        phone.connect(to: pair)
        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let turnID = UUID()
        phone.sendControl(.startTalk(turnID: turnID))
        phone.sendAudioUp(makePCM24k(seconds: 0.2))
        phone.sendControl(.commitTalk(turnID: turnID))

        for _ in 0..<160 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // Verify HA write + state verification read both executed.
        let recordedHA = await haCalls.items
        #expect(recordedHA.contains("POST /api/services/light/turn_on"))
        #expect(recordedHA.contains("GET /api/states/light.living"))

        // Only the final verified reply is spoken once (zero premature fragments).
        let spoken = await ttsClauses.items
        #expect(spoken.count == 1)
        #expect(spoken[0].contains("客厅灯"))
    }

    // MARK: - 5. Chinese TTS Presets Verification

    @Test func localTTSPresetsContainAllCuratedEnginesAndApplyCleanlyToDraft() throws {
        #expect(LocalTTSPreset.all.count == 5)
        #expect(LocalTTSPreset.recommended == .kokoroXiaoxiao)

        #expect(LocalTTSPreset.kokoroXiaoxiao.address == "http://127.0.0.1:8880/v1")
        #expect(LocalTTSPreset.kokoroXiaoxiao.model == "kokoro")
        #expect(LocalTTSPreset.kokoroXiaoxiao.voice == "zf_xiaoxiao")
        #expect(LocalTTSPreset.kokoroXiaoxiao.responseFormat == .pcm)
        #expect(!LocalTTSPreset.kokoroXiaoxiao.usesAppleSystem)

        #expect(LocalTTSPreset.kokoroYunxi.voice == "zm_yunxi")
        #expect(LocalTTSPreset.cosyVoice2.address == "http://127.0.0.1:8881/v1")
        #expect(LocalTTSPreset.qwen3TTSMLX.address == "http://127.0.0.1:8882/v1")
        #expect(LocalTTSPreset.appleSystem.usesAppleSystem)
        #expect(LocalTTSPreset.appleSystem.note.contains("Siri"))

        // Every external preset must validate as a loopback endpoint under DataPolicy.local.
        for preset in LocalTTSPreset.all where !preset.usesAppleSystem {
            let ep = try SpeechServiceEndpoint(preset.address)
            #expect(ep.isLoopback)
            try ep.validate(against: .local, allowLAN: false)
        }

        // Applying presets to TTSDraft updates fields cleanly and clears stale unsaved key on address change.
        var draft = LocalSpeechSettings.TTSDraft()
        draft.key = "stale-secret"
        draft.applyPreset(.cosyVoice2)
        #expect(draft.mode == .externalOpenAICompatible)
        #expect(draft.address == "http://127.0.0.1:8881/v1")
        #expect(draft.model == "cosyvoice2-0.5b")
        #expect(draft.voice == "zh_female_natural")
        #expect(draft.responseFormat == .pcm)
        #expect(draft.key.isEmpty)

        draft.applyPreset(.appleSystem)
        #expect(draft.mode == .appleSystem)

        draft.applyPreset(.kokoroXiaoxiao)
        #expect(draft.mode == .externalOpenAICompatible)
        #expect(draft.voice == "zf_xiaoxiao")
    }
}
