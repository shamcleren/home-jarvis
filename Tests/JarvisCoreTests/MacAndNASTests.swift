import Foundation
import Testing
@testable import JarvisCore
@testable import HomeJarvis

@Suite(.serialized)
struct MacAndNASTests {
    private typealias JSONObject = [String: Any]

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func chatToolResponse(name: String, arguments: String, finishReason: String = "tool_calls") throws -> (Data, Int) {
        let payload: JSONObject = [
            "id": "chatcmpl-mac-nas",
            "choices": [[
                "index": 0,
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
                        ]
                    ]]
                ]
            ]]
        ]
        return (try JSONSerialization.data(withJSONObject: payload), 200)
    }

    // MARK: - 1. LibrarySearch: Normal Hits, Unconfigured Prompt, Security Guardrails & Limits

    @Test func librarySearchFindsMediaAndDocumentsAndPromptsNaturallyWhenUnconfigured() throws {
        let root = try makeTempDir(prefix: "nas-root")
        defer { try? FileManager.default.removeItem(at: root) }

        let moviesDir = root.appendingPathComponent("电影", isDirectory: true)
        let docsDir = root.appendingPathComponent("家庭文档", isDirectory: true)
        try FileManager.default.createDirectory(at: moviesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        try Data("fake-mkv".utf8).write(to: moviesDir.appendingPathComponent("流浪地球2.mkv"))
        try Data("fake-mp4".utf8).write(to: moviesDir.appendingPathComponent("星际穿越.mp4"))
        try Data("# 物业与维修记录\n燃气表在阳台左侧，物业电话 8800-1234。\n".utf8)
            .write(to: docsDir.appendingPathComponent("物业手册.md"))

        let engine = LibrarySearchEngine()

        // Unconfigured roots -> natural Mandarin hint
        let unconfigured = engine.search(query: "流浪地球", roots: [])
        #expect(unconfigured == .notConfigured)
        #expect(unconfigured.spokenSummary.contains("还没在设置里添加"))

        // Non-existent root -> unavailable hint
        let unavailable = engine.search(query: "流浪地球", roots: [root.appendingPathComponent("does-not-exist").path])
        #expect(unavailable == .rootsUnavailable)

        // Media match
        let mediaOutcome = engine.search(query: "流浪地球", roots: [root.path], category: .media)
        #expect(mediaOutcome.hits.count == 1)
        #expect(mediaOutcome.hits[0].fileName == "流浪地球2.mkv")
        #expect(mediaOutcome.hits[0].category == .media)
        #expect(mediaOutcome.hits[0].relativePath == "电影/流浪地球2.mkv")
        #expect(mediaOutcome.spokenSummary.contains("流浪地球2.mkv"))

        // Document content snippet match
        let docOutcome = engine.search(query: "燃气表", roots: [root.path], category: .document)
        #expect(docOutcome.hits.count == 1)
        #expect(docOutcome.hits[0].fileName == "物业手册.md")
        #expect(docOutcome.hits[0].category == .document)
        #expect(docOutcome.hits[0].snippet?.contains("燃气表") == true)

        // Category filter excludes wrong type
        let wrongCat = engine.search(query: "流浪地球", roots: [root.path], category: .document)
        #expect(wrongCat.hits.isEmpty)
    }

    @Test func librarySearchHardBlocksPathTraversalSymlinkEscapeAndSecretFiles() throws {
        let root = try makeTempDir(prefix: "nas-sec-root")
        let outside = try makeTempDir(prefix: "nas-sec-outside")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        // Safe file inside root
        try Data("家庭影院投影仪说明书".utf8).write(to: root.appendingPathComponent("投影仪说明.txt"))

        // Outside secret file + symlink inside root pointing outside
        let outsideSecret = outside.appendingPathComponent("outside_movie_note.txt")
        try Data("投影仪说明 outside leaked data".utf8).write(to: outsideSecret)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escaped_link.txt"),
            withDestinationURL: outsideSecret
        )
        // Symlink to outside directory
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escaped_dir"),
            withDestinationURL: outside
        )

        // Secret / hidden / key files inside root that MUST be hard-blocked
        let sshDir = root.appendingPathComponent(".ssh", isDirectory: true)
        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        let keychainDir = root.appendingPathComponent("Keychain", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keychainDir, withIntermediateDirectories: true)

        try Data("投影仪说明 ssh key".utf8).write(to: sshDir.appendingPathComponent("id_rsa"))
        try Data("投影仪说明 git config".utf8).write(to: gitDir.appendingPathComponent("config"))
        try Data("投影仪说明 keychain".utf8).write(to: keychainDir.appendingPathComponent("login.keychain-db"))
        try Data("投影仪说明 env".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("投影仪说明 pem".utf8).write(to: root.appendingPathComponent("server.pem"))
        try Data("投影仪说明 key".utf8).write(to: root.appendingPathComponent("tls.key"))
        try Data("投影仪说明 p12".utf8).write(to: root.appendingPathComponent("cert.p12"))
        try Data("投影仪说明 secret".utf8).write(to: root.appendingPathComponent("my_secret_notes.md"))
        try Data("投影仪说明 token".utf8).write(to: root.appendingPathComponent("api_token.txt"))
        try Data("投影仪说明 password".utf8).write(to: root.appendingPathComponent("wifi_password.txt"))
        try Data("-----BEGIN PRIVATE KEY-----\n投影仪说明\n-----END PRIVATE KEY-----\n".utf8)
            .write(to: root.appendingPathComponent("disguised.txt"))

        let engine = LibrarySearchEngine()

        // 1. Search for keyword present in all files must ONLY return the single safe file.
        let outcome = engine.search(query: "投影仪说明", roots: [root.path])
        #expect(outcome.hits.count == 1)
        #expect(outcome.hits.first?.fileName == "投影仪说明.txt")

        // 2. Direct `..` traversal in query is blocked.
        let traversalQuery = engine.search(query: "../outside_movie_note.txt", roots: [root.path])
        if case .blocked = traversalQuery {
            // ok
        } else {
            Issue.record("包含 .. 的查询词必须被硬拦截")
        }

        // 3. `validateRelativePath` blocks `..`, symlink escape, and sensitive files.
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath("../outside_movie_note.txt", under: root.path)
        }
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath("escaped_link.txt", under: root.path)
        }
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath("escaped_dir/outside_movie_note.txt", under: root.path)
        }
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath(".env", under: root.path)
        }
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath(".ssh/id_rsa", under: root.path)
        }
        #expect(throws: Problem.self) {
            _ = try LibrarySearchEngine.validateRelativePath("server.pem", under: root.path)
        }
        let validURL = try LibrarySearchEngine.validateRelativePath("投影仪说明.txt", under: root.path)
        #expect(validURL.lastPathComponent == "投影仪说明.txt")
    }

    @Test func librarySearchEnforcesDepthAndResultCapsAndUserDefaultsPersistence() throws {
        let root = try makeTempDir(prefix: "nas-limits")
        defer { try? FileManager.default.removeItem(at: root) }

        // Create 8 matching files at depth 1
        for i in 1...8 {
            try Data("test".utf8).write(to: root.appendingPathComponent("电影_\(i).mp4"))
        }
        // Create deep file beyond maxDepth = 2
        let deepDir = root.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)
        try Data("deep".utf8).write(to: deepDir.appendingPathComponent("深层档案.mp4"))

        let engine = LibrarySearchEngine(maxDepth: 2, maxResults: 3)
        let capped = engine.search(query: "电影", roots: [root.path])
        if case .matches(let hits, let truncated) = capped {
            #expect(hits.count == 3)
            #expect(truncated == true)
        } else {
            Issue.record("应当命中并截断到 maxResults")
        }

        let deepMiss = engine.search(query: "深层档案", roots: [root.path])
        #expect(deepMiss.hits.isEmpty)

        // UserDefaults persistence & mount status check (isolated suite, no global pollution)
        let suiteName = "jarvis.test.library.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(LibrarySearchSettings.loadRoots(from: defaults).isEmpty)
        let missingPath = root.appendingPathComponent("unmounted-nas").path
        LibrarySearchSettings.saveRoots([root.path, root.path, missingPath], to: defaults)
        let loaded = LibrarySearchSettings.loadRoots(from: defaults)
        #expect(loaded.count == 2)
        let statuses = LibrarySearchSettings.rootStatuses(for: loaded)
        #expect(statuses.count == 2)
        #expect(statuses[0].accessible == true)
        #expect(statuses[1].accessible == false)
    }

    // MARK: - 2. MacControl + ExecutionPolicy: Tiering, Injection Blocking & Mandatory Confirmation

    @Test func executionPolicyTiersEverydayMacActionsVsIrreversibleDangerousActions() throws {
        // Everyday read-only & whitelisted app actions allow without confirmation across all entries in autonomous mode.
        for entry in [ExecutionEntry.compatible, .standard, .realtime] {
            let statusDecision = ExecutionPolicy.evaluate(
                [ToolCall(.macSystemStatus)],
                entry: entry,
                bindings: [],
                confirmationMode: .autonomous
            )
            #expect(statusDecision == .allow(risk: .readOnly, resolvedHome: []))

            let openDecision = ExecutionPolicy.evaluate(
                [ToolCall(.macOpenApp, text: "Infuse")],
                entry: entry,
                bindings: [],
                confirmationMode: .autonomous
            )
            #expect(openDecision == .allow(risk: .lowRisk, resolvedHome: []))

            let searchDecision = ExecutionPolicy.evaluate(
                [ToolCall(.librarySearch, text: "流浪地球")],
                entry: entry,
                bindings: [],
                confirmationMode: .autonomous
            )
            #expect(searchDecision == .allow(risk: .readOnly, resolvedHome: []))
        }

        // Dangerous operations: ALWAYS denied in compatible mode; ALWAYS require confirmation in standard/realtime even in autonomous mode.
        for op in [MacDangerousOperation.shutdown, .restart, .sleep, .forceQuit, .deleteFile] {
            let compatDecision = ExecutionPolicy.evaluate(
                [ToolCall(.macDangerousAction, text: op.rawValue)],
                entry: .compatible,
                bindings: [],
                confirmationMode: .autonomous
            )
            if case .deny = compatDecision {
                // ok
            } else {
                Issue.record("兼容模式必须禁止高危操作 \(op.rawValue)")
            }

            for entry in [ExecutionEntry.standard, .realtime] {
                let decision = ExecutionPolicy.evaluate(
                    [ToolCall(.macDangerousAction, text: op.rawValue, scope: "重要文件")],
                    entry: entry,
                    bindings: [],
                    confirmationMode: .autonomous
                )
                if case .requireConfirmation(let risk, let prompt, _) = decision {
                    #expect(risk == .irreversibleOrSensitive)
                    #expect(risk.requiresConfirmation)
                    #expect(prompt.contains("确认"))
                } else {
                    Issue.record("\(entry) 在 autonomous 模式下高危动作 \(op.rawValue) 也必须二次确认")
                }
            }
        }

        // Injection / illegal / admin app names are safely rejected.
        let dangerousAppNames = [
            "Safari; rm -rf /",
            "Infuse && open /Applications/Terminal.app",
            "$(whoami)",
            "`id`",
            "../Terminal",
            "-a Finder",
            "Safari\nreboot",
            "Terminal",
            "终端",
            "钥匙串"
        ]
        for badName in dangerousAppNames {
            #expect(throws: Problem.self) {
                _ = try MacAppCatalog.resolve(badName)
            }
            let decision = ExecutionPolicy.evaluate(
                [ToolCall(.macOpenApp, text: badName)],
                entry: .compatible,
                bindings: [],
                confirmationMode: .autonomous
            )
            if case .deny = decision {
                // ok
            } else {
                Issue.record("非法或敏感应用名 \(badName) 必须被拒绝")
            }
        }
    }

    @Test @MainActor func dangerousMacActionRequiresConfirmationAndCancelCausesZeroExecution() async throws {
        var executedOps = [MacDangerousOperation]()
        let controller = Controller(
            hub: nil,
            dangerousMacHandler: { op, _ in
                executedOps.append(op)
                return "已模拟执行\(op.label)"
            }
        )
        controller.confirmationMode = .autonomous

        let cloud = CloudBrain(model: .luna, key: "test-key") { _ in
            let args: JSONObject = [
                "reply": "重启 Mac mini 前需要你确认。",
                "steps": [["action": "macDangerousAction", "value": 0, "text": "restart"]]
            ]
            let argsData = try JSONSerialization.data(withJSONObject: args)
            let body: JSONObject = [
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "name": "home_plan",
                    "status": "completed",
                    "arguments": String(decoding: argsData, as: UTF8.self)
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: body), 200)
        }
        controller.configure(cloud, vision: false)

        // Step 1: Request restart -> must pause for confirmation even in autonomous mode (0 executions).
        let askFeedback = await controller.handle(text: "帮我重启一下 Mac mini")
        #expect(askFeedback.message.contains("确认"))
        #expect(controller.pending != nil)
        #expect(executedOps.isEmpty)

        // Step 2: Cancel by voice -> 0 executions, pending cleared.
        let cancelFeedback = await controller.handle(text: "算了")
        #expect(cancelFeedback.message.contains("取消"))
        #expect(controller.pending == nil)
        #expect(executedOps.isEmpty)

        // Step 3: Request again and confirm -> executes exactly once.
        _ = await controller.handle(text: "帮我重启一下 Mac mini")
        #expect(controller.pending != nil)
        let confirmFeedback = await controller.handle(text: "确认")
        #expect(confirmFeedback.message.contains("重启"))
        #expect(controller.pending == nil)
        #expect(executedOps == [.restart])
    }

    // MARK: - 3. CompatiblePlanning + Controller + RealtimeHub End-to-End Routing & KV Cache Stability

    @Test @MainActor func compatibleModeEndToEndRoutesMacControlAndLibrarySearchWithStableKVPrefix() async throws {
        let root = try makeTempDir(prefix: "nas-compat")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("movie".utf8).write(to: root.appendingPathComponent("奥本海默.mkv"))

        var openedApps = [String]()
        let mockMac = MacControlService(
            statusProvider: { services in
                MacSystemSnapshot(
                    hostLabel: "Mac mini",
                    diskAvailableGB: 17.2,
                    diskTotalGB: 256,
                    memoryUsedGB: 9.0,
                    memoryTotalGB: 16.0,
                    frontmostApp: "Infuse",
                    llmServiceOnline: services.llmConfiguredOnline,
                    speechServicesOnline: services.speechConfiguredOnline,
                    homeAssistantConnected: services.homeAssistantConnected
                )
            },
            appOpener: { app in
                openedApps.append(app.canonicalName)
                return "已打开\(app.canonicalName)。"
            }
        )

        let controller = Controller(
            hub: nil,
            macControl: mockMac,
            librarySearchRoots: [root.path]
        )
        controller.confirmationMode = .autonomous

        actor RequestLog {
            var systemPrompts = [String]()
            var turn = 0
            func record(system: String) -> Int {
                systemPrompts.append(system)
                defer { turn += 1 }
                return turn
            }
            func allSystems() -> [String] { systemPrompts }
        }
        let log = RequestLog()

        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            maxTokens: 256
        ) { request in
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? JSONObject
            let messages = try #require(body?["messages"] as? [JSONObject])
            let system = try #require(messages.first?["content"] as? String)
            let userMsg = messages.last?["content"] as? String ?? ""
            let current = userMsg.components(separatedBy: "当前输入：\n").last ?? userMsg
            _ = await log.record(system: system)
            if current.contains("状态") {
                return try self.chatToolResponse(name: CompatibleBrain.macControlToolName, arguments: #"{"action":"system_status"}"#)
            }
            if current.contains("奥本海默") {
                return try self.chatToolResponse(name: CompatibleBrain.librarySearchToolName, arguments: #"{"query":"奥本海默","category":"media"}"#)
            }
            if current.contains("Safari") {
                return try self.chatToolResponse(name: CompatibleBrain.macControlToolName, arguments: #"{"action":"open_app","app":"Safari"}"#)
            }
            return try self.chatToolResponse(name: CompatibleBrain.macControlToolName, arguments: #"{"action":"open_app","app":"infuse"}"#)
        }
        controller.configureCompatible(brain)

        // Turn 1: System status query (read-only, no confirmation)
        let statusFeedback = await controller.handle(text: "Mac mini 现在状态怎么样")
        #expect(statusFeedback.message.contains("17 GB"))
        #expect(statusFeedback.message.contains("本地模型和语音服务都在线"))
        #expect(statusFeedback.message.contains("智能家居还没连上"))
        #expect(controller.pending == nil)

        // Healthy all-online snapshot speaks concisely as "Mac mini 运行正常"
        let healthySnapshot = MacSystemSnapshot(
            diskAvailableGB: 17.0,
            diskTotalGB: 256,
            memoryUsedGB: 8.0,
            memoryTotalGB: 16.0,
            frontmostApp: "Infuse",
            llmServiceOnline: true,
            speechServicesOnline: true,
            homeAssistantConnected: true
        )
        #expect(healthySnapshot.spokenSummary().contains("Mac mini 运行正常"))
        #expect(healthySnapshot.spokenSummary().contains("17 GB"))

        // Turn 2: Open whitelisted app hits Pre-LLM fast path (low-risk, no confirmation, 0 LLM calls)
        let openFeedback = await controller.handle(text: "打开 Infuse")
        #expect(openFeedback.message.contains("Infuse"))
        #expect(controller.lastTurnUsedFastPath)
        #expect(openedApps == ["Infuse"])
        #expect(controller.pending == nil)

        // Turn 3: Read-only NAS search hit
        let searchFeedback = await controller.handle(text: "帮我搜一下奥本海默")
        #expect(searchFeedback.message.contains("奥本海默.mkv"))
        #expect(controller.pending == nil)

        // Turn 4: Negated utterance must suppress opening app (0 side effects)
        let negatedFeedback = await controller.handle(text: "先别打开 Safari")
        #expect(negatedFeedback.message.contains("不打开"))
        #expect(openedApps == ["Infuse"])

        // KV cache prefix must be byte-for-byte identical across all 3 LLM-routed compatible turns!
        let systems = await log.allSystems()
        #expect(systems.count == 3)
        for prompt in systems.dropFirst() {
            #expect(prompt == systems[0])
        }

        // RealtimeHub tool routing uses the exact same safe MacControlService & LibrarySearchEngine (even when desktopEnabled == false).
        controller.desktopEnabled = false
        let rtStatus = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-1", name: "mac_control", arguments: #"{"action":"system_status"}"#),
            turnID: UUID()
        )
        #expect(rtStatus.contains("17 GB"))

        let rtOpen = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-2", name: "mac_control", arguments: #"{"action":"open_app","app":"iina"}"#),
            turnID: UUID()
        )
        #expect(rtOpen.contains("IINA"))
        #expect(openedApps == ["Infuse", "IINA"])

        let rtSearch = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-3", name: "library_search", arguments: #"{"query":"奥本海默"}"#),
            turnID: UUID()
        )
        #expect(rtSearch.contains("奥本海默.mkv"))
    }
}
