import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private typealias JSONMap = [String: Any]

private actor Wave2HA {
    var states: [String: (state: String, brightness: Int?)]
    var gets = [String]()
    var posts = [(path: String, entity: String, brightnessPct: Int?)]()

    init(_ initial: [String: (state: String, brightness: Int?)]) {
        self.states = initial
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = request.url?.path ?? ""
        if method == "POST" {
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? JSONMap }
            let entity = body?["entity_id"] as? String ?? ""
            let pct = body?["brightness_pct"] as? Int
            posts.append((path, entity, pct))
            if path.hasSuffix("/turn_off") {
                states[entity] = ("off", nil)
            } else if path.hasSuffix("/turn_on") {
                let b = pct.map { Int((Double($0) * 255.0 / 100.0).rounded()) }
                states[entity] = ("on", b)
            }
            return (Data("[]".utf8), 200)
        }
        gets.append(path)
        if path == "/api/states" {
            let list: [JSONMap] = states.map { entity, info in
                var attrs: JSONMap = [:]
                if let b = info.brightness { attrs["brightness"] = b }
                return ["entity_id": entity, "state": info.state, "attributes": attrs]
            }
            return (try JSONSerialization.data(withJSONObject: list), 200)
        }
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        guard let info = states[entity] else { return (Data(), 404) }
        var attrs: JSONMap = [:]
        if let b = info.brightness { attrs["brightness"] = b }
        return (try JSONSerialization.data(withJSONObject: [
            "entity_id": entity,
            "state": info.state,
            "attributes": attrs
        ] as JSONMap), 200)
    }

    func state(of entity: String) -> String? { states[entity]?.state }
    func resetGETs() { gets.removeAll() }
    func resetPOSTs() { posts.removeAll() }
}

private actor Wave2Counter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor Wave2Recorder<T: Sendable> {
    private(set) var items = [T]()
    func append(_ value: T) { items.append(value) }
}

private struct Wave2MockASR: LocalASRProvider, Sendable {
    let text: String
    let prewarmCalls: Wave2Counter
    let transcribeCalls: Wave2Counter

    func transcribe(pcm16k: Data, language: String) async throws -> String {
        await transcribeCalls.increment()
        return text
    }

    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String {
        await transcribeCalls.increment()
        return text
    }

    func probe() async throws -> String { "ok" }

    func prewarm(timeoutSeconds: TimeInterval) async {
        await prewarmCalls.increment()
    }
}

private struct Wave2MockTTS: LocalTTSProvider, Sendable {
    let namespace: String
    let chunks: [Data]
    let calls: Wave2Counter
    let texts: Wave2Recorder<String>

    var ttsCacheNamespace: String { namespace }

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let chunks = self.chunks
        let calls = self.calls
        let texts = self.texts
        return AsyncThrowingStream { continuation in
            let task = Task {
                await calls.increment()
                await texts.append(text)
                for chunk in chunks {
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func probe() async throws -> String { "ok" }
}

private final class Wave2LinkCapture: @unchecked Sendable {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var _audioChunks = [Data]()

        func record(_ data: Data) {
            lock.withLock {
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

@Suite("Wave 2 Local Voice Speed Optimizations")
struct Wave2SpeedOptimizationTests {

    private func householdBindings() throws -> [HomeBinding] {
        try HomeBinding.parse("""
        客厅灯左键=light.living_left
        客厅灯右键=light.living_right
        厨房灯=switch.kitchen
        卧室主灯=light.bedroom_main
        卧室床头灯=light.bedroom_bedside
        小房间主灯=switch.small_room_main
        衣帽间灯带=light.dressing_strip
        观影模式=scene.movie
        """)
    }

    private var householdRooms: [RoomLighting: String] {
        [.bedroom: "light.bedroom_main", .dressing: "switch.small_room_main"]
    }

    // MARK: - 1. Pre-LLM Safe Home Control, App Open, Safety Negatives & HA Snapshot Skip

    @Test @MainActor func preLLMFastPathHandlesAllHighFrequencyLightVariantsAndAppsWithZeroLLMCalls() async throws {
        let ha = Wave2HA([
            "light.living_left": ("on", 200),
            "light.living_right": ("on", 200),
            "switch.kitchen": ("on", nil),
            "light.bedroom_main": ("off", nil),
            "light.bedroom_bedside": ("on", 200),
            "switch.small_room_main": ("on", nil),
            "light.dressing_strip": ("on", 180)
        ])
        let llmCalls = Wave2Counter()
        var openedApps = [String]()

        let macService = MacControlService(
            statusProvider: { _ in
                MacSystemSnapshot(diskAvailableGB: 100, diskTotalGB: 256, memoryUsedGB: 6, memoryTotalGB: 16)
            },
            appOpener: { app in
                openedApps.append(app.canonicalName)
                return "已打开\(app.canonicalName)。"
            }
        )
        let controller = Controller(macControl: macService)
        controller.applyDataPolicy(.local)
        controller.automatic = true
        controller.confirmationMode = .autonomous
        controller.bindings = try householdBindings()
        controller.rooms = householdRooms
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [0]) {
            try await ha.send($0)
        }
        let forbiddenBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { _ in
            await llmCalls.increment()
            let resp: JSONMap = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "不应走到 LLM"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        controller.configureCompatible(forbiddenBrain)

        // Regression: "小房间的灯全关了" -> turns off BOTH small-room & dressing lights in 0 LLM calls!
        let rSmallOff = await controller.handle(.text("小房间的灯全关了"))
        #expect(rSmallOff.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.state(of: "switch.small_room_main") == "off")
        #expect(await ha.state(of: "light.dressing_strip") == "off")

        // Variant: "把小房间的灯都关掉" / "小房间的灯全关"
        let rSmallOff2 = await controller.handle(.text("把小房间的灯都关掉"))
        #expect(rSmallOff2.warning != true)
        #expect(controller.lastTurnUsedFastPath)

        // "客厅灯全打开"
        let rLivingOn = await controller.handle(.text("客厅灯全打开"))
        #expect(rLivingOn.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.state(of: "light.living_left") == "on")
        #expect(await ha.state(of: "light.living_right") == "on")

        // "把厨房的灯关了"
        let rKitchenOff = await controller.handle(.text("把厨房的灯关了"))
        #expect(rKitchenOff.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.state(of: "switch.kitchen") == "off")

        // "打开卧室灯"
        let rBedroomOn = await controller.handle(.text("打开卧室灯"))
        #expect(rBedroomOn.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.state(of: "light.bedroom_main") == "on")
        #expect(await ha.state(of: "light.bedroom_bedside") == "on")

        // "卧室灯调到 50%"
        let rBedroom50 = await controller.handle(.text("卧室灯调到 50%"))
        #expect(rBedroom50.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        let lastBedPost = await ha.posts.last
        #expect(lastBedPost?.brightnessPct == 50)

        // "把客厅灯调亮一点" & "把客厅灯调暗一点"
        let rBrighten = await controller.handle(.text("把客厅灯调亮一点"))
        #expect(rBrighten.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.posts.last?.brightnessPct == 80)

        let rDim = await controller.handle(.text("把客厅灯调暗一点"))
        #expect(rDim.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await ha.posts.last?.brightnessPct == 30)

        // "除了客厅以外的灯都关了" -> turns off everything except living room lights
        await ha.resetPOSTs()
        let rExclude = await controller.handle(.text("除了客厅以外的灯都关了"))
        #expect(rExclude.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        let excludedEntities = Set(await ha.posts.map(\.entity))
        #expect(!excludedEntities.contains("light.living_left"))
        #expect(!excludedEntities.contains("light.living_right"))
        #expect(excludedEntities.contains("switch.kitchen"))
        #expect(excludedEntities.contains("light.bedroom_main"))
        #expect(excludedEntities.contains("switch.small_room_main"))

        // "全屋的灯关了" -> turns off all 7 non-scene fixtures
        await ha.resetPOSTs()
        let rWholeOff = await controller.handle(.text("全屋的灯关了"))
        #expect(rWholeOff.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(Set(await ha.posts.map(\.entity)).count == 7)

        // Unbound device "打开地下室灯" -> honest clarification, 0 HA writes, 0 LLM calls
        await ha.resetPOSTs()
        let rUnbound = await controller.handle(.text("打开地下室灯"))
        #expect(rUnbound.warning == true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(rUnbound.answer?.contains("地下室灯") == true)
        #expect(await ha.posts.isEmpty)

        // Safe whitelisted Mac apps -> 0 LLM calls
        for (phrase, expectedApp) in [
            ("打开腾讯视频", "腾讯视频"),
            ("打开 Safari", "Safari"),
            ("打开Chrome", "Chrome"),
            ("打开 Infuse", "Infuse"),
            ("打开IINA", "IINA"),
            ("打开音乐", "音乐"),
            ("打开系统设置", "系统设置")
        ] {
            let appRes = await controller.handle(.text(phrase))
            #expect(appRes.warning != true, "打开白名单应用失败：\(phrase)")
            #expect(controller.lastTurnUsedFastPath)
            #expect(openedApps.last == expectedApp)
        }

        // Strict policy enforcement on Pre-LLM path:
        // 1. Child role is denied with 0 HA writes.
        controller.activeMemberRole = .child
        await ha.resetPOSTs()
        let rChildDenied = await controller.handle(.text("小房间的灯全关了"))
        #expect(rChildDenied.warning == true)
        #expect(await ha.posts.isEmpty)

        // 2. Strict confirmation mode requires confirmation with 0 HA writes.
        controller.activeMemberRole = .owner
        controller.confirmationMode = .strict
        let rStrictConfirm = await controller.handle(.text("把厨房的灯关了"))
        #expect(rStrictConfirm.pending != nil)
        #expect(await ha.posts.isEmpty)
        controller.pending = nil

        #expect(await llmCalls.count == 0, "所有确定性快路径场景都不应调用 LLM")
    }

    @Test @MainActor func preLLMSafetyNegativesAndReadOnlyStatusQuestionsNeverExecuteWrites() async throws {
        let bindings = try householdBindings()
        let rooms = householdRooms

        // 1. Pure status question "小房间的灯全关了吗" MUST hit read-only .homeStatus (NEVER write)!
        let qTargets = try HomeTargets("小房间的灯全关了吗", bindings: bindings, rooms: rooms)
        let qMatch = CompatibleFastPath.match("小房间的灯全关了吗", targets: qTargets, bindings: bindings, rooms: rooms)
        if case .homeStatus(let steps) = qMatch {
            #expect(Set(steps.map(\.text)) == Set(["小房间主灯", "衣帽间灯带"]))
        } else {
            Issue.record("「小房间的灯全关了吗」必须命中只读 homeStatus 快路径")
        }
        #expect(CompatibleFastPath.matchStrictPreLLMHomeControl("小房间的灯全关了吗", targets: qTargets, bindings: bindings, rooms: rooms) == nil)

        // 2. Full safety negative matrix: negation, cancel, retraction, quote, conditional, compound multi-intent, question.
        let unsafePhrases = [
            "先别关客厅灯",
            "不要把小房间的灯全关了",
            "算了别开",
            "不对，关厨房灯",
            "刚才我说把客厅灯关了",
            "如果太暗就开灯",
            "如果太暗就打开客厅灯",
            "关客厅灯顺便放电影",
            "把卧室灯打开然后播放音乐",
            "小房间的灯全关了吗",
            "客厅灯开着吗？"
        ]
        for phrase in unsafePhrases {
            let t = try HomeTargets(phrase, bindings: bindings, rooms: rooms)
            #expect(
                CompatibleFastPath.matchStrictPreLLMHomeControl(phrase, targets: t, bindings: bindings, rooms: rooms) == nil,
                "安全负例「\(phrase)」严禁命中 Pre-LLM 写快路径"
            )
        }

        // 3. End-to-end Controller check for "小房间的灯全关了吗" -> 0 HA POSTs, 0 LLM calls, real HA GETs.
        let ha = Wave2HA([
            "switch.small_room_main": ("off", nil),
            "light.dressing_strip": ("on", 180)
        ])
        let llmCalls = Wave2Counter()
        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.bindings = bindings
        controller.rooms = rooms
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [0]) {
            try await ha.send($0)
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { _ in
            await llmCalls.increment()
            let resp: JSONMap = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "好的。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        controller.configureCompatible(brain)

        let statusReply = await controller.handle(.text("小房间的灯全关了吗"))
        #expect(statusReply.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 0)
        #expect(await ha.posts.isEmpty)
        #expect(statusReply.answer?.contains("衣帽间灯带") == true)

        // 4. Irrelevant turns (pure chitchat / NAS search) skip HA snapshot completely!
        await ha.resetGETs()
        _ = await controller.handle(.text("讲个冷笑话吧"))
        #expect(await ha.gets.isEmpty, "纯闲聊严禁拉取 HA 快照")

        _ = await controller.handle(.text("帮我搜一下奥本海默文件"))
        #expect(await ha.gets.isEmpty, "纯 NAS 文件检索严禁拉取 HA 快照")

        // Household advisory turn DOES fetch HA snapshot.
        _ = await controller.handle(.text("客厅灯适合调成什么氛围"))
        #expect(await ha.gets.contains("/api/states"))
    }

    // MARK: - 2. LocalTTSAudioCache LRU, Isolation, 0ms Streaming, Barge-In & Ack-First Zero-GPU-Contention

    @Test func localTTSAudioCacheEnforcesLRUEntryLimitByteLimitLengthLimitAndVoiceIsolation() async throws {
        let cache = LocalTTSAudioCache(maxEntries: 2, maxTotalBytes: 8_000, maxTextLength: 28)
        let nsA = LocalTTSAudioCache.makeNamespace(endpoint: "http://127.0.0.1:8880/v1", model: "kokoro", voice: "zf_xiaoxiao", speed: 1.0)
        let nsB = LocalTTSAudioCache.makeNamespace(endpoint: "http://127.0.0.1:8880/v1", model: "kokoro", voice: "zm_yunxi", speed: 1.0)
        let nsFast = LocalTTSAudioCache.makeNamespace(endpoint: "http://127.0.0.1:8880/v1", model: "kokoro", voice: "zf_xiaoxiao", speed: 1.2)

        let pcm1 = Data(repeating: 0x01, count: 3_840) // 2 x 40ms frames
        let pcm2 = Data(repeating: 0x02, count: 3_840)
        let pcm3 = Data(repeating: 0x03, count: 3_840)

        cache.set(namespace: nsA, text: "已打开客厅灯。", pcm24k: pcm1)
        cache.set(namespace: nsA, text: "已关闭厨房灯。", pcm24k: pcm2)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 7_680)

        // Voice & speed isolation: same text under different voice/speed misses!
        #expect(cache.get(namespace: nsB, text: "已打开客厅灯。") == nil)
        #expect(cache.get(namespace: nsFast, text: "已打开客厅灯。") == nil)

        // Access entry 1 -> promotes entry 1 to MRU, so inserting entry 3 evicts entry 2 (LRU).
        #expect(cache.get(namespace: nsA, text: "已打开客厅灯。") == pcm1)
        cache.set(namespace: nsA, text: "已关闭卧室灯。", pcm24k: pcm3)
        #expect(cache.count == 2)
        #expect(cache.contains(namespace: nsA, text: "已打开客厅灯。"))
        #expect(!cache.contains(namespace: nsA, text: "已关闭厨房灯。"))
        #expect(cache.contains(namespace: nsA, text: "已关闭卧室灯。"))

        // Byte limit eviction: inserting a 6_000-byte entry evicts older entries so totalBytes <= 8_000.
        let bigPCM = Data(repeating: 0x04, count: 6_000)
        cache.set(namespace: nsA, text: "大音频测试", pcm24k: bigPCM)
        #expect(cache.totalBytes <= 8_000)
        #expect(cache.count == 1)
        #expect(cache.get(namespace: nsA, text: "大音频测试") == bigPCM)

        // Text longer than 28 chars is never cached.
        let longText = String(repeating: "测", count: 29)
        #expect(!cache.canCache(text: longText))
        cache.set(namespace: nsA, text: longText, pcm24k: pcm1)
        #expect(cache.get(namespace: nsA, text: longText) == nil)

        // Cached stream emits 40ms (1920-byte) frames and cancels cleanly with 0 residual frames.
        cache.set(namespace: nsA, text: "多帧测试", pcm24k: Data(repeating: 0x05, count: 1_920 * 4))
        let stream = try #require(cache.cachedStream(namespace: nsA, text: "多帧测试"))
        var received = [Data]()
        for try await frame in stream {
            received.append(frame)
            if received.count == 1 { break }
        }
        #expect(received.count == 1)
        #expect(received[0].count == LocalAudioCodec.defaultTTSFrameBytes)
    }

    @Test @MainActor func ackFirstSkipsUncachedToAvoidGPUContentionAndUsesZeroMsCacheWhenPrewarmed() async throws {
        #expect(AckFirstVoicePolicy.defaultDelayMs == 500)

        let controller = Controller()
        controller.applyDataPolicy(.local)
        let slowBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { _ in
            try await Task.sleep(for: .milliseconds(100))
            let resp: JSONMap = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "明天适合穿薄外套。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        controller.configureCompatible(slowBrain)

        let ttsCalls = Wave2Counter()
        let ttsTexts = Wave2Recorder<String>()
        let mockTTS = Wave2MockTTS(
            namespace: "http://127.0.0.1:8880/v1|kokoro|zf_xiaoxiao|1.00",
            chunks: [Data(repeating: 0x11, count: LocalAudioCodec.defaultTTSFrameBytes)],
            calls: ttsCalls,
            texts: ttsTexts
        )
        let pipeline = LocalVoicePipeline(controller: controller)
        pipeline.ackDelayMs = 20
        pipeline.configure(
            asrMode: .externalOpenAICompatible,
            externalASR: Wave2MockASR(text: "明天适合穿什么衣服", prewarmCalls: Wave2Counter(), transcribeCalls: Wave2Counter()),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .externalOpenAICompatible,
            externalTTS: mockTTS,
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        // Turn 1: Ack cache is EMPTY -> MUST skip Ack (zero competing TTS request during Ollama inference!).
        let cap1 = Wave2LinkCapture()
        let turn1 = UUID()
        pipeline.startTalk(turnID: turn1, link: cap1.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 1, count: 4800), from: cap1.link)
        pipeline.commitTalk(turnID: turn1, link: cap1.link)
        for _ in 0..<80 where pipeline.isActive { try await Task.sleep(for: .milliseconds(20)) }

        #expect(pipeline.lastTurnMetrics?.ackSpoken == false)
        #expect(pipeline.lastTurnMetrics?.ttsCacheHit == false)
        #expect(await ttsTexts.items == ["明天适合穿薄外套。"])

        // Turn 2: Same short reply hits LocalTTSAudioCache at 0ms -> 0 live TTS calls!
        let callsBeforeHit = await ttsCalls.count
        let cap2 = Wave2LinkCapture()
        let turn2 = UUID()
        pipeline.startTalk(turnID: turn2, link: cap2.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 1, count: 4800), from: cap2.link)
        pipeline.commitTalk(turnID: turn2, link: cap2.link)
        for _ in 0..<80 where pipeline.isActive { try await Task.sleep(for: .milliseconds(20)) }

        #expect(await ttsCalls.count == callsBeforeHit, "短句缓存命中后不应发任何新 TTS 请求")
        #expect(pipeline.lastTurnMetrics?.ttsCacheHit == true)
        #expect(cap2.audioChunks.count == 1)

        // Turn 3: Prewarm Ack phrases -> slow LLM turn emits cached Ack at 0ms with 0 extra TTS calls!
        let warmed = await pipeline.prewarmAckPhrases()
        #expect(warmed == AckFirstVoicePolicy.corePrewarmPhrases.count)
        let callsAfterPrewarm = await ttsCalls.count

        let cap3 = Wave2LinkCapture()
        let turn3 = UUID()
        pipeline.startTalk(turnID: turn3, link: cap3.link) { _ in }
        pipeline.appendAudioUp(Data(repeating: 1, count: 4800), from: cap3.link)
        pipeline.commitTalk(turnID: turn3, link: cap3.link)
        for _ in 0..<80 where pipeline.isActive { try await Task.sleep(for: .milliseconds(20)) }

        #expect(pipeline.lastTurnMetrics?.ackSpoken == true)
        #expect(pipeline.lastTurnMetrics?.ttsCacheHit == true)
        #expect(await ttsCalls.count == callsAfterPrewarm, "缓存 Ack + 缓存短回复全程 0 次实时 TTS 请求")
        #expect(cap3.audioChunks.count >= 2)
    }

    // MARK: - 3. startTalk ASR Prewarm & Upgraded buildASRPromptHint

    @Test @MainActor func startTalkPrewarmsASRWithDebounceDataPolicyAndPromptHintCoversAllSourcesWithin200Chars() async throws {
        // 1. OpenAICompatibleASR.prewarm sends 100ms silence WAV with timeout <= 1.2s and fails silently.
        let prewarmTimeouts = Wave2Recorder<TimeInterval>()
        let asrLocal = try OpenAICompatibleASR(
            endpoint: SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            model: "whisper-large-v3",
            policy: .local
        ) { req in
            await prewarmTimeouts.append(req.timeoutInterval)
            throw URLError(.timedOut)
        }
        await asrLocal.prewarm(timeoutSeconds: 5.0)
        let recordedTimeout = try #require((await prewarmTimeouts.items).first)
        #expect(recordedTimeout <= 1.2)

        // 2. Public ASR endpoint under .local is blocked by DataPolicy before sending any prewarm request.
        let publicAttempts = Wave2Counter()
        let asrPublic = try OpenAICompatibleASR(
            endpoint: SpeechServiceEndpoint("https://public-asr.example.org/v1"),
            model: "whisper-1"
        ) { _ in
            await publicAttempts.increment()
            return (Data(#"{"text":""}"#.utf8), 200)
        }
        let policyController = Controller()
        policyController.applyDataPolicy(.local, allowLAN: false)
        let policyPipeline = LocalVoicePipeline(controller: policyController)
        policyPipeline.autoBackgroundPrewarmEnabled = true
        policyPipeline.configure(
            asrMode: .externalOpenAICompatible,
            externalASR: asrPublic,
            ttsMode: .appleSystem,
            externalTTS: nil
        )
        #expect(!policyPipeline.triggerASRPrewarmIfNeeded(force: true))
        #expect(await publicAttempts.count == 0)

        // 3. startTalk debounces ASR prewarm (first call triggers, immediate second call within 90s skips).
        let mockPrewarmCalls = Wave2Counter()
        let mockTranscribeCalls = Wave2Counter()
        let controller = Controller()
        controller.applyDataPolicy(.local)
        let pipeline = LocalVoicePipeline(controller: controller)
        pipeline.autoBackgroundPrewarmEnabled = true
        pipeline.asrPrewarmDebounceSeconds = 90
        pipeline.configure(
            asrMode: .externalOpenAICompatible,
            externalASR: Wave2MockASR(text: "测试", prewarmCalls: mockPrewarmCalls, transcribeCalls: mockTranscribeCalls),
            asrEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8080/v1"),
            ttsMode: .appleSystem,
            externalTTS: nil
        )

        let cap = Wave2LinkCapture()
        let t1 = UUID()
        pipeline.startTalk(turnID: t1, link: cap.link) { _ in }
        try await Task.sleep(for: .milliseconds(40))
        pipeline.cancelTalk(turnID: t1, link: cap.link)
        #expect(await mockPrewarmCalls.count == 1)

        let t2 = UUID()
        pipeline.startTalk(turnID: t2, link: cap.link) { _ in }
        try await Task.sleep(for: .milliseconds(40))
        pipeline.cancelTalk(turnID: t2, link: cap.link)
        #expect(await mockPrewarmCalls.count == 1, "90 秒内重复 startTalk 应去抖跳过预热")

        // 4. buildASRPromptHint includes effectiveHomeBindings (including HA auto-discovered), roomAliases,
        //    built-in rooms, control verbs, and app/screen words while staying strictly <= 200 chars!
        controller.bindings = try HomeBinding.parse("客厅灯=light.living\n小房间主灯=switch.small")
        controller.discoveredHomeBindings = (1...20).map {
            HomeBinding(name: "自动发现灯\($0)", entity: "light.auto_\($0)")
        }
        controller.roomAliases = ["儿童房": ["自动发现灯1"], "书房": ["自动发现灯2"]]

        let hint = LocalVoicePipeline.buildASRPromptHint(controller: controller)
        #expect(hint.count <= 200, "ASR prompt hint 必须 <= 200 字，实际 \(hint.count)")
        #expect(hint.hasPrefix("简体中文："))
        #expect(hint.contains("客厅灯"))
        #expect(hint.contains("自动发现灯1"))
        #expect(hint.contains("儿童房"))
        for required in ["卧室", "小房间", "衣帽间", "客厅", "厨房", "过道", "全关了", "都关掉", "打开", "调亮", "调暗", "暂停", "浏览器", "Chrome", "Safari", "Orca", "腾讯视频", "Infuse", "屏幕"] {
            #expect(hint.contains(required), "ASR prompt hint 缺少必备词：\(required)")
        }
    }

    // MARK: - 4. KV Prefix Stability Invariant & RealtimeHub Local LLM Prewarm

    @Test @MainActor func compatiblePlanningLocksKVPrefixInvariantAndPrewarmMatchesByteForByte() async throws {
        let capturedBodies = Wave2Recorder<Data>()
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { req in
            if let body = req.httpBody {
                await capturedBodies.append(body)
            }
            let resp: JSONMap = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "好的。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }

        let fixtures = ["客厅灯左键", "房间开关左键", "衣帽间主灯", "厨房灯"]
        let persona = AssistantPersona(style: .concise, assistantName: "小贾", userTitle: "老爸")
        let memory = "- [家庭] 晚安时习惯全屋关灯"

        // 1. Direct prewarmKVPrefix request
        try await brain.prewarmKVPrefix(fixtures: fixtures, persona: persona, memoryContext: memory)

        // 2. Two consecutive plan turns with DIFFERENT live HA snapshots
        _ = try await brain.plan(
            "现在适合开什么灯",
            context: [],
            state: "实时状态：当前亮着【客厅灯左键】，其余已绑定灯均关",
            mediaOnly: false,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memory
        )
        _ = try await brain.plan(
            "卧室氛围怎么调",
            context: ["现在适合开什么灯 → 好的。"],
            state: "实时状态：当前亮着【房间开关左键、厨房灯】，其余已绑定灯均关",
            mediaOnly: false,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memory
        )

        let bodies = await capturedBodies.items
        #expect(bodies.count == 3)

        func extract(_ data: Data) throws -> (obj: JSONMap, system: String, user: String, toolsBytes: Data) {
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? JSONMap)
            let messages = try #require(obj["messages"] as? [JSONMap])
            let system = try #require(messages[0]["content"] as? String)
            let user = try #require(messages[1]["content"] as? String)
            let tools = try #require(obj["tools"])
            let toolsBytes = try JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys])
            return (obj, system, user, toolsBytes)
        }

        let prewarm = try extract(bodies[0])
        let turn1 = try extract(bodies[1])
        let turn2 = try extract(bodies[2])

        // Prewarm contract: max_tokens == 1, reasoning_effort == "none", stream == false.
        #expect(prewarm.obj["max_tokens"] as? Int == 1)
        #expect(prewarm.obj["reasoning_effort"] as? String == "none")
        #expect(prewarm.obj["stream"] as? Bool == false)

        // Byte-identical system & tools across prewarm + turn 1 + turn 2!
        #expect(prewarm.system == turn1.system)
        #expect(turn1.system == turn2.system)
        #expect(prewarm.toolsBytes == turn1.toolsBytes)
        #expect(turn1.toolsBytes == turn2.toolsBytes)

        // Dynamic HA snapshot MUST NEVER appear in system, and MUST appear at the TAIL of user message.
        #expect(!turn1.system.contains("实时状态："))
        #expect(!turn2.system.contains("实时状态："))
        #expect(turn1.user.hasSuffix("实时状态：当前亮着【客厅灯左键】，其余已绑定灯均关"))
        #expect(turn2.user.hasSuffix("实时状态：当前亮着【房间开关左键、厨房灯】，其余已绑定灯均关"))

        // 3. RealtimeHub local LLM prewarm: debounces within 8 min, never mutates history, enforces DataPolicy.
        let hubPrewarmCount = Wave2Counter()
        let hubController = Controller()
        hubController.applyDataPolicy(.local)
        hubController.bindings = try householdBindings()
        hubController.rooms = householdRooms
        let hubBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { _ in
            await hubPrewarmCount.increment()
            let resp: JSONMap = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "ok"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        hubController.configureCompatible(hubBrain)

        let ran1 = await hubController.realtimeHub.runLocalLLMPrewarmIfNeeded()
        #expect(ran1 == true)
        #expect(await hubPrewarmCount.count == 1)
        #expect(hubController.history.turns.isEmpty, "预热不得写入对话历史")

        // Second call within 8 min debounce window is skipped.
        let ran2 = await hubController.realtimeHub.runLocalLLMPrewarmIfNeeded()
        #expect(ran2 == false)
        #expect(await hubPrewarmCount.count == 1)
    }
}
