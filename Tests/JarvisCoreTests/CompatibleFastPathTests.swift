import Foundation
import Testing
@testable import JarvisCore
@testable import HomeJarvis

private actor FastPathHAMeter {
    var gets = [String]()
    var posts = [String]()
    let states: [String: String]

    init(_ states: [String: String]) {
        self.states = states
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let path = request.url?.path ?? ""
        if (request.httpMethod ?? "GET").uppercased() != "GET" {
            posts.append(path)
            return (Data("[]".utf8), 200)
        }
        gets.append(path)
        if path == "/api/states" {
            let list: [[String: Any]] = states.map { entity, state in
                ["entity_id": entity, "state": state, "attributes": [:] as [String: Any]]
            }
            let body = try JSONSerialization.data(withJSONObject: list)
            return (body, 200)
        }
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        let state = states[entity] ?? "unavailable"
        let body = try JSONSerialization.data(withJSONObject: [
            "entity_id": entity,
            "state": state,
            "attributes": [:] as [String: Any]
        ] as [String: Any])
        return (body, 200)
    }
}

private actor FastPathCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite struct CompatibleFastPathTests {
    private func sampleBindings() throws -> [HomeBinding] {
        try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=switch.kitchen
        房间开关左路=switch.bedroom_left
        衣帽间主灯=switch.dressing_main
        观影模式=scene.movie
        关掉所有灯=iphone.关掉所有灯
        """)
    }

    private var sampleRooms: [RoomLighting: String] {
        [.bedroom: "switch.bedroom_left", .dressing: "switch.dressing_main"]
    }

    private func evaluate(_ sentence: String, afterQuery: Bool = false) throws -> CompatibleFastPath.Match? {
        let bindings = try sampleBindings()
        let readOnly = bindings.filter { !$0.isScene && $0.phoneName == nil }
        let targets = try HomeTargets(sentence, bindings: readOnly, rooms: sampleRooms, afterQuery: afterQuery)
        return CompatibleFastPath.match(sentence, targets: targets, bindings: bindings)
    }

    @Test func positiveReadOnlyHomeStatusQueriesMatchDeterministically() throws {
        #expect(try evaluate("客厅灯开着吗") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("客厅灯开着吗？") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("卧室灯关了吗") == .homeStatus([ToolCall(.homeStatus, text: "房间开关左路")]))
        #expect(try evaluate("厨房灯现在亮着吗") == .homeStatus([ToolCall(.homeStatus, text: "厨房灯")]))
        #expect(try evaluate("客厅和厨房灯开着吗") == .homeStatus([
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯")
        ]))
        #expect(try evaluate("客厅和厨房的灯开着吗？") == .homeStatus([
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯")
        ]))
        #expect(try evaluate("查一下客厅灯状态") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("那小房间呢？", afterQuery: true) == .homeStatus([ToolCall(.homeStatus, text: "衣帽间主灯")]))
    }

    @Test func positiveUnambiguousMediaAndVolumeCommandsMatchDeterministically() throws {
        #expect(try evaluate("暂停") == .media(ToolCall(.pause)))
        #expect(try evaluate("暂停电影") == .media(ToolCall(.pause)))
        #expect(try evaluate("暂停播放。") == .media(ToolCall(.pause)))
        #expect(try evaluate("继续播放") == .media(ToolCall(.play)))
        #expect(try evaluate("恢复播放！") == .media(ToolCall(.play)))
        #expect(try evaluate("静音") == .media(ToolCall(.muteSystem)))
        #expect(try evaluate("取消静音") == .media(ToolCall(.unmuteSystem)))
        #expect(try evaluate("调大音量") == .media(ToolCall(.adjustSystemVolume, value: 10)))
        #expect(try evaluate("调小音量") == .media(ToolCall(.adjustSystemVolume, value: -10)))
        #expect(try evaluate("上一首") == .media(ToolCall(.previousTrack)))
        #expect(try evaluate("下一首") == .media(ToolCall(.nextTrack)))
        #expect(try evaluate("快进三十秒") == .media(ToolCall(.seek, value: 30)))
    }

    @Test(arguments: [
        "打开客厅灯",
        "帮我把客厅灯关了",
        "他说客厅灯开着吗",
        "刚才说暂停电影",
        "如果客厅灯开着就关掉",
        "地下室灯开着吗",
        "客厅灯和地下室灯开着吗",
        "把客厅灯打开再暂停电影",
        "别关客厅灯，把卧室灯打开",
        "先别关，暂停电影",
        "先别暂停",
        "帮我记住客厅灯开着吗",
        "观影模式开着吗",
        "关掉所有灯开着吗",
        "客厅灯",
        "客厅灯开着吗？顺便打开卧室灯",
        "把客厅灯调暗一点",
        "暂停电影然后关客厅灯",
        "取消操作",
        "今天天气怎么样"
    ])
    func strictSafetyNegativesAlwaysRejectFastPath(_ sentence: String) throws {
        #expect(try evaluate(sentence) == nil, "安全负例「\(sentence)」必须拒绝走快路径")
    }

    @Test @MainActor func controllerCompatibleFastPathBypassesLLMWithZeroWrites() async throws {
        let ha = FastPathHAMeter([
            "light.living": "on",
            "switch.kitchen": "off",
            "switch.bedroom_left": "off"
        ])
        let llmCalls = FastPathCallCounter()
        var mediaCalls = [ToolCall]()
        var audioCalls = [ToolCall]()

        let controller = Controller(
            hub: nil,
            media: { call, _ in
                mediaCalls.append(call)
                return "已暂停播放"
            },
            audio: { call in
                audioCalls.append(call)
                return "系统音量 50% · 已静音"
            }
        )
        controller.automatic = true
        controller.bindings = try sampleBindings()
        controller.rooms = sampleRooms
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { _ in
            await llmCalls.increment()
            let payload: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "兼容模式仅支持只读状态查询。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(brain)

        // 1. Multi-fixture read-only query bypasses LLM completely.
        let r1 = await controller.handle(.text("客厅和厨房灯开着吗"))
        #expect(r1.warning != true)
        #expect(r1.answer == "客厅灯开着呢。厨房灯现在是关着的。")
        #expect(controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 0)
        #expect(await ha.gets == ["/api/states"])
        #expect(await ha.posts.isEmpty)

        // 2. Pure media and audio controls bypass LLM completely.
        let r2 = await controller.handle(.text("暂停电影"))
        #expect(r2.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(mediaCalls == [ToolCall(.pause)])
        #expect(await llmCalls.count == 0)

        let r3 = await controller.handle(.text("静音"))
        #expect(r3.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(audioCalls == [ToolCall(.muteSystem)])
        #expect(await llmCalls.count == 0)

        // 3. Unambiguous single-light write hits Pre-LLM safe fast path (0 LLM calls, real ExecutionPolicy + HA write).
        let r4 = await controller.handle(.text("打开客厅灯"))
        #expect(r4.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 0)
        #expect(await ha.posts == ["/api/services/light/turn_on"])

        // 4. Conditional/ambiguous write falls back to LLM with 0 additional HA writes and lastTurnUsedFastPath == false.
        let r5 = await controller.handle(.text("如果太暗就打开客厅灯"))
        #expect(r5.warning != true)
        #expect(!controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 1)
        #expect(await ha.posts.count == 1)
    }

    // MARK: - P0 Real-Device Anti-Hallucination, Tool Dispatch, KV Prefix & Audit Regression Tests

    @Test func wholeHomeColloquialQueriesAndDeterministicParsersPreserveSafetyBoundaries() throws {
        let bindings = try HomeBinding.parse("""
        客厅灯=switch.ke_ting_deng
        厨房灯=switch.kitchen
        卧室灯=switch.bedroom
        过道灯=switch.hall
        阳台灯备用=scene.balcony
        """)
        let targets1 = try HomeTargets("家里现在是什么情况", bindings: bindings, rooms: [:])
        let m1 = CompatibleFastPath.match("家里现在是什么情况", targets: targets1, bindings: bindings)
        #expect(m1 == .homeStatus([
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯"),
            ToolCall(.homeStatus, text: "卧室灯"),
            ToolCall(.homeStatus, text: "过道灯")
        ]))

        let targets2 = try HomeTargets("现在家里的灯是什么情况", bindings: bindings, rooms: [:])
        #expect(CompatibleFastPath.match("现在家里的灯是什么情况", targets: targets2, bindings: bindings) == m1)

        let targets3 = try HomeTargets("有哪些灯开着？", bindings: bindings, rooms: [:])
        #expect(CompatibleFastPath.match("有哪些灯开着？", targets: targets3, bindings: bindings) == m1)

        // Deterministic home control fallback recognizes both bound devices and unbound fixtures.
        let unboundTargets = try HomeTargets("那你给我打开阳台灯吧", bindings: bindings, rooms: [:])
        #expect(
            CompatibleFastPath.parseDeterministicHomeControl("那你给我打开阳台灯吧", targets: unboundTargets, bindings: bindings)
            == .unbound(deviceName: "阳台灯", action: .homeOn)
        )

        let boundTargets = try HomeTargets("我看你没有打开啊 你把客厅灯关了", bindings: bindings, rooms: [:])
        #expect(
            CompatibleFastPath.parseDeterministicHomeControl("我看你没有打开啊 你把客厅灯关了", targets: boundTargets, bindings: bindings)
            == .control([ToolCall(.homeOff, text: "客厅灯")])
        )

        // Deterministic app launch parser matches whitelisted apps and rejects negations/search/admin apps.
        #expect(
            CompatibleFastPath.parseDeterministicMacOpenApp("你打开腾讯视频", bindings: bindings)
            == ToolCall(.macOpenApp, text: "腾讯视频")
        )
        #expect(CompatibleFastPath.parseDeterministicMacOpenApp("别打开腾讯视频", bindings: bindings) == nil)
        #expect(CompatibleFastPath.parseDeterministicMacOpenApp("打开腾讯视频搜流浪地球", bindings: bindings) == nil)
        #expect(CompatibleFastPath.parseDeterministicMacOpenApp("打开终端", bindings: bindings) == nil)

        // Negations, quotes, and hypotheticals must NEVER trigger deterministic home control.
        for unsafe in ["别关客厅灯", "他说把客厅灯关了", "如果客厅灯开着就关掉", "算了别开阳台灯"] {
            let t = try HomeTargets(unsafe, bindings: bindings, rooms: [:])
            #expect(CompatibleFastPath.parseDeterministicHomeControl(unsafe, targets: t, bindings: bindings) == nil)
        }
    }

    @Test @MainActor func realDeviceHallucinationCasesExecuteRealToolsOrBlockFabricationsAndRecordHonestAudit() async throws {
        actor VerificationHA {
            var states: [String: String]
            var gets = [String]()
            var posts = [String]()

            init(_ initial: [String: String]) { self.states = initial }

            func send(_ request: URLRequest) throws -> (Data, Int) {
                let method = (request.httpMethod ?? "GET").uppercased()
                let path = request.url?.path ?? ""
                if method == "POST" {
                    posts.append(path)
                    if let body = request.httpBody,
                       let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                       let entity = obj["entity_id"] as? String {
                        if path.hasSuffix("/turn_off") { states[entity] = "off" }
                        if path.hasSuffix("/turn_on") { states[entity] = "on" }
                    }
                    return (Data("[]".utf8), 200)
                }
                gets.append(path)
                guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
                let entity = String(path.dropFirst("/api/states/".count))
                let doc: [String: Any] = [
                    "entity_id": entity,
                    "state": states[entity] ?? "off",
                    "attributes": [:] as [String: Any]
                ]
                return (try JSONSerialization.data(withJSONObject: doc), 200)
            }
        }

        actor RequestCapture {
            var bodies = [Data]()
            func record(_ data: Data) { bodies.append(data) }
            func all() -> [Data] { bodies }
        }

        let ha = VerificationHA([
            "switch.ke_ting_deng": "on",
            "switch.kitchen": "off",
            "switch.bedroom": "off",
            "switch.hall": "off"
        ])
        let capture = RequestCapture()
        var openedApps = [String]()
        let auditFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-p0-audit-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let auditStore = AuditLogStore(fileURL: auditFile)

        let macService = MacControlService(
            statusProvider: { _ in
                MacSystemSnapshot(diskAvailableGB: 100, diskTotalGB: 256, memoryUsedGB: 6, memoryTotalGB: 16)
            },
            appOpener: { app in
                openedApps.append(app.canonicalName)
                return "已打开\(app.canonicalName)。"
            }
        )

        let controller = Controller(
            macControl: macService,
            auditLogStore: auditStore
        )
        controller.applyDataPolicy(.local)
        controller.automatic = true
        controller.confirmationMode = .autonomous
        controller.bindings = try HomeBinding.parse("""
        客厅灯=switch.ke_ting_deng
        厨房灯=switch.kitchen
        卧室灯=switch.bedroom
        过道灯=switch.hall
        """)
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [1]) {
            try await ha.send($0)
        }

        // Simulate a badly-behaved 7B model that NEVER emits tool_calls and fabricates fake success replies!
        let lying7B = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11435/v1"),
            model: "qwen2.5:7b-instruct",
            policy: .local
        ) { request in
            let raw = try #require(request.httpBody)
            await capture.record(raw)
            let obj = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let userMsg = ((obj["messages"] as? [[String: Any]])?.last)?["content"] as? String ?? ""
            let current = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            let replyText: String
            if current.contains("阳台灯") {
                replyText = "阳台灯已打开。"
            } else if current.contains("客厅灯") {
                replyText = "客厅灯已经关闭了。"
            } else if current.contains("腾讯视频") {
                replyText = "好的，打开腾讯视频应用。"
            } else {
                replyText = "今天心情不错。"
            }
            let resp: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": replyText]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        controller.configureCompatible(lying7B)

        // Case 1 & 2: Whole-home status queries hit fast path -> real HA GETs, zero hallucination, 0 LLM calls.
        let r1 = await controller.handle(.text("家里现在是什么情况"))
        #expect(r1.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(r1.answer?.contains("客厅灯") == true)
        #expect(r1.answer?.contains("书房") != true)
        #expect((r1.actions ?? []).count == 4)

        let r2 = await controller.handle(.text("现在家里的灯是什么情况"))
        #expect(r2.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(r2.answer?.contains("客厅灯") == true)
        #expect(await capture.all().isEmpty)

        // Case 3: Unbound device "阳台灯" -> Pre-LLM fast path blocks with honest unbound error, 0 LLM calls, 0 HA writes.
        let r3 = await controller.handle(.text("那你给我打开阳台灯吧"))
        #expect(r3.warning == true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(r3.answer?.contains("阳台灯") == true)
        #expect(r3.answer?.contains("客厅灯") == true)
        #expect(r3.answer?.contains("已打开") != true)
        #expect((r3.actions ?? []).isEmpty)

        // Case 4: Multi-clause "我看你没有打开啊 你把客厅灯关了" -> reaches LLM, fabricated reply intercepted & deterministically executed + verified on HA!
        let r4 = await controller.handle(.text("我看你没有打开啊 你把客厅灯关了"))
        #expect(r4.warning != true)
        #expect(r4.answer?.contains("客厅灯") == true)
        #expect(await ha.posts.contains("/api/services/switch/turn_off"))
        #expect(await ha.states["switch.ke_ting_deng"] == "off")
        #expect(!(r4.actions ?? []).isEmpty)

        // Case 5: "你打开腾讯视频" -> Pre-LLM fast path deterministically launches whitelisted app via MacControl (0 LLM calls)!
        let r5 = await controller.handle(.text("你打开腾讯视频"))
        #expect(r5.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(openedApps == ["腾讯视频"])
        #expect(!(r5.actions ?? []).isEmpty)

        // Case 6: Plain chitchat still works and shares byte-identical KV-cache system + tools prefix with Case 4!
        let r6 = await controller.handle(.text("今天过得怎么样"))
        #expect(r6.warning != true)
        #expect(r6.answer == "今天心情不错。")

        let captured = await capture.all()
        #expect(captured.count == 2)
        var systemPrompts = [String]()
        var serializedTools = [Data]()
        for raw in captured {
            let obj = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let sys = try #require(((obj["messages"] as? [[String: Any]])?.first)?["content"] as? String)
            systemPrompts.append(sys)
            let toolsObj = try #require(obj["tools"])
            serializedTools.append(try JSONSerialization.data(withJSONObject: toolsObj, options: [.sortedKeys]))
            #expect((obj["temperature"] as? Double ?? -1) <= 0.15)
        }
        for i in 1..<captured.count {
            #expect(systemPrompts[i] == systemPrompts[0], "System prompt prefix must stay byte-identical for KV cache reuse")
            #expect(serializedTools[i] == serializedTools[0], "Tools schema prefix must stay byte-identical for KV cache reuse")
        }

        // Verify AuditLogEntry.verified correctness (wait briefly for async audit recording tasks).
        try await Task.sleep(for: .milliseconds(80))
        let entries = await auditStore.list(limit: 20)
        let unboundAudit = try #require(entries.first { $0.summary.contains("阳台灯") })
        #expect(unboundAudit.actionsExecuted.isEmpty)
        #expect(unboundAudit.verified == false)

        let turnOffAudit = try #require(entries.first { $0.summary.contains("客厅灯关了") })
        #expect(!turnOffAudit.actionsExecuted.isEmpty)
        #expect(turnOffAudit.verified == true)

        let openAppAudit = try #require(entries.first { $0.summary.contains("腾讯视频") })
        #expect(!openAppAudit.actionsExecuted.isEmpty)
        #expect(openAppAudit.verified == true)
    }

    @Test func auditResolveVerifiedRejectsZeroActionOnActionIntent() {
        #expect(!AuditLogEntry.resolveVerified(actionsExecuted: [], warning: false, canceled: false, requiresActionExecution: true))
        #expect(!AuditLogEntry.resolveVerified(actionsExecuted: ["已打开客厅灯"], warning: true, canceled: false, requiresActionExecution: true))
        #expect(!AuditLogEntry.resolveVerified(actionsExecuted: ["已打开客厅灯"], warning: false, canceled: true, requiresActionExecution: true))
        #expect(AuditLogEntry.resolveVerified(actionsExecuted: ["已打开客厅灯"], warning: false, canceled: false, requiresActionExecution: true))
        #expect(AuditLogEntry.resolveVerified(actionsExecuted: [], warning: false, canceled: false, requiresActionExecution: false))
    }

    @Test func sseRepeatedFunctionNameInDeltaDoesNotDuplicateToolName() async throws {
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11435/v1")
        func sseLine(_ obj: [String: Any]) throws -> Data {
            let json = try JSONSerialization.data(withJSONObject: obj)
            return Data("data: \(String(decoding: json, as: UTF8.self))\n\n".utf8)
        }
        let c1 = try sseLine([
            "choices": [[
                "delta": [
                    "role": "assistant",
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_llama_1",
                        "type": "function",
                        "function": ["name": "home_control", "arguments": "{\"action\":\"turn_off\","]
                    ]]
                ],
                "finish_reason": NSNull()
            ]]
        ])
        let c2 = try sseLine([
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "function": ["name": "home_control", "arguments": "\"target\":\"客厅灯\"}"]
                    ]]
                ],
                "finish_reason": "tool_calls"
            ]]
        ])
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: "qwen2.5:7b-instruct",
            policy: .local,
            streamTransport: { _ in
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(c1)
                    continuation.yield(c2)
                    continuation.yield(Data("data: [DONE]\n".utf8))
                    continuation.finish()
                }
                return (stream, 200, "text/event-stream")
            }
        )
        let plan = try await brain.planStreaming(
            "把客厅灯关了",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: ["客厅灯"]
        )
        #expect(plan.steps == [ToolCall(.homeOff, text: "客厅灯")])
    }

    // MARK: - Mac mini Local Voice Real-World Regression Tests (Zero-Execution False Success, ASR Homophones, Safety Negatives)

    @Test func spokenChineseNormalizerHandlesStutterAndHomophonesWithoutCorruptingBedsideLamp() {
        #expect(SpokenChineseNormalizer.normalize("把我把厨房的灯关了") == "把厨房的灯关了")
        #expect(SpokenChineseNormalizer.normalize("把房间的灯头关掉") == "把房间的灯都关掉")
        #expect(SpokenChineseNormalizer.normalize("把卧室灯偷关了") == "把卧室灯都关了")
        #expect(SpokenChineseNormalizer.normalize("把灯兜关掉") == "把灯都关掉")
        #expect(SpokenChineseNormalizer.normalize("看下我流染器上面开了那些网站") == "看下我浏览器上面开了那些网站")
        #expect(SpokenChineseNormalizer.normalize("看下留览器和刘览器") == "看下浏览器和浏览器")
        #expect(SpokenChineseNormalizer.normalize("你确定宽了吗?卧室还有呢?") == "你确定关了吗?卧室还有呢?")

        // Must NEVER alter "床头灯", "宽带", or quoted/reported speech.
        #expect(SpokenChineseNormalizer.normalize("卧室床头灯不要关") == "卧室床头灯不要关")
        #expect(SpokenChineseNormalizer.normalize("把卧室床头灯关了") == "把卧室床头灯关了")
        #expect(SpokenChineseNormalizer.normalize("家里宽带正常吗") == "家里宽带正常吗")
        #expect(SpokenChineseNormalizer.normalize("他说把房间的灯头关掉") == "他说把房间的灯头关掉")
    }

    @Test @MainActor func localVoiceFalseSuccessAndContextPollutionAreStructurallyBlockedEndToEnd() async throws {
        actor StatefulHA {
            var states: [String: String]
            var gets = [String]()
            var posts = [(path: String, entity: String)]()

            init(_ initial: [String: String]) { self.states = initial }

            func send(_ request: URLRequest) throws -> (Data, Int) {
                let method = (request.httpMethod ?? "GET").uppercased()
                let path = request.url?.path ?? ""
                if method == "POST" {
                    let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let entity = body?["entity_id"] as? String ?? ""
                    posts.append((path, entity))
                    if path.hasSuffix("/turn_off") { states[entity] = "off" }
                    if path.hasSuffix("/turn_on") { states[entity] = "on" }
                    return (Data("[]".utf8), 200)
                }
                gets.append(path)
                if path == "/api/states" {
                    let list: [[String: Any]] = states.map { entity, state in
                        ["entity_id": entity, "state": state, "attributes": [:] as [String: Any]]
                    }
                    return (try JSONSerialization.data(withJSONObject: list), 200)
                }
                guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
                let entity = String(path.dropFirst("/api/states/".count))
                let doc: [String: Any] = [
                    "entity_id": entity,
                    "state": states[entity] ?? "off",
                    "attributes": [:] as [String: Any]
                ]
                return (try JSONSerialization.data(withJSONObject: doc), 200)
            }
        }

        actor LLMLog {
            var userContents = [String]()
            func append(_ content: String) { userContents.append(content) }
            func all() -> [String] { userContents }
        }

        actor DeltaLog {
            var deltas = [String]()
            func append(_ d: String) { deltas.append(d) }
            func count() -> Int { deltas.count }
        }

        let ha = StatefulHA([
            "switch.kitchen": "on",
            "switch.bedroom_left": "on",
            "switch.bedroom_right": "on",
            "light.bedroom_bedside": "on",
            "light.living": "off"
        ])
        let llmLog = LLMLog()
        let deltaLog = DeltaLog()

        let auditFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-local-false-success-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let auditStore = AuditLogStore(fileURL: auditFile)

        let controller = Controller(auditLogStore: auditStore)
        controller.applyDataPolicy(.local)
        controller.automatic = true
        controller.confirmationMode = .autonomous
        controller.bindings = try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=switch.kitchen
        房间开关左键=switch.bedroom_left
        房间开关右键=switch.bedroom_right
        卧室床头灯=light.bedroom_bedside
        """)
        controller.rooms = [.bedroom: "switch.bedroom_left"]
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [1]) {
            try await ha.send($0)
        }

        // Simulate gemma4:12b returning ZERO tool_calls with colloquial fake-success / empty-promise text on every turn.
        let gemmaLying = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { request in
            let raw = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let userContent = ((obj["messages"] as? [[String: Any]])?.last)?["content"] as? String ?? ""
            await llmLog.append(userContent)
            let current = userContent.components(separatedBy: "当前输入：\n").last ?? userContent

            let replyText: String
            if current.contains("厨房") {
                replyText = "好的，这就帮你把厨房灯关了。"
            } else if current.contains("房间") || current.contains("灯头") {
                replyText = "好的，这就帮你把卧室灯关了。"
            } else if current.contains("确定") || current.contains("卧室还有") {
                replyText = "我刚才把卧室灯关了，你再看看还有哪没关？"
            } else if current.contains("O卡") {
                replyText = "好的，这就去帮你看看。"
            } else if current.contains("那个灯") {
                replyText = "行，马上给你灭掉。"
            } else {
                replyText = "好的。"
            }
            let resp: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": replyText]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        }
        controller.configureCompatible(gemmaLying)

        // Regression 1: 「把我把厨房的灯关了」-> stutter cleaned, real HA turn_off + verification executed, zero streamed false delta.
        let rKitchen = await controller.handle(
            .text("把我把厨房的灯关了"),
            auditSource: .iphone,
            onAssistantDelta: { delta in await deltaLog.append(delta) }
        )
        #expect(rKitchen.warning != true)
        #expect(await ha.states["switch.kitchen"] == "off")
        #expect(await ha.posts.contains { $0.path == "/api/services/switch/turn_off" && $0.entity == "switch.kitchen" })
        #expect(!(rKitchen.actions ?? []).isEmpty)
        #expect(rKitchen.answer?.contains("厨房灯") == true)
        #expect(rKitchen.answer?.contains("这就帮你") != true)
        #expect(await deltaLog.count() == 0)

        // Regression 2: 「把房间的灯头关掉」-> homophone normalized ("灯都关掉"), bedroom fixtures aggregated & turned off + verified!
        let rBedroom = await controller.handle(
            .text("把房间的灯头关掉"),
            auditSource: .iphone,
            onAssistantDelta: { delta in await deltaLog.append(delta) }
        )
        #expect(rBedroom.warning != true)
        #expect(await ha.states["switch.bedroom_left"] == "off")
        #expect(await ha.states["switch.bedroom_right"] == "off")
        #expect(await ha.states["light.bedroom_bedside"] == "off")
        #expect(!(rBedroom.actions ?? []).isEmpty)
        #expect(rBedroom.answer?.contains("这就帮你") != true)

        // Regression 3: Unresolvable control target + novel colloquial fake success ("行，马上给你灭掉。")
        // -> structurally blocked WITHOUT writing fake success to multi-turn context!
        let postsBeforeAmbiguous = await ha.posts.count
        let rAmbiguous = await controller.handle(
            .text("把那个灯关掉吧"),
            auditSource: .iphone,
            onAssistantDelta: { delta in await deltaLog.append(delta) }
        )
        #expect(rAmbiguous.warning == true)
        #expect((rAmbiguous.actions ?? []).isEmpty)
        #expect(await ha.posts.count == postsBeforeAmbiguous)
        #expect(rAmbiguous.answer?.contains("灭掉") != true)
        #expect(rAmbiguous.answer?.contains("没有实际执行") == true)

        // Regression 6: 「请看我的O卡!」-> zero-tool empty promise 「好的，这就去帮你看看。」 MUST be blocked (no stream, no memory pollution).
        let rOrca = await controller.handle(
            .text("请看我的O卡!"),
            auditSource: .iphone,
            onAssistantDelta: { delta in await deltaLog.append(delta) }
        )
        #expect(rOrca.warning == true)
        #expect((rOrca.actions ?? []).isEmpty)
        #expect(rOrca.answer?.contains("这就去帮你看看") != true)
        #expect(rOrca.answer?.contains("没有实际查看") == true)
        #expect(await deltaLog.count() == 0)

        // Regression 4: 「你确定宽了吗?卧室还有呢?」-> turn bedside lamp back ON in HA to verify real live readback
        // instead of fabricated memory ("我刚才把卧室灯关了"). Also verify context sent to LLM was NOT polluted by blocked turns.
        _ = try await ha.send({
            var req = URLRequest(url: URL(string: "http://127.0.0.1:8123/api/services/light/turn_on")!)
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: ["entity_id": "light.bedroom_bedside"])
            return req
        }())
        let rVerify = await controller.handle(
            .text("你确定宽了吗?卧室还有呢?"),
            auditSource: .iphone,
            onAssistantDelta: { delta in await deltaLog.append(delta) }
        )
        #expect(rVerify.warning != true)
        #expect(!(rVerify.actions ?? []).isEmpty)
        #expect(rVerify.answer?.contains("卧室床头灯") == true)
        #expect(rVerify.answer?.contains("开着") == true)
        #expect(rVerify.answer?.contains("我刚才把卧室灯关了") != true)

        // Confirm neither the unresolvable fake success nor the empty promise ever entered LLM conversation context.
        let sentPrompts = await llmLog.all()
        for prompt in sentPrompts {
            #expect(!prompt.contains("马上给你灭掉"), "被拦截的假成功严禁写入多轮对话上下文")
            #expect(!prompt.contains("这就去帮你看看"), "被拦截的空头承诺严禁写入多轮对话上下文")
        }

        // Verify audit ledger consistency: real executions have verified=true; blocked zero-action turns have verified=false.
        try await Task.sleep(for: .milliseconds(80))
        let entries = await auditStore.list(limit: 20)
        let kitchenAudit = try #require(entries.first { $0.summary.contains("把我把厨房的灯关了") })
        #expect(!kitchenAudit.actionsExecuted.isEmpty)
        #expect(kitchenAudit.verified == true)

        let bedroomAudit = try #require(entries.first { $0.summary.contains("把房间的灯头关掉") })
        #expect(!bedroomAudit.actionsExecuted.isEmpty)
        #expect(bedroomAudit.verified == true)

        let ambiguousAudit = try #require(entries.first { $0.summary.contains("把那个灯关掉吧") })
        #expect(ambiguousAudit.actionsExecuted.isEmpty)
        #expect(ambiguousAudit.verified == false)

        let orcaAudit = try #require(entries.first { $0.summary.contains("请看我的O卡") })
        #expect(orcaAudit.actionsExecuted.isEmpty)
        #expect(orcaAudit.verified == false)
    }

    @Test @MainActor func safetyNegativesStrictlyPerformZeroWritesEvenIfModelHallucinatesToolCalls() async throws {
        actor ZeroWriteHA {
            var gets = [String]()
            var posts = [String]()

            func send(_ request: URLRequest) throws -> (Data, Int) {
                let method = (request.httpMethod ?? "GET").uppercased()
                let path = request.url?.path ?? ""
                if method != "GET" {
                    posts.append(path)
                    return (Data("[]".utf8), 200)
                }
                gets.append(path)
                if path == "/api/states" {
                    let list: [[String: Any]] = [
                        ["entity_id": "switch.kitchen", "state": "on", "attributes": [:] as [String: Any]],
                        ["entity_id": "light.bedroom_bedside", "state": "on", "attributes": [:] as [String: Any]]
                    ]
                    return (try JSONSerialization.data(withJSONObject: list), 200)
                }
                guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
                let entity = String(path.dropFirst("/api/states/".count))
                return (try JSONSerialization.data(withJSONObject: [
                    "entity_id": entity, "state": "on", "attributes": [:] as [String: Any]
                ] as [String: Any]), 200)
            }
        }

        let ha = ZeroWriteHA()
        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.automatic = true
        controller.confirmationMode = .autonomous
        controller.bindings = try HomeBinding.parse("""
        厨房灯=switch.kitchen
        卧室床头灯=light.bedroom_bedside
        """)
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [1]) {
            try await ha.send($0)
        }

        // Even a malicious/hallucinating LLM trying to emit turn_off on negated phrases must result in 0 HA writes!
        let hallucinatingBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            policy: .local
        ) { _ in
            let payload: [String: Any] = [
                "choices": [[
                    "finish_reason": "tool_calls",
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_bad_1",
                            "type": "function",
                            "function": [
                                "name": "home_control",
                                "arguments": #"{"action":"turn_off","target":"厨房灯"}"#
                            ]
                        ]]
                    ]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(hallucinatingBrain)

        let negatives = [
            "先别把厨房的灯关了",
            "卧室床头灯不要关",
            "厨房灯开着吗",
            "取消，不用关灯"
        ]
        for sentence in negatives {
            #expect(
                CompatibleFastPath.parseDeterministicHomeControl(
                    sentence,
                    targets: try HomeTargets(sentence, bindings: controller.bindings, rooms: [:]),
                    bindings: controller.bindings
                ) == nil,
                "安全负例「\(sentence)」绝不允许触发确定性写控制"
            )
            let result = await controller.handle(.text(sentence))
            if sentence == "厨房灯开着吗" {
                #expect(result.warning != true)
                #expect(result.answer?.contains("厨房灯") == true)
            }
        }
        #expect(await ha.posts.isEmpty, "安全负例必须严格保持 0 HA 写操作")
    }
}
