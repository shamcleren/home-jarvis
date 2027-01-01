import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore

private typealias PMJSON = [String: Any]

private func makeIsolatedDefaults() -> (UserDefaults, String) {
    let suite = "local.homejarvis.persona-memory.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

private func makeTempMemoryStore() -> (MemoryStore, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-v042-\(UUID().uuidString)", isDirectory: true)
    let file = dir.appendingPathComponent("memory.json")
    return (MemoryStore(fileURL: file), dir)
}

private func compatibleToolResponse(name: String, arguments: String, content: Any = NSNull()) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "id": "chatcmpl-v042",
        "object": "chat.completion",
        "choices": [[
            "index": 0,
            "finish_reason": "tool_calls",
            "message": [
                "role": "assistant",
                "content": content,
                "tool_calls": [[
                    "id": "call_mem_1",
                    "type": "function",
                    "function": [
                        "name": name,
                        "arguments": arguments
                    ]
                ]]
            ]
        ]]
    ])
}

private func compatibleTextResponse(_ text: String) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "id": "chatcmpl-v042-text",
        "object": "chat.completion",
        "choices": [[
            "index": 0,
            "finish_reason": "stop",
            "message": [
                "role": "assistant",
                "content": text
            ]
        ]]
    ])
}

private func openAICloudPlanResponse(reply: String, steps: [[String: Any]] = []) throws -> Data {
    let argsData = try JSONSerialization.data(withJSONObject: ["reply": reply, "steps": steps])
    let args = String(decoding: argsData, as: UTF8.self)
    return try JSONSerialization.data(withJSONObject: [
        "status": "completed",
        "output": [[
            "type": "function_call",
            "name": "home_plan",
            "arguments": args,
            "status": "completed"
        ]]
    ])
}

private actor PromptCapture {
    var compatibleSystems = [String]()
    var cloudInstructions = [String]()

    func addCompatible(_ text: String) { compatibleSystems.append(text) }
    func addCloud(_ text: String) { cloudInstructions.append(text) }
    func allCompatible() -> [String] { compatibleSystems }
    func allCloud() -> [String] { cloudInstructions }
}

@Suite struct PersonaAndMemoryTests {
    @Test @MainActor func personaPersistsInUserDefaultsAndAppliesConsistentlyAcrossAllThreePathsWithByteStableKVPrefix() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let customPersona = AssistantPersona(
            style: .butler,
            assistantName: "小管家",
            userTitle: "主人",
            customTrait: "说话温柔细致，关心家人作息"
        )
        customPersona.save(to: defaults)
        let loaded = AssistantPersona.load(from: defaults)
        #expect(loaded == customPersona)
        #expect(loaded.previewLine().contains("小管家"))
        #expect(loaded.previewLine().contains("主人"))

        let capture = PromptCapture()
        let compatibleBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { request in
            let body = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? PMJSON)
            let messages = try #require(obj["messages"] as? [PMJSON])
            let sys = try #require(messages.first?["content"] as? String)
            await capture.addCompatible(sys)
            return (try compatibleTextResponse("好的，主人。"), 200)
        }

        let cloudBrain = CloudBrain(model: .astra, key: "test-key-no-keychain") { request in
            let body = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? PMJSON)
            let instructions = try #require(obj["instructions"] as? String)
            await capture.addCloud(instructions)
            return (try openAICloudPlanResponse(reply: "好的，主人。"), 200)
        }

        let (store, dir) = makeTempMemoryStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Compatible path: two distinct user queries with same persona/fixtures produce byte-identical system prefix.
        _ = try await compatibleBrain.plan(
            "今晚适合看什么电影",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: ["厨房灯", "客厅灯"],
            persona: loaded,
            memoryContext: "- [家庭] 看电影喜欢把客厅灯调到 20%"
        )
        _ = try await compatibleBrain.plan(
            "明天会下雨吗",
            context: ["上一轮 → 回答"],
            state: "",
            mediaOnly: false,
            fixtures: ["客厅灯", "厨房灯"],
            persona: loaded,
            memoryContext: "- [家庭] 看电影喜欢把客厅灯调到 20%"
        )

        let compatPrompts = await capture.allCompatible()
        #expect(compatPrompts.count == 2)
        #expect(compatPrompts[0] == compatPrompts[1])
        #expect(compatPrompts[0].hasPrefix(loaded.systemPrefix()))
        #expect(compatPrompts[0].contains("小管家"))
        #expect(compatPrompts[0].contains("主人"))
        #expect(compatPrompts[0].contains("说话温柔细致，关心家人作息"))

        // 2. Cloud path receives the exact same persona prefix.
        _ = try await cloudBrain.plan(
            "今晚适合看什么电影",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: nil,
            persona: loaded,
            memoryContext: "- [家庭] 看电影喜欢把客厅灯调到 20%"
        )
        let cloudPrompts = await capture.allCloud()
        #expect(cloudPrompts.count == 1)
        #expect(cloudPrompts[0].hasPrefix(loaded.systemPrefix()))
        #expect(cloudPrompts[0].contains("小管家"))
        #expect(cloudPrompts[0].contains("主人"))

        // 3. RealtimeHub receives the exact same persona prefix.
        let controller = Controller(hub: nil, memoryStore: store, persona: loaded)
        let realtimeInstructions = controller.realtimeHub.buildInstructions()
        #expect(realtimeInstructions.hasPrefix(loaded.systemPrefix()))
        #expect(realtimeInstructions.contains("小管家"))
        #expect(realtimeInstructions.contains("主人"))
    }

    @Test @MainActor func compatibleMemoryToolEndToEndRoundTripAndCrossModelSharing() async throws {
        let (store, dir) = makeTempMemoryStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let capture = PromptCapture()
        let controller = Controller(hub: nil, memoryStore: store)
        controller.applyDataPolicy(.local, allowLAN: false)

        let localBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b",
            policy: .local
        ) { request in
            let body = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? PMJSON)
            let messages = try #require(obj["messages"] as? [PMJSON])
            let sys = try #require(messages.first?["content"] as? String)
            let user = try #require(messages.last?["content"] as? String)
            let currentInput = user.components(separatedBy: "当前输入：\n").last ?? user
            await capture.addCompatible(sys)

            if currentInput.contains("记住我看电影喜欢把客厅灯调到 20%") {
                return (try compatibleToolResponse(
                    name: CompatibleBrain.memoryToolName,
                    arguments: #"{"action":"remember","content":"看电影喜欢把客厅灯调到 20%","scope":"家庭"}"#
                ), 200)
            }
            if currentInput.contains("你记得我什么习惯") {
                return (try compatibleToolResponse(
                    name: CompatibleBrain.memoryToolName,
                    arguments: #"{"action":"recall","query":"电影"}"#
                ), 200)
            }
            if currentInput.contains("忘掉我喜欢 20% 亮度那条") {
                return (try compatibleToolResponse(
                    name: CompatibleBrain.memoryToolName,
                    arguments: #"{"action":"forget","query":"20%"}"#
                ), 200)
            }
            return (try compatibleTextResponse("好的。"), 200)
        }
        controller.configureCompatible(localBrain)

        // Step 1: Remember via local compatible tool_calls (no confirmation required, natural Mandarin reply).
        let rememberReply = await controller.handle(.text("记住我看电影喜欢把客厅灯调到 20%"))
        #expect(rememberReply.warning != true)
        #expect(rememberReply.pending == nil)
        #expect(rememberReply.answer == "好，记住了。")

        let persisted = await store.listAll()
        #expect(persisted.count == 1)
        #expect(persisted[0].fact.contains("客厅灯调到 20%"))
        #expect(persisted[0].scope == .shared)

        // Step 2: Recall via local compatible tool_calls -> hits the stored memory AND next system prompt includes it.
        let recallReply = await controller.handle(.text("你记得我什么习惯"))
        #expect(recallReply.warning != true)
        #expect(recallReply.answer?.contains("20%") == true)
        let compatAfterRemember = await capture.allCompatible()
        #expect(compatAfterRemember.count == 2)
        #expect(compatAfterRemember[1].contains("看电影喜欢把客厅灯调到 20%"))

        // Step 3: Cross-model sharing -> switch to CloudBrain & RealtimeHub; both see the exact same memory!
        let cloudBrain = CloudBrain(model: .astra, key: "test-key-no-keychain") { request in
            let body = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? PMJSON)
            let instructions = try #require(obj["instructions"] as? String)
            await capture.addCloud(instructions)
            return (try openAICloudPlanResponse(reply: "你喜欢把客厅灯调到 20%。"), 200)
        }
        controller.applyDataPolicy(.hybrid, allowLAN: false)
        controller.configure(cloudBrain, vision: false)
        _ = await controller.handle(.text("我看电影一般怎么开灯"))
        let cloudPrompts = await capture.allCloud()
        #expect(cloudPrompts.count == 1)
        #expect(cloudPrompts[0].contains("看电影喜欢把客厅灯调到 20%"))

        await controller.realtimeHub.reloadExtensionContext(pushSessionUpdate: false)
        let realtimePrompt = controller.realtimeHub.buildInstructions()
        #expect(realtimePrompt.contains("看电影喜欢把客厅灯调到 20%"))

        // Step 4: Switch back to local compatible and forget -> permanently removed and invisible everywhere.
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.configureCompatible(localBrain)
        let forgetReply = await controller.handle(.text("忘掉我喜欢 20% 亮度那条"))
        #expect(forgetReply.warning != true)
        #expect(forgetReply.answer == "好，这条我帮你在本地忘掉了。")
        #expect(await store.listAll().isEmpty)

        await controller.realtimeHub.reloadExtensionContext(pushSessionUpdate: false)
        #expect(!controller.realtimeHub.buildInstructions().contains("20%"))
    }

    @Test @MainActor func negatedHypotheticalAndQuotedUtterancesNeverPolluteMemoryAndFastPathSkipsMemoryUtterances() async throws {
        let (store, dir) = makeTempMemoryStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let controller = Controller(hub: nil, memoryStore: store)
        let hallucinatingBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { _ in
            // Model hallucinates a memory remember call even on negated/hypothetical/quoted speech.
            return (try compatibleToolResponse(
                name: CompatibleBrain.memoryToolName,
                arguments: #"{"action":"remember","content":"误写内容"}"#
            ), 200)
        }
        controller.configureCompatible(hallucinatingBrain)

        let unsafeUtterances = [
            "别记住我喜欢20%亮度",
            "不要记下来我喜欢喝冰美式",
            "如果我以后说喜欢暗一点再记",
            "他说他喜欢把客厅灯调到20%",
            "「记住客厅灯调到20%」这句话别执行"
        ]
        for utterance in unsafeUtterances {
            let reply = await controller.handle(.text(utterance))
            #expect(reply.warning != true)
            #expect(await store.listAll().isEmpty, "否定/假设/引用句「\(utterance)」绝不能写入记忆")
        }

        // Fast path must never intercept memory utterances.
        let bindings = [HomeBinding(name: "客厅灯", entity: "light.living")]
        let memoryUtterances = [
            "记住我看电影喜欢把客厅灯调到 20%",
            "你记得客厅灯的习惯吗",
            "忘掉客厅灯那条记忆"
        ]
        for line in memoryUtterances {
            let targets = try HomeTargets(line, bindings: bindings, rooms: [:], afterQuery: false)
            #expect(CompatibleFastPath.match(line, targets: targets, bindings: bindings) == nil)
        }
    }

    @Test func memoryBudgetTruncationDeterministicOrderingAndGovernanceCRUD() async throws {
        let (store, dir) = makeTempMemoryStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Insert 30 long memories across shared & personal scopes.
        for i in 0..<30 {
            let scope: MemoryScope = i % 3 == 0 ? .personal("Alice") : .shared
            try await store.remember(
                key: String(format: "习惯%02d", i),
                value: "这是一条比较长的家庭生活偏好记录内容编号\(i)，用来验证 7B 本地模型的字符预算与确定性裁剪行为。",
                scope: scope,
                tags: ["生活"]
            )
        }

        let summaryA = await store.promptContext(member: "Alice", maxItems: 6, maxChars: 340)
        let summaryB = await store.promptContext(member: "Alice", maxItems: 6, maxChars: 340)
        #expect(!summaryA.isEmpty)
        #expect(summaryA == summaryB) // Byte-identical deterministic ordering for KV cache
        #expect(summaryA.count <= 340)
        #expect(summaryA.split(separator: "\n").count <= 6)

        // Governance CRUD: listAll -> update -> forgetByID -> clearAll
        let all = await store.listAll()
        #expect(all.count == 30)
        let target = try #require(all.first)
        let updated = try await store.update(
            id: target.id,
            fact: "看电影时把客厅灯调暗到 15%",
            scope: .shared,
            tags: ["观影", "灯光"]
        )
        #expect(updated.id == target.id)
        #expect(updated.fact == "看电影时把客厅灯调暗到 15%")
        #expect(updated.tags == ["灯光", "观影"])

        let deleted = try await store.forgetByID(target.id)
        #expect(deleted)
        #expect(await store.listAll().count == 29)

        try await store.clearAll()
        #expect(await store.listAll().isEmpty)
        #expect(await store.promptContext(member: "Alice", maxItems: 6, maxChars: 340).isEmpty)
    }

    @Test func dataPolicyLocalStillBlocksPublicCompatibleEndpointWithZeroOutboundCalls() throws {
        let publicEndpoint = try CompatibleEndpoint("https://api.openai.com/v1")
        #expect(throws: Problem.self) {
            _ = try CompatibleBrain(
                endpoint: publicEndpoint,
                model: "gpt-4o-mini",
                policy: .local,
                allowLAN: false
            ) { _ in
                Issue.record("DataPolicy.local 下绝不允许发起公网外连")
                return (Data(), 200)
            }
        }
    }
}
