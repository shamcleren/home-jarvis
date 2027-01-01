import Foundation
import Testing
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

private typealias JSONObj = [String: Any]

private actor VerificationHA {
    var gets = [String]()
    var posts = [(path: String, entity: String)]()
    var states: [String: String]
    var brightness: [String: Int]
    var stuckEntities: Set<String>
    var failingPostEntities: Set<String>

    init(
        states: [String: String],
        brightness: [String: Int] = [:],
        stuckEntities: Set<String> = [],
        failingPostEntities: Set<String> = []
    ) {
        self.states = states
        self.brightness = brightness
        self.stuckEntities = stuckEntities
        self.failingPostEntities = failingPostEntities
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let path = try #require(request.url?.path)
        if request.httpMethod == "POST" {
            let obj = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? JSONObj) ?? [:]
            let entity = obj["entity_id"] as? String ?? ""
            posts.append((path, entity))
            if failingPostEntities.contains(entity) {
                return (Data("error".utf8), 500)
            }
            if !stuckEntities.contains(entity) && !path.contains("/scene/") {
                if path.hasSuffix("/turn_off") {
                    states[entity] = "off"
                    brightness[entity] = 0
                } else {
                    states[entity] = "on"
                    if let pct = obj["brightness_pct"] as? Int {
                        brightness[entity] = pct
                    }
                }
            }
            return (Data("[]".utf8), 200)
        }
        gets.append(path)
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        let state = states[entity] ?? "unavailable"
        var attrs: JSONObj = [:]
        if let pct = brightness[entity] {
            attrs["brightness"] = Int((Double(pct) * 255.0 / 100.0).rounded())
        }
        let doc: JSONObj = ["entity_id": entity, "state": state, "attributes": attrs]
        return (try JSONSerialization.data(withJSONObject: doc), 200)
    }
}

private func mockCompatibleToolCalls(_ calls: [(name: String, arguments: String)], content: Any = NSNull()) throws -> (Data, Int) {
    let serialized: [JSONObj] = calls.enumerated().map { idx, call in
        [
            "id": "call_\(idx + 1)",
            "type": "function",
            "function": [
                "name": call.name,
                "arguments": call.arguments
            ] as JSONObj
        ]
    }
    let payload: JSONObj = [
        "choices": [[
            "finish_reason": "tool_calls",
            "message": [
                "role": "assistant",
                "content": content,
                "tool_calls": serialized
            ] as JSONObj
        ] as JSONObj]
    ]
    return (try JSONSerialization.data(withJSONObject: payload), 200)
}

@Suite struct ExecutionPolicyTests {
    private func sampleBindings() throws -> [HomeBinding] {
        try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=light.kitchen
        卧室灯=switch.bedroom
        客厅总闸开关=switch.main_breaker
        观影模式=scene.movie
        """)
    }

    @Test func unifiedPolicyWhitelistAndRiskTieringAcrossAllThreeEntries() throws {
        let bindings = try sampleBindings()

        for entry in [ExecutionEntry.standard, .realtime, .compatible] {
            // 1. Read-only query -> allow(.readOnly)
            let readDecision = ExecutionPolicy.evaluate(
                [ToolCall(.homeStatus, text: "客厅灯")],
                entry: entry,
                bindings: bindings
            )
            if case .allow(let risk, let resolved) = readDecision {
                #expect(risk == .readOnly)
                #expect(resolved.count == 1)
            } else {
                Issue.record("\(entry) 只读查询应放行")
            }

            // 2. Low-risk media -> allow(.lowRisk)
            let mediaDecision = ExecutionPolicy.evaluate(
                [ToolCall(.pause)],
                entry: entry,
                bindings: bindings
            )
            if case .allow(let risk, _) = mediaDecision {
                #expect(risk == .lowRisk)
            } else {
                Issue.record("\(entry) 低风险媒体控制应放行")
            }

            // 3. Single whitelisted light write -> allow(.standardWrite)
            let singleLight = ExecutionPolicy.evaluate(
                [ToolCall(.homeOn, text: "客厅灯")],
                entry: entry,
                bindings: bindings
            )
            if case .allow(let risk, let resolved) = singleLight {
                #expect(risk == .standardWrite)
                #expect(resolved.first?.device.entity == "light.living")
            } else {
                Issue.record("\(entry) 白名单单灯开灯应为 standardWrite 放行")
            }

            // 4. Unbound/unknown device -> hard code-level deny with natural Chinese reply
            let unknown = ExecutionPolicy.evaluate(
                [ToolCall(.homeOn, text: "地下室灯")],
                entry: entry,
                bindings: bindings
            )
            if case .deny(let msg) = unknown {
                #expect(msg.contains("还没绑定地下室灯"))
            } else {
                Issue.record("\(entry) 未绑定设备必须硬拒绝")
            }

            // 5. Batch write (2+ devices) -> highRiskWrite requiring confirmation
            let batch = ExecutionPolicy.evaluate(
                [ToolCall(.homeOff, text: "客厅灯"), ToolCall(.homeOff, text: "卧室灯")],
                entry: entry,
                bindings: bindings
            )
            if case .requireConfirmation(let risk, let prompt, let resolved) = batch {
                #expect(risk == .highRiskWrite)
                #expect(prompt.contains("客厅灯") && prompt.contains("卧室灯") && prompt.contains("确认"))
                #expect(resolved.count == 2)
            } else {
                Issue.record("\(entry) 批量写操作必须要求二次确认")
            }

            // 6. Scene activation -> highRiskWrite requiring confirmation
            let scene = ExecutionPolicy.evaluate(
                [ToolCall(.homeScene, text: "观影模式")],
                entry: entry,
                bindings: bindings
            )
            if case .requireConfirmation(let risk, let prompt, _) = scene {
                #expect(risk == .highRiskWrite)
                #expect(prompt.contains("观影模式") && prompt.contains("确认"))
            } else {
                Issue.record("\(entry) 场景切换必须要求二次确认")
            }

            // 7. Sensitive non-lighting switch -> highRiskWrite requiring confirmation
            let sensitive = ExecutionPolicy.evaluate(
                [ToolCall(.homeOff, text: "客厅总闸开关")],
                entry: entry,
                bindings: bindings
            )
            if case .requireConfirmation(let risk, _, _) = sensitive {
                #expect(risk == .highRiskWrite)
            } else {
                Issue.record("\(entry) 敏感设备必须要求二次确认")
            }
        }

        // Desktop action is always denied in compatible mode even when desktopEnabled == true.
        let compatDesktop = ExecutionPolicy.evaluate(
            [ToolCall(.click, text: "播放")],
            entry: .compatible,
            bindings: bindings,
            desktopEnabled: true
        )
        if case .deny(let msg) = compatDesktop {
            #expect(msg.contains("桌面"))
        } else {
            Issue.record("兼容模式必须禁止桌面 GUI 点击")
        }

        // Confirmation intent parser recognizes standalone confirm/cancel words without misclassifying compound sentences.
        for yes in ["确认", "好的", "执行", "可以", "好的。", "嗯，确认！"] {
            #expect(ExecutionPolicy.parseConfirmationIntent(yes) == .confirm)
        }
        for no in ["取消", "算了", "不用", "不用了。", "还是算了"] {
            #expect(ExecutionPolicy.parseConfirmationIntent(no) == .cancel)
        }
        for nonConfirm in ["确认一下客厅灯开着吗", "好的帮我打开厨房灯", "算了别关，暂停电影", "打开客厅灯"] {
            #expect(ExecutionPolicy.parseConfirmationIntent(nonConfirm) == nil)
        }
    }

    @Test @MainActor func compatibleModeUnlocksSingleLightControlWithPostVerification() async throws {
        let ha = VerificationHA(states: ["light.living": "off", "light.kitchen": "on"])
        let controller = Controller()
        controller.bindings = try sampleBindings()
        controller.hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "fixture",
            verificationDelaysMs: [0]
        ) { try await ha.send($0) }

        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { request in
            let raw = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: raw) as? JSONObj)
            let userMsg = ((body["messages"] as? [JSONObj])?.last)?["content"] as? String ?? ""
            let current = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            if current.contains("打开客厅灯") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"客厅灯"}"#)
                ])
            }
            if current.contains("调暗") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"dim","target":"客厅灯"}"#)
                ])
            }
            if current.contains("亮度调到五十") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"set_brightness","target":"客厅灯","brightness":50}"#)
                ])
            }
            if current.contains("关掉厨房灯") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"turn_off","target":"厨房灯"}"#)
                ])
            }
            return try mockCompatibleToolCalls([
                (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"地下室灯"}"#)
            ])
        }
        controller.configureCompatible(brain)

        // 1. Single light turn_on -> executes directly, verifies state == on, natural spoken confirmation.
        let r1 = await controller.handle(.text("打开客厅灯"))
        #expect(r1.warning != true)
        #expect(r1.pending == nil)
        #expect(r1.answer == "客厅灯已经打开了。")
        #expect(await ha.states["light.living"] == "on")

        // 2. Single light dim -> defaults to 30%, verifies brightness.
        let r2 = await controller.handle(.text("把客厅灯调暗一点"))
        #expect(r2.warning != true)
        #expect(r2.answer == "客厅灯亮度已经调到 30% 了。")
        #expect(await ha.brightness["light.living"] == 30)

        // 3. Single light set_brightness -> verifies 50%.
        let r3 = await controller.handle(.text("把客厅灯亮度调到五十"))
        #expect(r3.warning != true)
        #expect(r3.answer == "客厅灯亮度已经调到 50% 了。")
        #expect(await ha.brightness["light.living"] == 50)

        // 4. Single light turn_off -> verifies state == off.
        let r4 = await controller.handle(.text("关掉厨房灯"))
        #expect(r4.warning != true)
        #expect(r4.answer == "厨房灯已经关上了。")
        #expect(await ha.states["light.kitchen"] == "off")

        // 5. Unbound device ("地下室灯") -> hard code-level rejection, 0 extra HA writes.
        let postsBeforeUnknown = await ha.posts.count
        let r5 = await controller.handle(.text("打开地下室灯"))
        #expect(r5.warning == true)
        #expect(r5.message.contains("还没绑定地下室灯"))
        #expect(await ha.posts.count == postsBeforeUnknown)
    }

    @Test @MainActor func compatibleAndStandardHighRiskConfirmationLoopViaSpokenConfirmAndCancel() async throws {
        let ha = VerificationHA(states: ["light.living": "on", "light.kitchen": "on", "scene.movie": "unknown"])
        let controller = Controller()
        controller.bindings = try sampleBindings()
        controller.hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "fixture",
            verificationDelaysMs: [0]
        ) { try await ha.send($0) }

        let compatBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { request in
            let raw = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: raw) as? JSONObj)
            let userMsg = ((body["messages"] as? [JSONObj])?.last)?["content"] as? String ?? ""
            let current = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            if current.contains("观影模式") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"activate_scene","target":"观影模式"}"#)
                ])
            }
            return try mockCompatibleToolCalls([
                (CompatibleBrain.homeControlToolName, #"{"action":"turn_off","target":"客厅灯"}"#),
                (CompatibleBrain.homeControlToolName, #"{"action":"turn_off","target":"厨房灯"}"#)
            ])
        }
        controller.configureCompatible(compatBrain)

        // Batch write in compatible mode -> enters pending with 0 HA writes.
        let batchPrompt = await controller.handle(.text("把客厅灯和厨房灯都关了"))
        #expect(batchPrompt.warning != true)
        #expect(batchPrompt.pending != nil)
        #expect(batchPrompt.answer?.contains("确认") == true)
        #expect(await ha.posts.isEmpty)

        // Next turn says "算了" -> cancels pending with 0 HA writes.
        let cancelled = await controller.handle(.text("算了"))
        #expect(cancelled.warning != true)
        #expect(cancelled.pending == nil)
        #expect(cancelled.answer?.contains("取消") == true)
        #expect(controller.pending == nil)
        #expect(await ha.posts.isEmpty)

        // Re-issue batch write, next turn says "确认" -> executes both and clears pending.
        let batchPrompt2 = await controller.handle(.text("把客厅灯和厨房灯都关了"))
        #expect(batchPrompt2.pending != nil)
        #expect(await ha.posts.isEmpty)

        let confirmed = await controller.handle(.text("确认"))
        #expect(confirmed.warning != true)
        #expect(confirmed.pending == nil)
        #expect(controller.pending == nil)
        #expect(await ha.states["light.living"] == "off")
        #expect(await ha.states["light.kitchen"] == "off")
        #expect(await ha.posts.count == 2)

        // Scene switch in compatible mode also requires confirmation.
        let scenePrompt = await controller.handle(.text("切换观影模式"))
        #expect(scenePrompt.pending != nil)
        #expect(scenePrompt.answer?.contains("观影模式") == true)
        #expect(await ha.posts.count == 2)

        let sceneConfirmed = await controller.handle(.text("好的"))
        #expect(sceneConfirmed.warning != true)
        #expect(sceneConfirmed.pending == nil)
        #expect(await ha.posts.count == 3)
        #expect(await ha.posts.last?.entity == "scene.movie")
    }

    @Test @MainActor func realtimeEntryEnforcesUnifiedHighRiskConfirmationAndNeverBypasses() async throws {
        let ha = VerificationHA(states: ["light.living": "on", "light.kitchen": "on", "scene.movie": "unknown"])
        let controller = Controller()
        controller.bindings = try sampleBindings()
        controller.hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "fixture",
            verificationDelaysMs: [0]
        ) { try await ha.send($0) }

        let rtHub = controller.realtimeHub
        let turnID = UUID()

        // 1. Batch write in Realtime -> MUST NOT call executeConfirmed directly; stages controller.pending with 0 HA writes!
        let batchArgs = #"""
        {"operations":[
          {"op":"off","device":"客厅灯"},
          {"op":"off","device":"厨房灯"}
        ]}
        """#
        let batchOut = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_batch_1", name: "control_home", arguments: batchArgs),
            turnID: turnID
        )
        let batchJSON = try #require(JSONSerialization.jsonObject(with: Data(batchOut.utf8)) as? JSONObj)
        #expect(batchJSON["ok"] as? Bool == true)
        #expect(batchJSON["requires_confirmation"] as? Bool == true)
        #expect(controller.pending != nil)
        #expect(await ha.posts.isEmpty)

        // 2. Cancel via confirm_pending -> clears pending with 0 HA writes.
        let cancelOut = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_cancel_1", name: "confirm_pending", arguments: #"{"decision":"cancel"}"#),
            turnID: turnID
        )
        let cancelJSON = try #require(JSONSerialization.jsonObject(with: Data(cancelOut.utf8)) as? JSONObj)
        #expect(cancelJSON["ok"] as? Bool == true)
        #expect(cancelJSON["cancelled"] as? Bool == true)
        #expect(controller.pending == nil)
        #expect(await ha.posts.isEmpty)

        // 3. Re-issue batch write and confirm via confirm_pending -> executes both and verifies.
        _ = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_batch_2", name: "control_home", arguments: batchArgs),
            turnID: turnID
        )
        #expect(controller.pending != nil)
        #expect(await ha.posts.isEmpty)

        let confirmOut = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_confirm_1", name: "confirm_pending", arguments: #"{"decision":"confirm"}"#),
            turnID: turnID
        )
        let confirmJSON = try #require(JSONSerialization.jsonObject(with: Data(confirmOut.utf8)) as? JSONObj)
        #expect(confirmJSON["ok"] as? Bool == true)
        #expect(confirmJSON["verified"] as? Bool == true)
        #expect(controller.pending == nil)
        #expect(await ha.posts.count == 2)
        #expect(await ha.states["light.living"] == "off")
        #expect(await ha.states["light.kitchen"] == "off")

        // 4. Scene activation in Realtime also requires confirmation (0 HA writes before confirm).
        let sceneOut = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_scene_1", name: "control_home", arguments: #"{"operations":[{"op":"scene","device":"观影模式"}]}"#),
            turnID: turnID
        )
        let sceneJSON = try #require(JSONSerialization.jsonObject(with: Data(sceneOut.utf8)) as? JSONObj)
        #expect(sceneJSON["requires_confirmation"] as? Bool == true)
        #expect(controller.pending != nil)
        #expect(await ha.posts.count == 2)

        // 5. Unbound device in Realtime -> hard code-level rejection with natural Chinese message, 0 HA writes.
        let unknownOut = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt_unknown_1", name: "control_home", arguments: #"{"operations":[{"op":"on","device":"地下室灯"}]}"#),
            turnID: turnID
        )
        let unknownJSON = try #require(JSONSerialization.jsonObject(with: Data(unknownOut.utf8)) as? JSONObj)
        #expect(unknownJSON["ok"] as? Bool == false)
        #expect((unknownJSON["error"] as? String)?.contains("还没绑定地下室灯") == true)
        #expect(await ha.posts.count == 2)
    }

    @Test @MainActor func antiAccidentalWriteGuardBlocksNegationsQuotesAndRetractionsEvenOnModelHallucination() async throws {
        let ha = VerificationHA(states: ["light.living": "off"])
        let controller = Controller()
        controller.bindings = try sampleBindings()
        controller.hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "fixture",
            verificationDelaysMs: [0]
        ) { try await ha.send($0) }

        // Even if a local model hallucinates a turn_on call on negated/quoted/retracted utterances, 0 HA writes occur.
        let hallucinatingBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen-hallucinate"
        ) { _ in
            try mockCompatibleToolCalls([
                (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"客厅灯"}"#)
            ])
        }
        controller.configureCompatible(hallucinatingBrain)

        for sentence in ["算了别关客厅灯", "他说打开客厅灯", "别打开客厅灯", "如果客厅灯开着就关掉"] {
            let reply = await controller.handle(.text(sentence))
            #expect(reply.pending == nil)
            #expect(reply.actions?.isEmpty == true, "防误写护栏必须拦截「\(sentence)」")
        }
        #expect(await ha.posts.isEmpty)
        #expect(await ha.states["light.living"] == "off")
    }

    @Test @MainActor func postExecutionVerificationReportsHonestMismatchAndFailFastStopsMultiStepWrites() async throws {
        // Case A: Single light stays "off" after turn_on -> honest warning, never falsely reports success.
        let stuckHA = VerificationHA(
            states: ["light.living": "off", "light.kitchen": "off"],
            stuckEntities: ["light.living"]
        )
        let controller = Controller()
        controller.bindings = try sampleBindings()
        controller.hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "fixture",
            verificationDelaysMs: [0]
        ) { try await stuckHA.send($0) }

        let compatBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { request in
            let raw = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: raw) as? JSONObj)
            let userMsg = ((body["messages"] as? [JSONObj])?.last)?["content"] as? String ?? ""
            let current = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            if current.contains("两盏灯") {
                return try mockCompatibleToolCalls([
                    (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"客厅灯"}"#),
                    (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"厨房灯"}"#)
                ])
            }
            return try mockCompatibleToolCalls([
                (CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"客厅灯"}"#)
            ])
        }
        controller.configureCompatible(compatBrain)

        let stuckResult = await controller.handle(.text("打开客厅灯"))
        #expect(stuckResult.warning == true)
        #expect(stuckResult.answer?.contains("还是关着的") == true)
        #expect(stuckResult.answer?.contains("已经打开") != true)
        #expect(await stuckHA.posts.count == 1)

        // Case B: Multi-step batch write Fail-Fast -> step 1 fails verification, step 2 ("厨房灯") MUST NOT be called!
        let batchPrompt = await controller.handle(.text("打开两盏灯"))
        #expect(batchPrompt.pending != nil)
        let postsBeforeConfirm = await stuckHA.posts.count

        let failFastResult = await controller.handle(.text("确认"))
        #expect(failFastResult.warning == true)
        #expect(failFastResult.answer?.contains("还是关着的") == true)
        let postsAfterConfirm = await stuckHA.posts
        // Only 1 additional POST (for light.living); light.kitchen must NEVER be written after step 1 failed.
        #expect(postsAfterConfirm.count == postsBeforeConfirm + 1)
        #expect(!postsAfterConfirm.contains(where: { $0.entity == "light.kitchen" }))
        #expect(await stuckHA.states["light.kitchen"] == "off")
    }
}
