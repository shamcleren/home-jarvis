import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private typealias JSONObject = [String: Any]

private actor BytesRecorder {
    private(set) var requests: [Data] = []
    func append(_ data: Data) { requests.append(data) }
    var last: Data? { requests.last }
}

private actor ScriptedHAMock {
    private(set) var gets: [String] = []
    private(set) var posts: [(path: String, entity: String)] = []
    private var states: [String: (state: String, brightness: Int?)]
    var bulkDelayMs: Int = 0

    init(_ states: [String: (state: String, brightness: Int?)]) {
        self.states = states
    }

    func setBulkDelay(ms: Int) {
        bulkDelayMs = ms
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = request.url?.path ?? ""

        if method == "POST", path.hasPrefix("/api/services/") {
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? JSONObject }
            let entity = body?["entity_id"] as? String ?? ""
            posts.append((path, entity))
            if path.hasSuffix("/turn_off") {
                states[entity] = ("off", nil)
            } else if path.hasSuffix("/turn_on") {
                let pct = body?["brightness_pct"] as? Int
                states[entity] = ("on", pct.map { Int((Double($0) * 255.0 / 100.0).rounded()) })
            }
            return (Data("[]".utf8), 200)
        }

        gets.append(path)
        if path == "/api/states" {
            if bulkDelayMs > 0 {
                try await Task.sleep(for: .milliseconds(bulkDelayMs))
            }
            let list: [JSONObject] = states.map { entity, info in
                var attrs: JSONObject = [:]
                if let b = info.brightness { attrs["brightness"] = b }
                return ["entity_id": entity, "state": info.state, "attributes": attrs]
            }
            return (try JSONSerialization.data(withJSONObject: list), 200)
        }

        if path.hasPrefix("/api/states/") {
            let entity = String(path.dropFirst("/api/states/".count))
            guard let info = states[entity] else { return (Data("{}".utf8), 404) }
            var attrs: JSONObject = [:]
            if let b = info.brightness { attrs["brightness"] = b }
            let obj: JSONObject = ["entity_id": entity, "state": info.state, "attributes": attrs]
            return (try JSONSerialization.data(withJSONObject: obj), 200)
        }

        return (Data("{}".utf8), 404)
    }
}

private func makeToolCallReply(name: String, arguments: String) throws -> (Data, Int) {
    let payload: JSONObject = [
        "id": "chatcmpl-upgrade",
        "object": "chat.completion",
        "choices": [[
            "index": 0,
            "finish_reason": "tool_calls",
            "message": [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_upgrade_1",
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

private func makeTextReply(_ text: String) throws -> (Data, Int) {
    let payload: JSONObject = [
        "id": "chatcmpl-upgrade-text",
        "object": "chat.completion",
        "choices": [[
            "index": 0,
            "finish_reason": "stop",
            "message": [
                "role": "assistant",
                "content": text
            ]
        ]]
    ]
    return (try JSONSerialization.data(withJSONObject: payload), 200)
}

private actor SpokenRecorder {
    private(set) var clauses: [String] = []
    func append(_ text: String) { clauses.append(text) }
}

private struct RecordingTTS: LocalTTSProvider, Sendable {
    let recorder: SpokenRecorder
    let chunkDelayMs: Int

    init(recorder: SpokenRecorder, chunkDelayMs: Int = 0) {
        self.recorder = recorder
        self.chunkDelayMs = chunkDelayMs
    }

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let recorder = self.recorder
        let delay = self.chunkDelayMs
        return AsyncThrowingStream { continuation in
            let task = Task {
                await recorder.append(text)
                if delay > 0 {
                    try await Task.sleep(for: .milliseconds(delay))
                }
                try Task.checkCancellation()
                // Yield one valid 24kHz Int16 frame (1920 bytes = 40ms)
                continuation.yield(Data(repeating: 1, count: LocalAudioCodec.defaultTTSFrameBytes))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func probe() async throws -> String { "ok" }
}

private struct FixedASR: LocalASRProvider, Sendable {
    let text: String
    func transcribe(pcm16k: Data, language: String) async throws -> String { text }
    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String { text }
    func probe() async throws -> String { "ok" }
}

private final class LinkCapture: @unchecked Sendable {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var _audioChunks = [Data]()

        func record(_ data: Data) {
            lock.withLock {
                // StreamFrame binary wire format: 1-byte kind (0x02 = audioDown) + 4-byte BE length + payload
                if data.count >= 5, data[data.startIndex] == 0x02 {
                    _audioChunks.append(Data(data.dropFirst(5)))
                }
            }
        }

        var audioChunks: [Data] { lock.withLock { _audioChunks } }
    }

    private let sink = Sink()
    let link: RealtimeLink

    init() {
        let token = NSObject()
        let (stream, _) = AsyncStream<StreamFrame>.makeStream()
        let sink = self.sink
        self.link = RealtimeLink(
            id: ObjectIdentifier(token),
            incoming: stream,
            sendRaw: { data in sink.record(data) },
            closeLink: {}
        )
    }

    var audioChunks: [Data] { sink.audioChunks }
}

@Suite struct VoiceUpgradeTests {

    // MARK: - 1. Request Slimming & Deduplication + Media Fast Path

    @Test func slimmedRequestBodyDeduplicatesEnumsAndStaysCompactForFullHomeInventory() async throws {
        let eighteenFixtures = [
            "客厅灯左键", "客厅灯右键", "客厅射灯", "客厅灯带",
            "房间开关左键", "房间开关右键", "卧室床头灯",
            "衣帽间主灯", "衣帽间灯带", "小房间顶灯",
            "厨房主灯", "厨房操作台灯",
            "过道灯", "玄关灯",
            "阳台灯", "卫生间主灯", "书房吸顶灯", "观影模式"
        ]
        let recorder = BytesRecorder()
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { request in
            if let body = request.httpBody {
                await recorder.append(body)
            }
            return try makeTextReply("好的。")
        }

        _ = try await brain.plan(
            "客厅灯开着吗",
            context: [],
            state: "实时状态：当前亮着【房间开关左键、客厅灯左键】，其余已绑定灯均关",
            mediaOnly: false,
            fixtures: eighteenFixtures
        )

        let rawData = try #require(await recorder.last)
        let rawText = String(decoding: rawData, as: UTF8.self)
        let body = try #require(JSONSerialization.jsonObject(with: rawData) as? JSONObject)
        let tools = try #require(body["tools"] as? [JSONObject])
        let messages = try #require(body["messages"] as? [JSONObject])
        let systemPrompt = try #require(messages[0]["content"] as? String)
        let userContent = try #require(messages[1]["content"] as? String)

        // Compact payload target: <= 4.1 KB even with 18 fixtures + 8 tools (down from ~9.5 KB before slimming).
        #expect(rawData.count <= 4_100, "瘦身后请求体应显著压缩（含 18 台设备 + 8 工具），实际为 \(rawData.count) 字节")

        // Fixture names must appear ONLY ONCE in systemPrompt (not repeated 3x inside home_status / home_control enums).
        for fixture in ["房间开关左键", "客厅灯左键", "衣帽间主灯", "厨房主灯"] {
            let occurrences = rawText.components(separatedBy: fixture).count - 1
            // Allow at most 1 occurrence in systemPrompt (+ optional 1 in live user snapshot if active).
            let systemOccurrences = systemPrompt.components(separatedBy: fixture).count - 1
            #expect(systemOccurrences == 1, "设备「\(fixture)」应在 systemPrompt 恰好出现 1 次，实际 \(systemOccurrences)")
            #expect(occurrences <= 2)
        }

        // Verify home_status and home_control schemas dropped the huge duplicate enum arrays.
        let statusFn = try #require(tools.compactMap { $0["function"] as? JSONObject }.first {
            ($0["name"] as? String) == CompatibleBrain.statusToolName
        })
        let statusItems = (((statusFn["parameters"] as? JSONObject)?["properties"] as? JSONObject)?["names"] as? JSONObject)?["items"] as? JSONObject
        #expect(statusItems?["type"] as? String == "string")
        #expect(statusItems?["enum"] == nil)

        let controlFn = try #require(tools.compactMap { $0["function"] as? JSONObject }.first {
            ($0["name"] as? String) == CompatibleBrain.homeControlToolName
        })
        let controlProps = ((controlFn["parameters"] as? JSONObject)?["properties"] as? JSONObject)
        #expect((controlProps?["target"] as? JSONObject)?["enum"] == nil)
        #expect((controlProps?["targets"] as? JSONObject)?["type"] as? String == "array")

        // Live snapshot goes into userContent (never systemPrompt) so KV cache prefix stays byte-stable.
        #expect(userContent.contains("实时状态：当前亮着【房间开关左键、客厅灯左键】"))
        #expect(!systemPrompt.contains("实时状态："))
        #expect(body["reasoning_effort"] as? String == "none")
    }

    @Test func expandedMediaFastPathMatchesNaturalVariantsAndBlocksUnsafeSentences() throws {
        let bindings = try HomeBinding.parse("""
        客厅灯=light.living
        房间开关左键=switch.bed_left
        房间开关右键=switch.bed_right
        """)
        let rooms: [RoomLighting: String] = [.bedroom: "switch.bed_right"]

        func match(_ sentence: String) throws -> CompatibleFastPath.Match? {
            let targets = try HomeTargets(sentence, bindings: bindings, rooms: rooms)
            return CompatibleFastPath.match(sentence, targets: targets, bindings: bindings)
        }

        // Positive colloquial & annotated media phrases (0ms fast path).
        #expect(try match("继续播放视频") == .media(ToolCall(.play)))
        #expect(try match("继续播") == .media(ToolCall(.play)))
        #expect(try match("暂停电影，我现在看的腾讯视频") == .media(ToolCall(.pause)))
        #expect(try match("先把视频停一下") == .media(ToolCall(.pause)))
        #expect(try match("帮我把视频暂停一下吧") == .media(ToolCall(.pause)))
        #expect(try match("音量稍微大一点") == .media(ToolCall(.adjustSystemVolume, value: 10)))
        #expect(try match("声音稍微小一点") == .media(ToolCall(.adjustSystemVolume, value: -10)))
        #expect(try match("把音量调大一点") == .media(ToolCall(.adjustSystemVolume, value: 10)))
        #expect(try match("把声音调小一点") == .media(ToolCall(.adjustSystemVolume, value: -10)))
        #expect(try match("恢复播放视频") == .media(ToolCall(.play)))

        // Strict safety negatives must NEVER trigger fast path.
        let unsafeSentences = [
            "别暂停视频",
            "不要继续播放视频",
            "他说暂停电影，我现在看的腾讯视频",
            "如果声音太大就调小一点",
            "暂停电影，顺便把客厅灯关了",
            "先把视频停一下然后开客厅灯",
            "暂停电影，打开客厅灯",
            "先别关，暂停电影",
            "把客厅灯停一下"
        ]
        for sentence in unsafeSentences {
            #expect(try match(sentence) == nil, "不安全句式「\(sentence)」禁止命中快路径")
        }
    }

    // MARK: - 2. 32-Device Bulk Status + Multi-Light Room Aggregation + Live Snapshot

    @Test func homeHubBulkReadStatusesHandlesUpTo32DevicesInSingleBulkGET() async throws {
        var lines = [String]()
        var stateMap = [String: (String, Int?)]()
        for idx in 1...32 {
            let entity = "light.lamp_\(idx)"
            lines.append("设备\(idx)=\(entity)")
            stateMap[entity] = (idx.isMultiple(of: 2) ? "on" : "off", idx.isMultiple(of: 2) ? 128 : nil)
        }
        let bindings = try HomeBinding.parse(lines.joined(separator: "\n"))
        let ha = ScriptedHAMock(stateMap)
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token", verificationDelaysMs: [0]) { req in
            try await ha.send(req)
        }

        let results = try await hub.readStatuses(bindings)
        #expect(results.count == 32)
        #expect(results[0] == "设备1已关")
        #expect(results[1] == "设备2已开，亮度 50%")
        #expect(results[31] == "设备32已开，亮度 50%")
        // Must issue ONLY ONE GET /api/states instead of 32 per-entity requests.
        #expect(await ha.gets == ["/api/states"])

        // 33 devices exceeds limit cleanly.
        let thirtyThree = bindings + [HomeBinding(name: "设备33", entity: "light.lamp_33")]
        await #expect(throws: Problem.self) {
            _ = try await hub.readStatuses(thirtyThree)
        }
    }

    @Test func bedroomMultiLightAggregationAndExcludeLivingRoomBatchControlWorkEndToEnd() async throws {
        let bindings = try HomeBinding.parse("""
        客厅灯左键=switch.living_left
        客厅灯右键=switch.living_right
        房间开关左键=switch.bed_left
        房间开关右键=switch.bed_right
        卧室床头灯=light.bed_lamp
        衣帽间主灯=switch.dressing_main
        厨房灯=switch.kitchen
        观影模式=scene.movie
        """)
        let rooms: [RoomLighting: String] = [
            .bedroom: "switch.bed_right",
            .dressing: "switch.dressing_main"
        ]

        // 1. Bedroom room generic phrase aggregates ALL bedroom fixtures (left + right + bedside lamp),
        //    excluding dressing room and scene.
        let bedroomTargets = ExecutionPolicy.resolveTargets("房间的灯", in: bindings, rooms: rooms)
        #expect(Set(bedroomTargets.map(\.name)) == Set(["房间开关左键", "房间开关右键", "卧室床头灯"]))

        // 2. Exclusion phrase "除了客厅以外的所有灯" excludes all living room lights and keeps every other non-scene light.
        let nonLivingTargets = ExecutionPolicy.resolveTargets("除了客厅以外的所有灯", in: bindings, rooms: rooms)
        #expect(Set(nonLivingTargets.map(\.name)) == Set([
            "房间开关左键", "房间开关右键", "卧室床头灯", "衣帽间主灯", "厨房灯"
        ]))

        // 3. End-to-end CompatibleBrain + Controller batch `home_control` using `targets` array + HA read-back verification.
        let ha = ScriptedHAMock([
            "switch.living_left": ("on", nil),
            "switch.living_right": ("on", nil),
            "switch.bed_left": ("on", nil),
            "switch.bed_right": ("on", nil),
            "light.bed_lamp": ("on", 200),
            "switch.dressing_main": ("on", nil),
            "switch.kitchen": ("on", nil)
        ])
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token", verificationDelaysMs: [0]) { req in
            try await ha.send(req)
        }
        let controller = await MainActor.run { () -> Controller in
            let c = Controller(hub: hub)
            c.bindings = bindings
            c.rooms = rooms
            c.confirmationMode = .autonomous
            return c
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { _ in
            try makeToolCallReply(
                name: CompatibleBrain.homeControlToolName,
                arguments: #"{"action":"turn_off","target":"除了客厅以外的所有灯"}"#
            )
        }
        await MainActor.run { controller.configureCompatible(brain) }

        let feedback = await controller.handle(.text("把除了客厅以外的所有灯都关了"))
        #expect(feedback.warning != true)
        #expect(feedback.answer?.contains("5 台设备都已经关上了") == true)

        let turnedOffEntities = Set(await ha.posts.map(\.entity))
        #expect(turnedOffEntities == Set([
            "switch.bed_left", "switch.bed_right", "light.bed_lamp", "switch.dressing_main", "switch.kitchen"
        ]))
        #expect(!turnedOffEntities.contains("switch.living_left"))
        #expect(!turnedOffEntities.contains("switch.living_right"))
    }

    @Test @MainActor func liveSnapshotInjectionSucceedsAndTimeoutFallbackNeverBlocksTurn() async throws {
        let bindings = try HomeBinding.parse("""
        客厅灯左键=switch.living_left
        房间开关左键=switch.bed_left
        房间开关右键=switch.bed_right
        """)
        let ha = ScriptedHAMock([
            "switch.living_left": ("on", nil),
            "switch.bed_left": ("on", nil),
            "switch.bed_right": ("off", nil)
        ])
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token", verificationDelaysMs: [0]) { req in
            try await ha.send(req)
        }
        let recorder = BytesRecorder()
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { req in
            if let body = req.httpBody { await recorder.append(body) }
            return try makeTextReply("房间开关左键还亮着呢。")
        }

        let controller = Controller(hub: hub)
        controller.bindings = bindings
        controller.rooms = [.bedroom: "switch.bed_right"]
        controller.configureCompatible(brain)

        let res1 = await controller.handle(.text("房间的灯还有一个没关的呀"))
        #expect(res1.warning != true)
        let req1 = try #require(await recorder.last)
        let text1 = String(decoding: req1, as: UTF8.self)
        #expect(text1.contains("实时状态：当前亮着【"))
        #expect(text1.contains("房间开关左键"))
        #expect(text1.contains("客厅灯左键"))

        // Slow HA (> 600ms) hits the 250ms timeout budget cleanly and never breaks or stalls the conversation.
        await ha.setBulkDelay(ms: 800)
        let start = ContinuousClock.now
        let res2 = await controller.handle(.text("帮我看看客厅灯适合调成什么氛围"))
        let elapsed = start.duration(to: .now).components
        let elapsedMs = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        #expect(res2.warning != true)
        #expect(elapsedMs < 650, "实时快照超时兜底应控制在 ~250ms 内，实际耗时 \(elapsedMs) ms")
    }

    // MARK: - 3. Ack-First Async Voice (Timing, Fast-Path Skip, Anti-Repeat, Barge-In)

    @Test func ackFirstVoicePolicyNeverRepeatsConsecutivelyAndNeverClaimsCompletion() {
        let policy = AckFirstVoicePolicy()
        for category in [AckIntentCategory.homeStatus, .homeControl, .configOrUtility, .general] {
            var previous: String?
            for _ in 0..<6 {
                let phrase = policy.nextPhrase(for: category)
                #expect(phrase != previous, "过渡语不应连续复读")
                for forbidden in AckFirstVoicePolicy.forbiddenCompletionMarkers {
                    #expect(!phrase.contains(forbidden), "过渡语严禁包含承诺已完成词：\(forbidden)")
                }
                previous = phrase
            }
        }
    }

    @Test @MainActor func ackFirstLocalVoicePipelineSpeaksAckThenFinalResultAndSkipsFastPathAndCancelsCleanly() async throws {
        let bindings = try HomeBinding.parse("客厅灯=light.living")
        let ha = ScriptedHAMock(["light.living": ("on", nil)])
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token", verificationDelaysMs: [0]) { req in
            try await ha.send(req)
        }
        var mediaCalls = [ToolCall]()
        let controller = Controller(hub: hub, media: { call, _ in
            mediaCalls.append(call)
            return "已恢复播放"
        })
        controller.bindings = bindings
        controller.confirmationMode = .autonomous

        // Case A: Slow LLM turn (LLM takes 120ms, ackDelayMs = 25ms) with pre-cached Ack phrases ->
        //         speaks cached ack at 0ms (0 extra live TTS calls during LLM inference), then verified result in FIFO order.
        let slowBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { _ in
            try await Task.sleep(for: .milliseconds(120))
            return try makeToolCallReply(
                name: CompatibleBrain.homeControlToolName,
                arguments: #"{"action":"turn_off","target":"客厅灯"}"#
            )
        }
        controller.configureCompatible(slowBrain)

        let spoken1 = SpokenRecorder()
        let pipeline = LocalVoicePipeline(controller: controller, appleTTS: RecordingTTS(recorder: spoken1))
        pipeline.ackDelayMs = 25
        pipeline.configure(
            asrMode: .appleOnDevice,
            externalASR: FixedASR(text: "有点刺眼，你帮我把客厅灯关一下"),
            ttsMode: .appleSystem,
            externalTTS: nil
        )
        // Prewarm core Ack phrases into LocalTTSAudioCache before the turn starts.
        let prewarmed = await pipeline.prewarmAckPhrases()
        #expect(prewarmed == AckFirstVoicePolicy.corePrewarmPhrases.count)
        let prewarmClausesCount = await spoken1.clauses.count

        let capture1 = LinkCapture()
        let turn1 = UUID()
        pipeline.startTalk(turnID: turn1, link: capture1.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 2, count: 4800), from: capture1.link)
        pipeline.commitTalk(turnID: turn1, link: capture1.link)

        for _ in 0..<60 where pipeline.isActive {
            try await Task.sleep(for: .milliseconds(25))
        }

        let liveClauses1 = Array((await spoken1.clauses).dropFirst(prewarmClausesCount))
        #expect(pipeline.lastTurnMetrics?.ackSpoken == true)
        #expect(pipeline.lastTurnMetrics?.ttsCacheHit == true)
        // Ack came from 0ms cache (0 extra TTS calls during LLM), only the final verified reply hit live TTS!
        #expect(liveClauses1.count == 1, "缓存命中过渡语不应触发实时 TTS，仅最终结果触发 1 次合成，实际：\(liveClauses1)")
        #expect(liveClauses1.last?.contains("客厅灯已经关上了") == true)
        #expect(capture1.audioChunks.count >= 2)

        // Case B: 0ms fast-path media command ("继续播放视频") -> skips ack completely.
        let spoken2 = SpokenRecorder()
        pipeline.setAppleTTSFallback(RecordingTTS(recorder: spoken2))
        pipeline.configure(
            asrMode: .appleOnDevice,
            externalASR: FixedASR(text: "继续播放视频"),
            ttsMode: .appleSystem,
            externalTTS: nil
        )
        let capture2 = LinkCapture()
        let turn2 = UUID()
        pipeline.startTalk(turnID: turn2, link: capture2.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 2, count: 4800), from: capture2.link)
        pipeline.commitTalk(turnID: turn2, link: capture2.link)

        for _ in 0..<40 where pipeline.isActive {
            try await Task.sleep(for: .milliseconds(20))
        }

        let clauses2 = await spoken2.clauses
        #expect(pipeline.lastTurnMetrics?.ackSpoken == false)
        #expect(pipeline.lastTurnMetrics?.path == "fast")
        #expect(clauses2.count == 1)
        #expect(mediaCalls == [ToolCall(.play)])

        // Case C: Barge-in interrupt while ack & slow LLM are active -> cancels both cleanly with 0 stale audio.
        let verySlowBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { _ in
            try await Task.sleep(for: .milliseconds(800))
            return try makeTextReply("这条迟到的回复绝不能播出来。")
        }
        controller.configureCompatible(verySlowBrain)
        let spoken3 = SpokenRecorder()
        pipeline.setAppleTTSFallback(RecordingTTS(recorder: spoken3, chunkDelayMs: 60))
        pipeline.configure(
            asrMode: .appleOnDevice,
            externalASR: FixedASR(text: "帮我查一下家里的情况"),
            ttsMode: .appleSystem,
            externalTTS: nil
        )
        let capture3 = LinkCapture()
        let turn3 = UUID()
        pipeline.startTalk(turnID: turn3, link: capture3.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 2, count: 4800), from: capture3.link)
        pipeline.commitTalk(turnID: turn3, link: capture3.link)

        try await Task.sleep(for: .milliseconds(50))
        var interruptedCount = 0
        pipeline.interrupt(notifyLinks: true) { event in
            if case .interrupted = event { interruptedCount += 1 }
        }
        let chunksAtInterrupt = capture3.audioChunks.count
        try await Task.sleep(for: .milliseconds(250))

        #expect(interruptedCount == 1)
        #expect(!pipeline.isActive)
        #expect(capture3.audioChunks.count == chunksAtInterrupt, "打断后不应有残留音频继续推送")
        #expect(!(await spoken3.clauses).contains(where: { $0.contains("迟到的回复") }))
    }

    // MARK: - 4. Conversational Configuration Tool (`assistant_config`) + Role Guardrails + Audit

    @Test @MainActor func assistantConfigSupportsAllFiveActionsWithRoleGuardrailsAndAuditLog() async throws {
        let suiteName = "jarvis.test.assistant-config.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let memberStore = FamilyMemberStore(fileURL: tempDir.appendingPathComponent("members.json"))
        let sceneStore = FamilySceneStore(fileURL: tempDir.appendingPathComponent("scenes.json"))
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))

        let bindings = try HomeBinding.parse("""
        客厅灯=light.living
        房间开关右键=switch.bed_right
        房间开关左键=switch.bed_left
        书房壁灯=light.study_wall
        """)

        let controller = Controller(
            hub: nil,
            familySceneStore: sceneStore,
            familyMemberStore: memberStore,
            auditLogStore: auditStore
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in }),
            speechStore: LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in }),
            cloudKeyLoader: { _ in nil }
        )
        controller.bindings = bindings
        controller.rooms = [.bedroom: "switch.bed_right"]
        controller.activeMemberRole = .owner

        func runConfig(sentence: String, args: String) async throws -> Feedback {
            let brain = try CompatibleBrain(
                endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
                model: "gemma4:12b"
            ) { _ in
                try makeToolCallReply(name: CompatibleBrain.assistantConfigToolName, arguments: args)
            }
            controller.configureCompatible(brain)
            return await controller.handle(.text(sentence))
        }

        // 1. set_persona
        let r1 = try await runConfig(
            sentence: "以后叫我老爸，说话简洁一点",
            args: #"{"action":"set_persona","user_title":"老爸","style":"简洁"}"#
        )
        #expect(r1.warning != true)
        #expect(controller.persona.userTitle == "老爸")
        #expect(controller.persona.style == .concise)
        #expect(AssistantPersona.load(from: defaults).userTitle == "老爸")

        // 2. manage_member
        let r2 = try await runConfig(
            sentence: "记住老婆是成人成员",
            args: #"{"action":"manage_member","member_name":"老婆","role":"member"}"#
        )
        #expect(r2.warning != true)
        let savedWife = await memberStore.find(name: "老婆")
        #expect(savedWife?.role == .member)

        // 3. bind_room_alias
        let r3 = try await runConfig(
            sentence: "把书房壁灯也算作卧室灯",
            args: #"{"action":"bind_room_alias","room":"卧室","device_name":"书房壁灯"}"#
        )
        #expect(r3.warning != true)
        #expect(RoomAliasStore.load(from: defaults)["卧室"]?.contains("书房壁灯") == true)
        let expandedBedroom = ExecutionPolicy.resolveTargets(
            "卧室灯",
            in: bindings,
            rooms: controller.rooms,
            roomAliases: controller.roomAliases
        )
        #expect(expandedBedroom.map(\.name).contains("书房壁灯"))

        // 4. set_policy (owner allowed)
        let r4 = try await runConfig(
            sentence: "把确认模式改成严格模式并开启唤醒词小贾",
            args: #"{"action":"set_policy","confirmation_mode":"strict","wake_word_enabled":true,"wake_words":["小贾","贾维斯"]}"#
        )
        #expect(r4.warning != true)
        #expect(controller.confirmationMode == .strict)
        #expect(ExecutionPolicy.loadConfirmationMode(in: defaults) == .strict)
        #expect(controller.wakeWordConfig.enabled == true)
        #expect(controller.wakeWordConfig.wakeWords == ["小贾", "贾维斯"])

        // 5. save_routine
        let r5 = try await runConfig(
            sentence: "把晚安模式改成关掉所有灯",
            args: #"{"action":"save_routine","routine_name":"晚安","description":"关掉所有灯"}"#
        )
        #expect(r5.warning != true)
        let goodnight = await sceneStore.find(matching: "晚安")
        #expect(goodnight?.actions.count == 4)

        // 6. Role guardrails: child & guest MUST be gently denied and audited with 0 config mutation.
        controller.activeMemberRole = .child
        let deniedChild = try await runConfig(
            sentence: "把确认模式改成免确认",
            args: #"{"action":"set_policy","confirmation_mode":"autonomous"}"#
        )
        #expect(deniedChild.warning == true)
        #expect(deniedChild.answer == FamilyRole.restrictedActionPrompt)
        #expect(controller.confirmationMode == .strict)

        controller.activeMemberRole = .guest
        let deniedGuest = try await runConfig(
            sentence: "以后叫我大王",
            args: #"{"action":"set_persona","user_title":"大王"}"#
        )
        #expect(deniedGuest.warning == true)
        #expect(deniedGuest.answer == FamilyRole.restrictedActionPrompt)
        #expect(controller.persona.userTitle == "老爸")

        controller.activeMemberRole = .member
        let deniedMemberPolicy = try await runConfig(
            sentence: "关闭唤醒词",
            args: #"{"action":"set_policy","wake_word_enabled":false}"#
        )
        #expect(deniedMemberPolicy.warning == true)
        #expect(controller.wakeWordConfig.enabled == true)

        // 7. AuditLogStore contains all 5 successful changes + 3 blocked attempts.
        let entries = await auditStore.list(limit: 20)
        #expect(entries.count == 8)
        #expect(entries.filter { $0.verified }.count == 5)
        #expect(entries.filter { !$0.verified }.count == 3)
    }
}
