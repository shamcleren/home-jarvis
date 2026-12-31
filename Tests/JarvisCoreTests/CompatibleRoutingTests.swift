import Foundation
import Testing
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

private typealias JSONDict = [String: Any]

private func chatTextResponse(_ content: String, finishReason: String = "stop") throws -> (Data, Int) {
    let payload: JSONDict = [
        "choices": [[
            "finish_reason": finishReason,
            "message": [
                "role": "assistant",
                "content": content
            ] as JSONDict
        ] as JSONDict]
    ]
    return (try JSONSerialization.data(withJSONObject: payload), 200)
}

private func chatToolResponse(name: String, arguments: String, finishReason: String = "tool_calls") throws -> (Data, Int) {
    let payload: JSONDict = [
        "choices": [[
            "finish_reason": finishReason,
            "message": [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_1",
                    "type": "function",
                    "function": [
                        "name": name,
                        "arguments": arguments
                    ] as JSONDict
                ] as JSONDict]
            ] as JSONDict
        ] as JSONDict]
    ]
    return (try JSONSerialization.data(withJSONObject: payload), 200)
}

private func decodeJSON(_ data: Data) throws -> JSONDict {
    try #require(JSONSerialization.jsonObject(with: data) as? JSONDict)
}

private actor MockReadOnlyHA {
    var gets = [String]()
    var posts = [String]()
    var states: [String: String]

    init(_ states: [String: String]) {
        self.states = states
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let path = try #require(request.url?.path)
        if request.httpMethod == "POST" {
            posts.append(path)
            return (Data("[]".utf8), 200)
        }
        gets.append(path)
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        let state = states[entity] ?? "unavailable"
        let doc: JSONDict = ["entity_id": entity, "state": state, "attributes": JSONDict()]
        return (try JSONSerialization.data(withJSONObject: doc), 200)
    }
}

private final class ForbiddenRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    func connect(request: URLRequest) async throws {
        Issue.record("兼容模式下不得连接旧 OpenAI Realtime")
        throw Problem.message("不应连接 Realtime")
    }
    func send(text: String) async throws {
        Issue.record("兼容模式下不得向旧 OpenAI Realtime 发送消息")
    }
    func receive() async throws -> String {
        throw CancellationError()
    }
    func close() {}
}

private actor RequestRecorder {
    var bodies = [Data]()
    func record(_ body: Data) { bodies.append(body) }
    func count() -> Int { bodies.count }
    func last() -> Data? { bodies.last }
}

@Suite struct CompatibleRoutingTests {
    @Test @MainActor func restorePrefersCompatibleAndNeverFallsBackToCloud() throws {
        let suite = "local.homejarvis.compatible.restore." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Seed legacy cloud & realtime preferences alongside valid keyless compatible config.
        defaults.set(CloudModel.astra.rawValue, forKey: BrainSettings.preference)
        defaults.set(CloudModel.terra.rawValue, forKey: BrainSettings.visualPreference)
        defaults.set(true, forKey: "jarvis.cloudVision")
        defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
        defaults.set(true, forKey: CompatibleSettings.enabledPreference)
        defaults.set("http://127.0.0.1:11434/v1", forKey: CompatibleSettings.addressPreference)
        defaults.set("qwen3:8b", forKey: CompatibleSettings.modelPreference)
        defaults.set(false, forKey: CompatibleSettings.hasKeyPreference)

        let forbiddenCompatibleStore = CompatibleSettings.CredentialStore(
            load: { service in
                Issue.record("不应访问兼容服务真实钥匙串：\(service)")
                return nil
            },
            save: { _, service in
                Issue.record("不应写入兼容服务真实钥匙串：\(service)")
            },
            delete: { service in
                Issue.record("不应删除兼容服务真实钥匙串：\(service)")
            }
        )
        let forbiddenCloudKeyLoader: (CloudModel) -> String? = { model in
            Issue.record("兼容模式恢复时不得访问云端钥匙串：\(model.rawValue)")
            return nil
        }

        let restored = Controller()
        restored.restoreBrain(
            defaults: defaults,
            compatibleStore: forbiddenCompatibleStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(restored.compatibleBrain?.model == "qwen3:8b")
        #expect(restored.compatibleBrain?.endpoint.baseURL.absoluteString == "http://127.0.0.1:11434/v1")
        #expect(restored.brain == nil)
        #expect(!restored.cloudVision)
        #expect(!restored.realtimeEnabled)
        #expect(!restored.realtimeHub.isRealtimeReady)
        #expect(restored.providerLabel == "qwen3:8b")
        #expect(restored.realtimeHub.readyModelLabel == "qwen3:8b")
        #expect(restored.status.contains("qwen3:8b"))

        // Corrupted compatible address must NEVER fall back to cloud or realtime.
        defaults.set("http://example.org/v1", forKey: CompatibleSettings.addressPreference)
        let badAddress = Controller()
        badAddress.restoreBrain(
            defaults: defaults,
            compatibleStore: forbiddenCompatibleStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(badAddress.compatibleBrain == nil)
        #expect(badAddress.brain == nil)
        #expect(!badAddress.cloudVision)
        #expect(!badAddress.realtimeEnabled)
        #expect(badAddress.providerLabel == "本地模式")
        #expect(badAddress.status.contains("无效"))

        // Missing compatible model name must also stay off cloud.
        defaults.set("http://127.0.0.1:11434/v1", forKey: CompatibleSettings.addressPreference)
        defaults.set("   ", forKey: CompatibleSettings.modelPreference)
        let missingModel = Controller()
        missingModel.restoreBrain(
            defaults: defaults,
            compatibleStore: forbiddenCompatibleStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(missingModel.compatibleBrain == nil)
        #expect(missingModel.brain == nil)
        #expect(!missingModel.cloudVision)
        #expect(!missingModel.realtimeEnabled)

        // When compatible mode is disabled, legacy cloud restore works using injected credentials (never live Keychain).
        CompatibleSettings.disable(in: defaults)
        defaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)
        var queriedCloudModels = [CloudModel]()
        let stubCloudKeyLoader: (CloudModel) -> String? = { model in
            queriedCloudModels.append(model)
            return "sk-test-fixture"
        }
        let legacy = Controller()
        legacy.restoreBrain(
            defaults: defaults,
            compatibleStore: forbiddenCompatibleStore,
            cloudKeyLoader: stubCloudKeyLoader
        )
        #expect(legacy.compatibleBrain == nil)
        #expect(legacy.brain?.model == .astra)
        #expect(legacy.cloudVision)
        #expect(!legacy.realtimeEnabled)
        #expect(legacy.providerLabel.contains(CloudModel.astra.label))
        #expect(queriedCloudModels == [.astra])

        // Re-enabling realtime in legacy mode also uses the injected cloud key loader without live Keychain.
        defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
        queriedCloudModels.removeAll()
        let legacyRealtime = Controller()
        legacyRealtime.restoreBrain(
            defaults: defaults,
            compatibleStore: forbiddenCompatibleStore,
            cloudKeyLoader: stubCloudKeyLoader
        )
        #expect(legacyRealtime.compatibleBrain == nil)
        #expect(legacyRealtime.brain?.model == .astra)
        #expect(legacyRealtime.realtimeEnabled)
        #expect(queriedCloudModels.contains(.astra))
        #expect(queriedCloudModels.contains(.luna))
    }

    @Test @MainActor func switchingClearsContextDisablesRealtimeAndRestoresLegacyPaths() async throws {
        var mediaCalls = [ToolCall]()
        let controller = Controller { call, _ in
            mediaCalls.append(call)
            return "已执行媒体操作"
        }

        // Start in cloud + vision + realtime mode and build conversation context.
        let cloudReply = try JSONEncoder().encode(Plan(reply: "云端已收到", steps: []))
        let cloudArgs = String(decoding: cloudReply, as: UTF8.self)
        let cloudEnvelope = try JSONSerialization.data(withJSONObject: [
            "status": "completed",
            "output": [["type": "function_call", "status": "completed", "name": "home_plan", "arguments": cloudArgs]]
        ] as JSONDict)
        controller.configure(CloudBrain(model: .luna, key: "fixture") { _ in (cloudEnvelope, 200) }, vision: true)
        controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")
        #expect(controller.cloudVision)
        #expect(controller.realtimeEnabled)
        _ = await controller.handle(text: "云端第一轮")

        // Switch to Compatible A: clears old cloud context, disables cloud vision & realtime.
        let recorderA = RequestRecorder()
        let serviceA = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen:4b"
        ) { request in
            await recorderA.record(try #require(request.httpBody))
            return try chatTextResponse("兼容A回复")
        }
        controller.configureCompatible(serviceA)
        #expect(controller.brain == nil)
        #expect(controller.compatibleBrain?.model == "qwen:4b")
        #expect(!controller.cloudVision)
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)
        #expect(controller.providerLabel == "qwen:4b")
        #expect(controller.status == "已选择 qwen:4b")

        // Attempting to enable realtime while compatible is active must keep realtime disabled.
        controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)

        // First turn on Compatible A must not inherit cloud history.
        let replyA1 = await controller.handle(text: "你好")
        #expect(replyA1.answer == "兼容A回复")
        #expect(replyA1.provider == "qwen:4b")
        let firstReqA = try decodeJSON(try #require(await recorderA.last()))
        let firstUserA = try #require(((firstReqA["messages"] as? [JSONDict])?.last)?["content"] as? String)
        #expect(!firstUserA.contains("云端第一轮"))

        // Second turn on Compatible A keeps recent conversation memory.
        let replyA2 = await controller.handle(.text("继续说说"))
        #expect(replyA2.provider == "qwen:4b")
        let secondReqA = try decodeJSON(try #require(await recorderA.last()))
        let secondUserA = try #require(((secondReqA["messages"] as? [JSONDict])?.last)?["content"] as? String)
        #expect(secondUserA.contains("你好") && secondUserA.contains("兼容A回复"))

        // Switch Compatible A -> Compatible B clears context and updates displayed model name.
        let recorderB = RequestRecorder()
        let serviceB = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://localhost:8080/v1"),
            model: "deepseek-r1:8b"
        ) { request in
            await recorderB.record(try #require(request.httpBody))
            return try chatTextResponse("兼容B回复")
        }
        controller.configureCompatible(serviceB)
        #expect(controller.compatibleBrain?.model == "deepseek-r1:8b")
        #expect(controller.providerLabel == "deepseek-r1:8b")
        let replyB = await controller.handle(text: "新话题")
        #expect(replyB.answer == "兼容B回复")
        #expect(replyB.provider == "deepseek-r1:8b")
        let reqB = try decodeJSON(try #require(await recorderB.last()))
        let userB = try #require(((reqB["messages"] as? [JSONDict])?.last)?["content"] as? String)
        #expect(!userB.contains("兼容A回复"))

        // Switch back to Cloud via legacy configure clears compatible in-memory state.
        controller.configure(CloudBrain(model: .luna, key: "fixture") { _ in (cloudEnvelope, 200) }, vision: false)
        #expect(controller.compatibleBrain == nil)
        #expect(controller.brain?.model == .luna)
        #expect(controller.providerLabel == CloudModel.luna.label)

        // Switch to Local mode via legacy configure(nil) restores independent local rules.
        controller.configureCompatible(serviceA)
        controller.configure(nil, vision: false)
        #expect(controller.compatibleBrain == nil)
        #expect(controller.brain == nil)
        #expect(controller.providerLabel == "本地模式")
        let localPause = await controller.handle(text: "暂停")
        #expect(localPause.warning != true)
        #expect(localPause.provider == "本地模式")
        #expect(mediaCalls == [.init(.pause)])
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func phonePersistentTextBypassesRealtimeAndDisplaysCompatibleModel() async throws {
        let controller = Controller()
        controller.realtimeHub = RealtimeHub(
            controller: controller,
            metered: false,
            transportFactory: { ForbiddenRealtimeTransport() }
        )
        // Even if Realtime was configured first, switching to compatible disables it.
        controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")
        #expect(controller.realtimeEnabled)

        let service1 = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { _ in
            try chatTextResponse("手机文字已由兼容模型回复。")
        }
        controller.configureCompatible(service1)
        #expect(!controller.realtimeEnabled)

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        phone.onEvent = { events.append($0) }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(.ready(model: "qwen2.5:7b", realtimeEnabled: false)) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(events.contains(.ready(model: "qwen2.5:7b", realtimeEnabled: false)))

        let turnID = UUID()
        phone.sendControl(.textTurn(turnID: turnID, text: "今天晚饭吃什么"))
        for _ in 0..<100 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(30))
        }

        let doneEvent = try #require(events.first {
            if case .turnDone(let id, _) = $0 { return id == turnID }
            return false
        })
        if case .turnDone(_, let feedback) = doneEvent {
            #expect(feedback.warning != true)
            #expect(feedback.answer == "手机文字已由兼容模型回复。")
            #expect(feedback.provider == "qwen2.5:7b")
        }
        // Fallback text turn must record one clean history turn without duplicating realtime turns
        // or retaining realtime turn caches.
        #expect(controller.history.turns.count == 1)
        #expect(controller.history.turns.last?.provider == "qwen2.5:7b")
        #expect(controller.realtimeHub.turnCacheCounts == (0, 0, 0, 0))

        // Switching compatible backend notifies the connected phone with the new model name.
        let service2 = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "llama3.2:3b"
        ) { _ in
            try chatTextResponse("新模型已接管。")
        }
        controller.configureCompatible(service2)
        for _ in 0..<80 where !events.contains(.ready(model: "llama3.2:3b", realtimeEnabled: false)) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(events.contains(.ready(model: "llama3.2:3b", realtimeEnabled: false)))
    }

    @Test @MainActor func compatibleHomeStatusReadbackFollowUpAndMinimalContext() async throws {
        let ha = MockReadOnlyHA([
            "switch.left": "off",
            "switch.main": "on",
            "light.living": "on"
        ])
        let recorder = RequestRecorder()
        let controller = Controller()
        controller.desktopEnabled = true
        controller.bindings = try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=switch.kitchen
        房间开关左路=switch.left
        衣帽间主灯=switch.main
        观影模式=scene.movie
        关掉所有灯=iphone.关掉所有灯
        """)
        controller.rooms = [.bedroom: "switch.left", .dressing: "switch.main"]
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:4b"
        ) { request in
            let raw = try #require(request.httpBody)
            await recorder.record(raw)
            let body = try decodeJSON(raw)
            let userMsg = ((body["messages"] as? [JSONDict])?.last)?["content"] as? String ?? ""
            let currentLine = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            if currentLine.contains("卧室灯") {
                return try chatToolResponse(name: CompatibleBrain.statusToolName, arguments: #"{"names":["卧室灯"]}"#)
            }
            if currentLine.contains("衣帽间主灯") {
                return try chatToolResponse(name: CompatibleBrain.statusToolName, arguments: #"{"names":["衣帽间主灯"]}"#)
            }
            return try chatTextResponse("今天天气不错，适合出门走走。")
        }
        controller.configureCompatible(brain)

        // 1. Pure chat sends no tools, no home inventory, no entity IDs, and no desktop/app state.
        let chat = await controller.handle(text: "今天适合散步吗")
        #expect(chat.warning != true)
        #expect(chat.answer == "今天天气不错，适合出门走走。")
        #expect(chat.provider == "qwen3:4b")
        let chatRaw = try #require(await recorder.last())
        let chatReq = try decodeJSON(chatRaw)
        #expect(chatReq["tools"] == nil)
        let chatDump = String(decoding: chatRaw, as: UTF8.self)
        for forbidden in ["客厅灯", "厨房灯", "房间开关左路", "衣帽间主灯", "观影模式", "关掉所有灯", "light.", "switch.", "scene.", "iphone.", "目标应用"] {
            #expect(!chatDump.contains(forbidden))
        }

        // 2. Explicit room fixture status query exposes ONLY the matched alias and performs read-only GET.
        let query1 = await controller.handle(.text("卧室灯开着吗"))
        #expect(query1.warning != true)
        #expect(query1.answer == "卧室灯现在是关着的。")
        #expect(query1.provider == "qwen3:4b")
        #expect(query1.pending == nil && query1.phoneScene == nil)
        let query1Raw = try #require(await recorder.last())
        let query1Dump = String(decoding: query1Raw, as: UTF8.self)
        #expect(query1Dump.contains("卧室灯"))
        for forbidden in ["客厅灯", "厨房灯", "观影模式", "关掉所有灯", "switch.left", "light.living", "目标应用"] {
            #expect(!query1Dump.contains(forbidden))
        }

        // 3. Follow-up status question reuses HomeTargets + conversation memory.
        let query2 = await controller.handle(.conversation("那小房间呢？"))
        #expect(query2.warning != true)
        #expect(query2.answer == "衣帽间主灯开着呢。")
        #expect(query2.provider == "qwen3:4b")
        let query2Raw = try #require(await recorder.last())
        let query2Dump = String(decoding: query2Raw, as: UTF8.self)
        #expect(query2Dump.contains("衣帽间主灯"))
        #expect(query2Dump.contains("已查询房间开关左路"))
        #expect(!query2Dump.contains("已关") && !query2Dump.contains("switch."))

        #expect(await ha.gets == ["/api/states/switch.left", "/api/states/switch.main"])
        #expect(await ha.posts.isEmpty)

        // 4. Unambiguous veto avoids network completely and clears context.
        let callsBeforeVeto = await recorder.count()
        let veto = await controller.handle(text: "先别暂停")
        #expect(veto.warning != true)
        #expect(veto.answer?.contains("保持不变") == true)
        #expect(await recorder.count() == callsBeforeVeto)
    }

    @Test @MainActor func readOnlyBoundaryRejectsIllegalCallsAndPreservesShortcutRule() async throws {
        let ha = MockReadOnlyHA(["light.living": "off", "switch.kitchen": "on"])
        var mediaCalls = [ToolCall]()
        let controller = Controller { call, _ in
            mediaCalls.append(call)
            return "已执行受限媒体键"
        }
        controller.desktopEnabled = true
        controller.automatic = true
        controller.bindings = try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=switch.kitchen
        观影模式=scene.movie
        关掉所有灯=iphone.关掉所有灯
        """)
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        let illegalCases: [(String, String, String)] = [
            ("打开客厅灯", "home_on", #"{"names":["客厅灯"]}"#),
            ("关闭客厅灯", "home_off", #"{"names":["客厅灯"]}"#),
            ("客厅灯开着吗", CompatibleBrain.statusToolName, #"{"names":["厨房灯"]}"#),
            ("观影模式", "home_scene", #"{"names":["观影模式"]}"#),
            ("关掉所有灯", CompatibleBrain.statusToolName, #"{"names":["关掉所有灯"]}"#),
            ("帮我暂停电影", "pause", #"{}"#),
            ("打开计算器", "open_app", #"{"app":"计算器"}"#)
        ]

        for (sentence, toolName, args) in illegalCases {
            let brain = try CompatibleBrain(
                endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
                model: "qwen-illegal"
            ) { _ in
                try chatToolResponse(name: toolName, arguments: args)
            }
            controller.configureCompatible(brain)
            let result = await controller.handle(.text(sentence))
            #expect(result.warning == true, "非法调用 \(toolName) 必须被拒绝")
            #expect(result.pending == nil)
            #expect(result.phoneScene == nil)
            #expect(result.provider == "qwen-illegal")
        }

        #expect(await ha.posts.isEmpty)
        #expect(await ha.gets.isEmpty)
        #expect(mediaCalls.isEmpty)

        // Dictation in compatible mode must NOT trigger desktop preview even when desktop & automatic are on.
        let dictationBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen-chat"
        ) { _ in
            try chatTextResponse("当前仅支持文字对话，不能打开桌面应用。")
        }
        controller.configureCompatible(dictationBrain)
        var previewSeen = false
        let (stream, input) = Remote.Voice.makeStream()
        input.yield(Data("帮我打开计算器".utf8))
        input.finish()
        let dictated = await controller.handle(.dictation(UUID()), progress: { update in
            if update.activity == .preview || update.activity == .searchReady {
                previewSeen = true
            }
        }, input: stream)
        #expect(!previewSeen)
        #expect(controller.target == nil)
        #expect(dictated.provider == "qwen-chat")
        #expect(dictated.warning != true)

        // Restricted shortcut entry stays independent and uses local Command.parse without calling compatibleBrain.
        let forbiddenShortcutBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen-no-shortcut"
        ) { _ in
            Issue.record("受限快捷指令入口不得调用兼容模型")
            return try chatTextResponse("不应调用")
        }
        controller.configureCompatible(forbiddenShortcutBrain)
        let playReply = await controller.shortcutCommand("播放")
        #expect(playReply.contains("已执行受限媒体键"))
        #expect(mediaCalls == [.init(.play)])
        let blockedShortcut = await controller.shortcutCommand("打开客厅灯")
        #expect(blockedShortcut.contains("保持不变"))
        #expect(mediaCalls == [.init(.play)])
        #expect(await ha.posts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func realtimeTextFallbackRemovesFailedTurnCacheAndConsoleCopyFitsCompatibleMode() async throws {
        final class FailingRealtimeTransport: RealtimeTransport, @unchecked Sendable {
            func connect(request: URLRequest) async throws {
                throw Problem.message("模拟实时连接失败")
            }
            func send(text: String) async throws {}
            func receive() async throws -> String { throw CancellationError() }
            func close() {}
        }

        let controller = Controller()
        controller.realtimeHub = RealtimeHub(
            controller: controller,
            metered: false,
            transportFactory: { FailingRealtimeTransport() }
        )
        let fallbackReply = try JSONEncoder().encode(Plan(reply: "已由兜底文字路径回复。", steps: []))
        let fallbackArgs = String(decoding: fallbackReply, as: UTF8.self)
        let fallbackEnvelope = try JSONSerialization.data(withJSONObject: [
            "status": "completed",
            "output": [["type": "function_call", "status": "completed", "name": "home_plan", "arguments": fallbackArgs]]
        ] as JSONDict)
        controller.configure(CloudBrain(model: .luna, key: "fixture") { _ in (fallbackEnvelope, 200) }, vision: false)
        controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")
        #expect(controller.realtimeHub.isRealtimeReady)

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        let pair = try #require(controller.pairing)

        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        phone.onEvent = { events.append($0) }
        phone.connect(to: pair)

        for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(30))
        }

        let turnID = UUID()
        phone.sendControl(.textTurn(turnID: turnID, text: "你好"))
        for _ in 0..<100 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turnID }; return false }) {
            try await Task.sleep(for: .milliseconds(30))
        }

        let done = try #require(events.first {
            if case .turnDone(let id, _) = $0 { return id == turnID }
            return false
        })
        if case .turnDone(_, let feedback) = done {
            #expect(feedback.warning != true)
            #expect(feedback.answer == "已由兜底文字路径回复。")
        }
        // Failed realtime text send must remove its own turn cache entries after falling back.
        #expect(controller.realtimeHub.turnCacheCounts == (0, 0, 0, 0))

        // Console empty-state copy in compatible mode must avoid iPhone press-to-talk and write examples.
        let compatibleHint = ConsoleCopy.emptyHint(compatible: true)
        #expect(!compatibleHint.contains("按住说话"))
        #expect(compatibleHint.contains("文字"))
        #expect(ConsoleCopy.starterPrompts(compatible: true, hasCloud: false) == ["你好", "客厅灯开着吗", "今天适合散步吗"])
        #expect(!ConsoleCopy.inputPlaceholder(busy: false, compatible: true).contains("腾讯视频"))
        #expect(ConsoleCopy.emptyHint(compatible: false).contains("按住说话"))
        #expect(ConsoleCopy.starterPrompts(compatible: false, hasCloud: false) == ["暂停", "继续播放", "下一首"])
        #expect(ConsoleCopy.starterPrompts(compatible: false, hasCloud: true) == ["打开腾讯视频", "下一首", "查看系统音量"])
    }
}
