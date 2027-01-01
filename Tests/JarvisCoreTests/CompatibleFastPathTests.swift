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

        // 3. Write request falls back to LLM with 0 HA writes and lastTurnUsedFastPath == false.
        let r4 = await controller.handle(.text("打开客厅灯"))
        #expect(r4.warning != true)
        #expect(!controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 1)
        #expect(await ha.posts.isEmpty)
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

        // Case 3: Unbound device "阳台灯" -> fabricated "阳台灯已打开。" is blocked; honest unbound error lists real devices.
        let r3 = await controller.handle(.text("那你给我打开阳台灯吧"))
        #expect(r3.warning == true)
        #expect(r3.answer?.contains("阳台灯") == true)
        #expect(r3.answer?.contains("客厅灯") == true)
        #expect(r3.answer?.contains("已打开") != true)
        #expect((r3.actions ?? []).isEmpty)

        // Case 4: "我看你没有打开啊 你把客厅灯关了" -> fabricated reply intercepted & deterministically executed + verified on HA!
        let r4 = await controller.handle(.text("我看你没有打开啊 你把客厅灯关了"))
        #expect(r4.warning != true)
        #expect(r4.answer?.contains("客厅灯") == true)
        #expect(await ha.posts.contains("/api/services/switch/turn_off"))
        #expect(await ha.states["switch.ke_ting_deng"] == "off")
        #expect(!(r4.actions ?? []).isEmpty)

        // Case 5: "你打开腾讯视频" -> fabricated reply intercepted & deterministically launches whitelisted app via MacControl!
        let r5 = await controller.handle(.text("你打开腾讯视频"))
        #expect(r5.warning != true)
        #expect(openedApps == ["腾讯视频"])
        #expect(!(r5.actions ?? []).isEmpty)

        // Case 6: Plain chitchat still works and shares byte-identical KV-cache system + tools prefix with turns 3, 4, 5!
        let r6 = await controller.handle(.text("今天过得怎么样"))
        #expect(r6.warning != true)
        #expect(r6.answer == "今天心情不错。")

        let captured = await capture.all()
        #expect(captured.count == 4)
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
}
