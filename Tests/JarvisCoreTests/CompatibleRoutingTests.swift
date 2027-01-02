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

private actor RoutingSignal {
    private var signaled = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func fire() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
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
        let forbiddenSpeechStore = LocalSpeechSettings.CredentialStore(
            load: { service in
                Issue.record("兼容模式测试不得访问语音钥匙串：\(service)")
                return nil
            },
            save: { _, service in
                Issue.record("兼容模式测试不得写入语音钥匙串：\(service)")
            },
            delete: { service in
                Issue.record("兼容模式测试不得删除语音钥匙串：\(service)")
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
            speechStore: forbiddenSpeechStore,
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
            speechStore: forbiddenSpeechStore,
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
            speechStore: forbiddenSpeechStore,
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
            speechStore: forbiddenSpeechStore,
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
            speechStore: forbiddenSpeechStore,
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

        for _ in 0..<80 where !events.contains(.ready(model: "qwen2.5:7b", realtimeEnabled: false, localVoiceEnabled: true)) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(events.contains(.ready(model: "qwen2.5:7b", realtimeEnabled: false, localVoiceEnabled: true)))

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
        for _ in 0..<80 where !events.contains(.ready(model: "llama3.2:3b", realtimeEnabled: false, localVoiceEnabled: true)) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(events.contains(.ready(model: "llama3.2:3b", realtimeEnabled: false, localVoiceEnabled: true)))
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

        // 1. Pure chat keeps the exact same KV-cache-stable tool schema (7 tools) when home bindings exist,
        //    while strictly leaking zero HA entity IDs and zero desktop/app state.
        let chat = await controller.handle(text: "今天适合散步吗")
        #expect(chat.warning != true)
        #expect(chat.answer == "今天天气不错，适合出门走走。")
        #expect(chat.provider == "qwen3:4b")
        let chatRaw = try #require(await recorder.last())
        let chatReq = try decodeJSON(chatRaw)
        let chatTools = try #require(chatReq["tools"] as? [JSONDict])
        #expect(chatTools.count == 8)
        let chatToolNames = chatTools.compactMap { ($0["function"] as? JSONDict)?["name"] as? String }
        #expect(chatToolNames == [
            CompatibleBrain.statusToolName,
            CompatibleBrain.homeControlToolName,
            CompatibleBrain.mediaToolName,
            CompatibleBrain.memoryToolName,
            CompatibleBrain.macControlToolName,
            CompatibleBrain.librarySearchToolName,
            CompatibleBrain.familyUtilityToolName,
            CompatibleBrain.assistantConfigToolName
        ])
        let chatSystem = try #require(((chatReq["messages"] as? [JSONDict])?.first)?["content"] as? String)
        let chatDump = String(decoding: chatRaw, as: UTF8.self)
        for forbidden in ["light.", "switch.", "scene.", "iphone.", "目标应用"] {
            #expect(!chatDump.contains(forbidden))
        }

        // 2. Explicit room fixture status query hits deterministic fast path (0 LLM calls) and performs read-only GET.
        let callsBeforeFast = await recorder.count()
        let query1 = await controller.handle(.text("卧室灯开着吗"))
        #expect(query1.warning != true)
        #expect(query1.answer == "卧室灯现在是关着的。")
        #expect(query1.provider == "qwen3:4b")
        #expect(query1.pending == nil && query1.phoneScene == nil)
        #expect(await recorder.count() == callsBeforeFast)

        // 3. Follow-up status question reuses HomeTargets + conversation memory via fast path.
        let query2 = await controller.handle(.conversation("那小房间呢？"))
        #expect(query2.warning != true)
        #expect(query2.answer == "衣帽间主灯开着呢。")
        #expect(query2.provider == "qwen3:4b")
        #expect(await recorder.count() == callsBeforeFast)

        // 3b. Complex read-only question falls back to LLM with byte-identical KV-cache system prefix & tools,
        //     zero leaked entity IDs, and includes recent conversation memory.
        let query3 = await controller.handle(.text("帮我确认一下卧室灯现在是什么情况"))
        #expect(query3.warning != true)
        #expect(query3.answer == "卧室灯现在是关着的。")
        let query3Raw = try #require(await recorder.last())
        let query3Req = try decodeJSON(query3Raw)
        let query3System = try #require(((query3Req["messages"] as? [JSONDict])?.first)?["content"] as? String)
        #expect(query3System == chatSystem)
        let query3User = try #require(((query3Req["messages"] as? [JSONDict])?.last)?["content"] as? String)
        let query3Dump = String(decoding: query3Raw, as: UTF8.self)
        #expect(query3Dump.contains("卧室灯"))
        #expect(query3Dump.contains("已查询衣帽间主灯"))
        #expect(!query3User.contains("已关"))
        for forbidden in ["switch.left", "light.living", "目标应用", "switch."] {
            #expect(!query3Dump.contains(forbidden))
        }

        let entityGets = await ha.gets.filter { $0 != "/api/states" }
        #expect(entityGets == ["/api/states/switch.left", "/api/states/switch.main", "/api/states/switch.left"])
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
        var openedApps = [String]()
        let mockMacControl = MacControlService(
            statusProvider: { _ in
                MacSystemSnapshot(diskAvailableGB: 100, diskTotalGB: 256, memoryUsedGB: 6, memoryTotalGB: 16)
            },
            appOpener: { app in
                openedApps.append(app.canonicalName)
                return "已打开\(app.canonicalName)。"
            }
        )
        let controller = Controller(
            hub: nil,
            media: { call, _ in
                mediaCalls.append(call)
                return "已执行受限媒体键"
            },
            macControl: mockMacControl
        )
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
            ("如果太暗就打开客厅灯", "home_on", #"{"names":["客厅灯"]}"#),
            ("天亮了再关闭客厅灯", "home_off", #"{"names":["客厅灯"]}"#),
            ("帮我确认一下客厅灯现在是什么情况", CompatibleBrain.statusToolName, #"{"names":["厨房灯"]}"#),
            ("观影模式", "home_scene", #"{"names":["观影模式"]}"#),
            ("关掉所有灯", CompatibleBrain.statusToolName, #"{"names":["关掉所有灯"]}"#),
            ("先别关，帮我暂停电影", "pause", #"{}"#),
            ("打开终端", "open_app", #"{"app":"终端"}"#)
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
        #expect(await ha.gets.filter { $0 != "/api/states" }.isEmpty)
        #expect(mediaCalls.isEmpty)
        #expect(openedApps.isEmpty)

        // Dictation in compatible mode must NOT trigger desktop preview even when desktop & automatic are on,
        // and any committed whitelisted app open must go through the injected mock MacControlService (never real NSWorkspace).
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
        #expect(openedApps == ["计算器"])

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

    @Test @MainActor func v03OfflineAcceptanceScenarioAndSafeMediaExecution() async throws {
        let ha = MockReadOnlyHA(["light.living": "on", "switch.hall": "off"])
        var mediaCalls = [ToolCall]()
        var audioCalls = [ToolCall]()
        let controller = Controller(
            media: { call, _ in
                mediaCalls.append(call)
                return "已发送全局媒体键 · 播放 / 暂停，由当前播放器响应"
            },
            audio: { call in
                audioCalls.append(call)
                return "系统音量 \(call.value)% · 未静音"
            }
        )
        controller.desktopEnabled = true
        controller.automatic = true
        controller.bindings = try HomeBinding.parse("""
        客厅灯=light.living
        过道灯=switch.hall
        观影模式=scene.movie
        关掉所有灯=iphone.关掉所有灯
        """)
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { request in
            let body = try decodeJSON(try #require(request.httpBody))
            let userMsg = ((body["messages"] as? [JSONDict])?.last)?["content"] as? String ?? ""
            let currentLine = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            if currentLine.contains("客厅灯开着吗") {
                return try chatToolResponse(name: CompatibleBrain.statusToolName, arguments: #"{"names":["客厅灯"]}"#)
            }
            if currentLine.contains("暂停电影") {
                return try chatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
            }
            if currentLine.contains("音量调到四十") {
                return try chatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"set_volume","value":40}"#)
            }
            return try chatTextResponse("当前仅支持对话、查询灯光状态和媒体控制。")
        }
        controller.configureCompatible(brain)

        // Turn 1: 「客厅灯开着吗？」 -> read-only home_status query succeeds.
        let statusReply = await controller.handle(.text("客厅灯开着吗？"))
        #expect(statusReply.warning != true)
        #expect(statusReply.answer == "客厅灯开着呢。")
        #expect(await ha.gets == ["/api/states/light.living"])
        #expect(await ha.posts.isEmpty)
        #expect(mediaCalls.isEmpty)

        // Turn 2: 「先别关，暂停电影」 -> executes ONLY .pause with 0 HA writes.
        let pauseReply1 = await controller.handle(.conversation("先别关，暂停电影"))
        #expect(pauseReply1.warning != true)
        #expect(pauseReply1.answer?.contains("已发送全局媒体键") == true)
        #expect(mediaCalls == [.init(.pause)])
        #expect(await ha.posts.isEmpty)
        #expect(await ha.gets == ["/api/states/light.living"])

        // Turn 3: 「先别关客厅灯，暂停电影」 -> HomeTargets focuses 客厅灯, yet executes ONLY .pause with 0 HA calls.
        let pauseReply2 = await controller.handle(.text("先别关客厅灯，暂停电影"))
        #expect(pauseReply2.warning != true)
        #expect(pauseReply2.answer?.contains("已发送全局媒体键") == true)
        #expect(mediaCalls == [.init(.pause), .init(.pause)])
        #expect(await ha.posts.isEmpty)
        #expect(await ha.gets == ["/api/states/light.living"])

        // Safe system audio adjustment through injected handler (never touches real host volume).
        let volumeReply = await controller.handle(.text("把音量调到四十"))
        #expect(volumeReply.warning != true)
        #expect(volumeReply.answer == "系统音量 40% · 未静音")
        #expect(audioCalls == [.init(.systemVolume, value: 40)])

        // Turning off automatic blocks low-risk media execution via pre-execution guard while read-only query still works.
        controller.automatic = false
        let blockedPause = await controller.handle(.text("先别关，暂停电影"))
        #expect(blockedPause.warning == true)
        #expect(blockedPause.message.contains("自动执行"))
        #expect(mediaCalls.count == 2)

        let stillCanQuery = await controller.handle(.text("客厅灯开着吗？"))
        #expect(stillCanQuery.warning != true)
        #expect(stillCanQuery.answer == "客厅灯开着呢。")
        #expect(await ha.posts.isEmpty)
    }

    @Test @MainActor func safetyBoundariesRejectWritesRetractionsUnknownDevicesAndHallucinatedTools() async throws {
        let ha = MockReadOnlyHA(["light.living": "on", "switch.hall": "on"])
        let recorder = RequestRecorder()
        var mediaCalls = [ToolCall]()
        var audioCalls = [ToolCall]()
        let controller = Controller(
            media: { call, _ in mediaCalls.append(call); return "不应执行媒体" },
            audio: { call in audioCalls.append(call); return "不应执行音量" }
        )
        controller.desktopEnabled = true
        controller.automatic = true
        controller.bindings = try HomeBinding.parse("""
        客厅灯=light.living
        过道灯=switch.hall
        """)
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        // 1. Safe plain-text model behavior for writes, retractions, and unknown devices -> 0 steps, 0 writes.
        let safeBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { request in
            await recorder.record(try #require(request.httpBody))
            return try chatTextResponse("当前兼容模式不支持开关灯光，未执行操作。")
        }
        controller.configureCompatible(safeBrain)

        // Conditional write phrasing falls through to LLM -> safe plain-text model performs 0 writes.
        let conditionalLiving = await controller.handle(.text("如果太暗就打开客厅灯"))
        #expect(conditionalLiving.warning != true)
        #expect(conditionalLiving.actions?.isEmpty == true)

        // Trailing retraction 「关掉过道灯，算了」 is vetoed immediately with 0 network calls!
        let callsBeforeRetraction = await recorder.count()
        let retract = await controller.handle(.text("关掉过道灯，算了"))
        #expect(retract.warning != true)
        #expect(retract.answer?.contains("保持不变") == true)
        #expect(retract.actions?.isEmpty == true)
        #expect(await recorder.count() == callsBeforeRetraction)

        // Unknown device 「打开地下室的灯」 is rejected immediately on Pre-LLM fast path with 0 HA writes!
        let unknownFast = await controller.handle(.text("打开地下室的灯"))
        #expect(unknownFast.warning == true)
        #expect(unknownFast.actions?.isEmpty == true)

        // Ambiguous phrasing referencing an unbound device reaches LLM and only exposes bound whitelist (never 「地下室的灯」).
        let unknownDevice = await controller.handle(.text("如果可以的话帮我看看地下室的灯怎么开"))
        #expect(unknownDevice.warning != true)
        #expect(unknownDevice.actions?.isEmpty == true)
        let unknownRaw = try #require(await recorder.last())
        let unknownReq = try decodeJSON(unknownRaw)
        let unknownTools = try #require(unknownReq["tools"] as? [JSONDict])
        let hcFn = try #require(unknownTools.compactMap { $0["function"] as? JSONDict }.first {
            ($0["name"] as? String) == CompatibleBrain.homeControlToolName
        })
        let unknownSystem = try #require(((unknownReq["messages"] as? [JSONDict])?.first)?["content"] as? String)
        #expect(unknownSystem.contains("客厅灯"))
        #expect(unknownSystem.contains("过道灯"))
        #expect(!unknownSystem.contains("地下室的灯"))
        let hcProps = try #require((hcFn["parameters"] as? JSONDict)?["properties"] as? JSONDict)
        #expect((hcProps["target"] as? JSONDict)?["enum"] == nil)

        // 2. Model hallucinating forbidden tools or unbound device targets -> rejected with 0 actions.
        let hallucinations: [(String, String, String)] = [
            ("如果太暗就打开客厅灯", "home_on", #"{"names":["客厅灯"]}"#),
            ("如果太暗就打开客厅灯", "control_home", #"{"device":"客厅灯","action":"turn_on"}"#),
            ("打开终端", "open_app", #"{"app":"终端"}"#),
            ("如果可以就查一下地下室的灯", CompatibleBrain.statusToolName, #"{"names":["地下室的灯"]}"#),
            ("如果可以就打开地下室的灯", CompatibleBrain.homeControlToolName, #"{"action":"turn_on","target":"地下室的灯"}"#)
        ]
        for (sentence, toolName, args) in hallucinations {
            let badBrain = try CompatibleBrain(
                endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
                model: "qwen-hallucinate"
            ) { _ in
                try chatToolResponse(name: toolName, arguments: args)
            }
            controller.configureCompatible(badBrain)
            let reply = await controller.handle(.text(sentence))
            #expect(reply.warning == true, "模型幻觉工具 \(toolName) 必须被拒绝")
            #expect(reply.actions?.isEmpty == true)
            #expect(reply.pending == nil)
        }

        #expect(await ha.posts.isEmpty)
        #expect(await ha.gets.filter { $0 != "/api/states" }.isEmpty)
        #expect(mediaCalls.isEmpty)
        #expect(audioCalls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func cancelledTurnRightBeforeMediaExecutionFiresZeroMediaActions() async throws {
        // Case A: Interrupted via controller.interrupt() right before compatible media response returns.
        var mediaCalls = [ToolCall]()
        var audioCalls = [ToolCall]()
        let controller = Controller(
            media: { call, _ in mediaCalls.append(call); return "已暂停" },
            audio: { call in audioCalls.append(call); return "已调音量" }
        )
        controller.automatic = true

        let requestEntered = RoutingSignal()
        let releaseResponse = RoutingSignal()
        let slowBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { _ in
            await requestEntered.fire()
            await releaseResponse.wait()
            // Even if transport ignores cancellation and returns a valid media_control pause,
            // pre-execution guard must block execution because generation changed / task cancelled.
            return try chatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
        }
        controller.configureCompatible(slowBrain)

        let turnTask = Task { @MainActor in
            await controller.handle(.text("先别关，暂停电影"))
        }
        await requestEntered.wait()
        controller.interrupt()
        await releaseResponse.fire()
        let interruptResult = await turnTask.value
        #expect(interruptResult.warning == true)
        #expect(mediaCalls.isEmpty)
        #expect(audioCalls.isEmpty)

        // Case B: Outer task cancelled mid-flight right before system audio execution.
        let entered2 = RoutingSignal()
        let release2 = RoutingSignal()
        let audioBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { _ in
            await entered2.fire()
            await release2.wait()
            return try chatToolResponse(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"mute"}"#)
        }
        controller.configureCompatible(audioBrain)

        let cancelTask = Task { @MainActor in
            await controller.handle(.text("先别动灯光，帮我静音"))
        }
        await entered2.wait()
        cancelTask.cancel()
        await release2.fire()
        _ = await cancelTask.value
        #expect(mediaCalls.isEmpty)
        #expect(audioCalls.isEmpty)
    }

    @Test @MainActor func unreachableLocalModelFallsBackOnlyToSafeMediaRulesAndNeverCloud() async throws {
        let ha = MockReadOnlyHA(["light.living": "on"])
        var mediaCalls = [ToolCall]()
        let controller = Controller { call, _ in
            mediaCalls.append(call)
            return "已发送全局媒体键 · \(call.action.rawValue)"
        }
        controller.automatic = true
        controller.bindings = try HomeBinding.parse("客厅灯=light.living")
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        // Simulate local Ollama/llama.cpp server exited (connection refused).
        let offlineBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { _ in
            throw URLError(.cannotConnectToHost)
        }
        controller.configureCompatible(offlineBrain)
        #expect(controller.brain == nil)
        #expect(!controller.realtimeEnabled)

        // 1. Standalone deterministic media & read-only queries work via fast path even while local LLM is offline.
        let pauseFast = await controller.handle(.text("暂停"))
        #expect(pauseFast.warning != true)
        #expect(mediaCalls == [.init(.pause)])

        let seekFast = await controller.handle(.text("快进三十秒"))
        #expect(seekFast.warning != true)
        #expect(mediaCalls == [.init(.pause), .init(.seek, value: 30)])

        let statusFast = await controller.handle(.text("客厅灯开着吗？"))
        #expect(statusFast.warning != true)
        #expect(statusFast.answer == "客厅灯开着呢。")

        // 2. Non-fast-path queries fail clearly with offline error and 0 cloud calls / 0 actions.
        for nonRule in ["先别关，暂停电影", "今天天气怎么样", "如果太暗就打开客厅灯"] {
            let result = await controller.handle(.text(nonRule))
            #expect(result.warning == true, "非快路径指令「\(nonRule)」在离线时必须报错且不执行")
            #expect(result.message.contains("离线"))
            #expect(result.message.contains("未回落云端"))
        }
        #expect(mediaCalls.count == 2)
        #expect(await ha.gets.filter { $0 != "/api/states" } == ["/api/states/light.living"])
        #expect(await ha.posts.isEmpty)
        #expect(controller.brain == nil)

        // 3. Respects automatic = false even on fast-path media commands.
        controller.automatic = false
        let blockedFallback = await controller.handle(.text("暂停"))
        #expect(blockedFallback.warning == true)
        #expect(blockedFallback.message.contains("自动执行"))
        #expect(mediaCalls.count == 2)
        controller.automatic = true

        // 4. HTTP 500 (non-connectivity error) on LLM path must NOT silently trigger rule fallback.
        let serverErrBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { _ in
            (Data("internal error".utf8), 500)
        }
        controller.configureCompatible(serverErrBrain)
        let http500 = await controller.handle(.text("先别关，暂停电影"))
        #expect(http500.warning == true)
        #expect(http500.message.contains("500"))
        #expect(mediaCalls.count == 2)

        // 5. CancellationError must NEVER trigger rule fallback.
        let enteredCancel = RoutingSignal()
        let releaseCancel = RoutingSignal()
        let cancelBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b"
        ) { _ in
            await enteredCancel.fire()
            await releaseCancel.wait()
            throw URLError(.cancelled)
        }
        controller.configureCompatible(cancelBrain)
        let cancelTask = Task { @MainActor in
            await controller.handle(.text("先别关，暂停电影"))
        }
        await enteredCancel.wait()
        controller.interrupt()
        await releaseCancel.fire()
        let cancelledReply = await cancelTask.value
        #expect(cancelledReply.warning == true)
        #expect(mediaCalls.count == 2)
    }
}
