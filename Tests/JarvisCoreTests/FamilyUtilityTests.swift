import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore

@Suite("Family Utility & Routines (v0.4.4)")
struct FamilyUtilityTests {
    private actor FireLog {
        var entries: [(label: String, missed: Bool)] = []
        func record(_ item: FamilyTimerItem, missed: Bool) {
            entries.append((item.label, missed))
        }
        func snapshot() -> [(label: String, missed: Bool)] { entries }
    }

    private actor RequestRecorder {
        var systemPrompts: [String] = []
        func recordSystemPrompt(_ prompt: String) {
            systemPrompts.append(prompt)
        }
        func all() -> [String] { systemPrompts }
    }

    private actor CallCounter {
        var value = 0
        func increment() { value += 1 }
        func get() -> Int { value }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-family-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func chatToolResponse(name: String, arguments: String) throws -> (Data, Int) {
        let payload: [String: Any] = [
            "id": "chatcmpl-family-test",
            "object": "chat.completion",
            "choices": [[
                "index": 0,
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

    // MARK: - 1. FamilyTimerStore Tests

    @Test("Timer store supports add, list, cancel by label, persistence restore, and injectable immediate fire callback")
    func timerStoreLifecyclePersistenceAndFireCallback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("timers.json")

        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let fireLog = FireLog()

        // Sleeper that never wakes unless cancelled (simulates long timers without real sleeping).
        let store1 = FamilyTimerStore(
            fileURL: fileURL,
            now: { baseTime },
            sleeper: { _ in
                try await Task.sleep(for: .seconds(60))
            },
            onFire: { item, missed in
                await fireLog.record(item, missed: missed)
            }
        )

        let t1 = try await store1.add(label: "关火", durationSeconds: 900) // 15 min
        let t2 = try await store1.add(label: "喝水", durationSeconds: 300) // 5 min
        let t3 = try await store1.add(label: "叫起床", durationSeconds: 1800) // 30 min

        let active = await store1.activeTimers()
        #expect(active.map(\.label) == ["喝水", "关火", "叫起床"])
        let summary = await store1.formatActiveSummary()
        #expect(summary.contains("3 个提醒"))
        #expect(summary.contains("关火"))
        #expect(summary.contains("15 分钟"))

        // Cancel by label
        let cancelled = try await store1.cancel(labelOrID: "喝水")
        #expect(cancelled.count == 1)
        #expect(cancelled[0].id == t2.id)
        #expect((await store1.activeTimers()).map(\.id) == [t1.id, t3.id])

        // Simulate app restart 16 minutes later:
        // - "关火" (15 min) already expired -> triggers missed callback
        // - "叫起床" (30 min) still active -> rescheduled and fires immediately with 0-delay test sleeper
        let restartTime = baseTime.addingTimeInterval(960)
        let store2 = FamilyTimerStore(
            fileURL: fileURL,
            now: { restartTime },
            sleeper: { _ in /* instant virtual delay for unit test */ },
            onFire: { item, missed in
                await fireLog.record(item, missed: missed)
            }
        )

        let restored = try await store2.restoreAndSchedule(expiredPolicy: .notifyMissed)
        #expect(restored.expired.map(\.label) == ["关火"])
        #expect(restored.rescheduled.map(\.label) == ["叫起床"])

        // Give the instant scheduled task a brief moment to invoke onFire.
        for _ in 0..<20 {
            if (await fireLog.snapshot()).count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let firedEntries = await fireLog.snapshot()
        #expect(firedEntries.contains(where: { $0.label == "关火" && $0.missed == true }))
        #expect(firedEntries.contains(where: { $0.label == "叫起床" && $0.missed == false }))
        #expect((await store2.activeTimers()).isEmpty)
    }

    // MARK: - 2. FamilyListStore Tests

    @Test("Shopping list splits multi-item input, deduplicates, reads naturally, completes, and clears completed")
    func shoppingListAndMemosLifecycle() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("lists.json")

        let store = FamilyListStore(fileURL: fileURL)

        let add1 = try await store.addItems("牛奶、鸡蛋和纸巾", listName: nil)
        #expect(add1.listName == FamilyListStore.defaultListName)
        #expect(add1.added.map(\.title) == ["牛奶", "鸡蛋", "纸巾"])
        #expect(add1.skippedDuplicates.isEmpty)

        // Duplicate item skipped while new item added
        let add2 = try await store.addItems("牛奶, 苹果", listName: "买菜清单")
        #expect(add2.listName == FamilyListStore.defaultListName)
        #expect(add2.added.map(\.title) == ["苹果"])
        #expect(add2.skippedDuplicates == ["牛奶"])

        let spoken = await store.formatSpokenList(listName: nil)
        #expect(spoken.contains("采购清单里还有 4 项"))
        #expect(spoken.contains("牛奶"))
        #expect(spoken.contains("鸡蛋"))

        // Complete an item
        let completed = try await store.complete(itemNameOrID: "牛奶", listName: nil)
        #expect(completed.count == 1)
        #expect(completed[0].title == "牛奶")
        #expect(await store.pendingCount(listName: FamilyListStore.defaultListName) == 3)

        // Clear completed
        let cleared = try await store.clearCompleted(listName: FamilyListStore.defaultListName)
        #expect(cleared == 1)
        #expect((await store.listItems(listName: nil, includeCompleted: true)).count == 3)

        // Persistence across reload + custom list
        _ = try await store.addItems("寄快递", listName: "待办")
        let reloaded = FamilyListStore(fileURL: fileURL)
        #expect(await reloaded.pendingCount(listName: "采购清单") == 3)
        #expect(await reloaded.pendingCount(listName: "待办") == 1)
        #expect(await reloaded.pendingCount(listName: nil) == 4)
    }

    // MARK: - 3. Family Briefing + DataPolicy.local Hard Gate

    @Test("Family briefing enforces DataPolicy.local zero public calls and aggregates home, timers, and lists naturally")
    func briefingRespectsDataPolicyLocalAndAggregatesLocally() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let timerStore = FamilyTimerStore(
            fileURL: dir.appendingPathComponent("timers.json"),
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        let listStore = FamilyListStore(fileURL: dir.appendingPathComponent("lists.json"))

        _ = try await timerStore.add(label: "关火", durationSeconds: 600)
        _ = try await listStore.addItems("牛奶、鸡蛋", listName: "采购清单")
        _ = try await listStore.addItems("交水电费", listName: "待办")

        let externalCalls = CallCounter()
        let externalProvider: FamilyBriefingService.ExternalNoteProvider = {
            await externalCalls.increment()
            return ["今天晴，24度"]
        }

        let homeProvider: FamilyBriefingService.HomeSnapshotProvider = {
            (
                connected: true,
                total: 4,
                active: [
                    HomeDeviceSnapshotItem(name: "客厅灯", isOn: true, brightness: 60),
                    HomeDeviceSnapshotItem(name: "厨房灯", isOn: true, brightness: 100)
                ]
            )
        }

        // In DataPolicy.local: 0 external calls!
        let localResult = await FamilyBriefingService.buildBriefing(
            dataPolicy: .local,
            timerStore: timerStore,
            listStore: listStore,
            homeSnapshotProvider: homeProvider,
            externalProvider: externalProvider
        )
        #expect(await externalCalls.get() == 0)
        #expect(localResult.snapshot.activeDevices.count == 2)
        #expect(localResult.snapshot.activeTimers.count == 1)
        #expect(localResult.snapshot.shoppingPendingCount == 2)
        #expect(localResult.snapshot.todoPendingCount == 1)
        #expect(localResult.spoken.contains("客厅灯"))
        #expect(localResult.spoken.contains("关火"))
        #expect(localResult.spoken.contains("采购清单还有 2 项"))
        #expect(!localResult.spoken.contains("{"))
        #expect(!localResult.spoken.contains("今天晴"))

        // In DataPolicy.hybrid: optional external notes are allowed
        let hybridResult = await FamilyBriefingService.buildBriefing(
            dataPolicy: .hybrid,
            timerStore: timerStore,
            listStore: listStore,
            homeSnapshotProvider: homeProvider,
            externalProvider: externalProvider
        )
        #expect(await externalCalls.get() == 1)
        #expect(hybridResult.spoken.contains("今天晴"))
    }

    // MARK: - 4. Compound Scenes, ExecutionPolicy & Fail-Fast

    @Test("Compound scenes pass ExecutionPolicy (daily autonomous, sensitive/dangerous confirm) and enforce Fail-Fast")
    func compoundSceneExecutionPolicyAndFailFast() async throws {
        let bindings = [
            HomeBinding(name: "客厅灯", entity: "light.living"),
            HomeBinding(name: "厨房灯", entity: "light.kitchen"),
            HomeBinding(name: "大门门锁", entity: "switch.front_door_lock")
        ]

        // 4a. Everyday reversible scene ("看电影") -> allowed directly in autonomous mode
        let movieScene = FamilyScene(
            name: "看电影",
            triggers: ["看电影", "我要看电影了"],
            actions: [
                .homeBrightness(target: "客厅灯", brightness: 20),
                .homeOff(target: "厨房灯"),
                .media(action: "pause"),
                .timer(label: "休息眼睛", durationSeconds: 3600)
            ]
        )
        let evalMovie = FamilySceneRunner.evaluate(
            scene: movieScene,
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        guard case .allow(let steps, let resolvedHome) = evalMovie else {
            Issue.record("Expected everyday reversible scene to be allowed in autonomous mode, got \(evalMovie)")
            return
        }
        #expect(steps.count == 4)
        #expect(resolvedHome.count == 2)

        // 4b. Scene containing sensitive device (door lock) -> MUST require confirmation even in autonomous mode
        let sensitiveScene = FamilyScene(
            name: "离家",
            triggers: ["离家"],
            actions: [
                .homeOff(target: "客厅灯"),
                .homeOff(target: "大门门锁")
            ]
        )
        let evalSensitive = FamilySceneRunner.evaluate(
            scene: sensitiveScene,
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .requireConfirmation(let prompt, _, _) = evalSensitive {
            #expect(prompt.contains("离家"))
        } else {
            Issue.record("Expected sensitive scene to require confirmation, got \(evalSensitive)")
        }

        // 4c. Scene containing macDangerous operation -> denied in compatible, requires confirmation in standard
        let dangerousScene = FamilyScene(
            name: "彻底关机",
            triggers: ["彻底关机"],
            actions: [
                .homeOff(target: "客厅灯"),
                .macDangerous(operation: MacDangerousOperation.shutdown.rawValue)
            ]
        )
        let evalDangerCompat = FamilySceneRunner.evaluate(
            scene: dangerousScene,
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .deny = evalDangerCompat {
            // Expected
        } else {
            Issue.record("Expected dangerous scene to be denied in compatible mode")
        }

        let evalDangerStandard = FamilySceneRunner.evaluate(
            scene: dangerousScene,
            entry: .standard,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .requireConfirmation = evalDangerStandard {
            // Expected
        } else {
            Issue.record("Expected dangerous scene to require confirmation in standard mode")
        }

        // 4d. Fail-Fast: step 2 verification fails -> step 3 (media) and step 4 (timer) MUST NOT execute!
        let mediaCounter = CallCounter()
        let timerCounter = CallCounter()
        let outcome = await FamilySceneRunner.execute(
            scene: movieScene,
            steps: steps,
            resolvedHome: resolvedHome,
            executeHomeStep: { resolved in
                if resolved.device.name == "客厅灯" {
                    return HomeVerificationResult(verified: true, spokenReply: "客厅灯亮度已经调到 20% 了。", detail: "已核实 · 客厅灯亮度调到 20%")
                } else {
                    return HomeVerificationResult(verified: false, spokenReply: "厨房灯状态还没变化。", detail: "厨房灯未达到目标")
                }
            },
            executeMediaStep: { _ in
                await mediaCounter.increment()
                return "已暂停"
            },
            executeTimerStep: { label, secs in
                await timerCounter.increment()
                return FamilyTimerItem(label: label, durationSeconds: secs, createdAt: Date(), fireAt: Date())
            },
            executeMacOpenAppStep: { _ in "已打开" }
        )

        #expect(!outcome.succeeded)
        #expect(outcome.completedDetails.count == 1)
        #expect(outcome.failedDetail?.contains("厨房灯") == true)
        #expect(outcome.spokenReply.contains("后续步骤已停止"))
        #expect(await mediaCounter.get() == 0)
        #expect(await timerCounter.get() == 0)
    }

    // MARK: - 5. End-to-End Compatible Mode Routing + KV Cache Prefix Stability + Realtime

    @Test("Compatible mode family_utility end-to-end routing and byte-stable KV-cache system prefix")
    @MainActor
    func compatibleModeEndToEndRoutingAndKVStability() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let timerStore = FamilyTimerStore(
            fileURL: dir.appendingPathComponent("timers.json"),
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        let listStore = FamilyListStore(fileURL: dir.appendingPathComponent("lists.json"))
        let sceneStore = FamilySceneStore(fileURL: dir.appendingPathComponent("scenes.json"))

        // Configure a custom "看电影" scene (media + timer, no HA needed)
        _ = try await sceneStore.upsert(FamilyScene(
            name: "看电影",
            triggers: ["看电影", "我要看电影了"],
            actions: [
                .media(action: "pause"),
                .timer(label: "护眼休息", durationSeconds: 1800)
            ]
        ))

        let recorder = RequestRecorder()
        let externalCalls = CallCounter()
        let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")

        let brain = try CompatibleBrain(endpoint: endpoint, model: "qwen2.5:7b-instruct") { request in
            var messages: [[String: Any]] = []
            if let bodyData = request.httpBody,
               let root = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
               let parsedMessages = root["messages"] as? [[String: Any]] {
                messages = parsedMessages
                if let sys = parsedMessages.first?["content"] as? String {
                    await recorder.recordSystemPrompt(sys)
                }
            }
            let userText = (messages.last?["content"] as? String) ?? ""
            let currentInput = userText.components(separatedBy: "当前输入：\n").last ?? userText
            if currentInput.contains("提醒我关火") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.familyUtilityToolName,
                    arguments: #"{"action":"timer_add","label":"关火","duration_seconds":900}"#
                )
            }
            if currentInput.contains("牛奶") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.familyUtilityToolName,
                    arguments: #"{"action":"list_add","label":"牛奶、鸡蛋和纸巾","list_name":"采购清单"}"#
                )
            }
            if currentInput.contains("早安简报") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.familyUtilityToolName,
                    arguments: #"{"action":"briefing"}"#
                )
            }
            if currentInput.contains("我要看电影了") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.familyUtilityToolName,
                    arguments: #"{"action":"run_scene","label":"看电影"}"#
                )
            }
            return try self.chatToolResponse(
                name: CompatibleBrain.familyUtilityToolName,
                arguments: #"{"action":"timer_list"}"#
            )
        }

        let controller = Controller(
            hub: nil,
            media: { _, _ in "已暂停播放" },
            audio: { _ in "音量已调整" },
            memoryStore: MemoryStore(fileURL: dir.appendingPathComponent("memory.json")),
            familyTimerStore: timerStore,
            familyListStore: listStore,
            familySceneStore: sceneStore,
            familyBriefingExternalProvider: {
                await externalCalls.increment()
                return ["公网天气"]
            }
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.configureCompatible(brain)

        // 1. Add timer via compatible mode
        let r1 = await controller.handle(.text("15分钟后提醒我关火"))
        #expect(r1.warning != true)
        #expect(r1.answer?.contains("关火") == true)
        #expect((await timerStore.activeTimers()).count == 1)

        // 2. Add shopping list items via compatible mode
        let r2 = await controller.handle(.text("把牛奶、鸡蛋和纸巾加到采购清单"))
        #expect(r2.warning != true)
        #expect(r2.answer?.contains("牛奶") == true)
        #expect(await listStore.pendingCount(listName: "采购清单") == 3)

        // 3. Household briefing in DataPolicy.local (0 external calls)
        let r3 = await controller.handle(.text("播报早安简报"))
        #expect(r3.warning != true)
        #expect(await externalCalls.get() == 0)
        #expect(r3.answer?.contains("关火") == true)
        #expect(r3.answer?.contains("采购清单还有 3 项") == true)

        // 4. Compound scene via compatible mode ("我要看电影了")
        let r4 = await controller.handle(.text("我要看电影了"))
        #expect(r4.warning != true)
        #expect(r4.answer?.contains("看电影") == true)
        #expect((await timerStore.activeTimers()).count == 2)

        // 5. Verify KV-cache system prompt prefix is byte-for-byte identical across turns
        let prompts = await recorder.all()
        #expect(prompts.count == 4)
        let uniquePrompts = Set(prompts)
        #expect(uniquePrompts.count == 1)

        // 6. Verify RealtimeHub also exposes and executes `family_utility`
        let realtimeTools = controller.realtimeHub.buildTools()
        #expect(realtimeTools.contains(where: { $0.name == CompatibleBrain.familyUtilityToolName }))
        let rtOutput = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-1", name: "family_utility", arguments: #"{"action":"list_read"}"#),
            turnID: UUID()
        )
        #expect(rtOutput.contains("牛奶"))
    }
}
