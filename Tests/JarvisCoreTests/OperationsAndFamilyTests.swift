import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

// MARK: - 1. ServiceSupervisor & launchd LaunchAgent Generator Tests

@Test func launchAgentGeneratorProducesValidLoopbackPlistsWithCacheReuseAndZeroPersonalPaths() throws {
    let llm = try LaunchAgentGenerator.generateLLM(.init(
        executablePath: "/opt/local/bin/llama-server",
        modelPath: "/srv/models/qwen-7b.gguf",
        port: 11434,
        contextSize: 4096,
        cacheReuse: 256,
        logDirectory: "/tmp/homejarvis-logs"
    ))
    let whisper = try LaunchAgentGenerator.generateWhisper(.init(
        executablePath: "/opt/local/bin/whisper-server",
        modelPath: "/srv/models/ggml-whisper.bin",
        port: 8080,
        language: "zh",
        logDirectory: "/tmp/homejarvis-logs"
    ))
    let kokoro = try LaunchAgentGenerator.generateKokoro(.init(
        executablePath: "/srv/kokoro/.venv/bin/python",
        workingDirectory: "/srv/kokoro",
        port: 8880,
        logDirectory: "/tmp/homejarvis-logs"
    ))
    let app = try LaunchAgentGenerator.generateHomeJarvisApp(.init(
        executablePath: "/Applications/HomeJarvis.app/Contents/MacOS/HomeJarvis",
        arguments: ["--background"],
        keepAlive: true,
        logDirectory: "/tmp/homejarvis-logs"
    ))

    for agent in [llm, whisper, kokoro, app] {
        var format = PropertyListSerialization.PropertyListFormat.xml
        let raw = try PropertyListSerialization.propertyList(
            from: agent.xmlData,
            options: [],
            format: &format
        )
        let dict = try #require(raw as? [String: Any])
        #expect(format == .xml)
        #expect(dict["Label"] as? String == agent.label)
        #expect(dict["RunAtLoad"] as? Bool == true)
        #expect(dict["KeepAlive"] as? Bool == true)
        let xml = agent.xmlString
        #expect(!xml.contains("/Users/"))
        #expect(!xml.contains("0.0.0.0"))
    }

    // Verify llama-server args include 127.0.0.1 and --cache-reuse 256
    let llmDict = try #require(PropertyListSerialization.propertyList(from: llm.xmlData, options: [], format: nil) as? [String: Any])
    let llmArgs = try #require(llmDict["ProgramArguments"] as? [String])
    #expect(llmArgs.contains("127.0.0.1"))
    #expect(llmArgs.contains("--cache-reuse"))
    #expect(llmArgs.contains("256"))

    // Verify whisper & kokoro bind strictly to 127.0.0.1
    let whisperDict = try #require(PropertyListSerialization.propertyList(from: whisper.xmlData, options: [], format: nil) as? [String: Any])
    let whisperArgs = try #require(whisperDict["ProgramArguments"] as? [String])
    #expect(whisperArgs.contains("127.0.0.1"))
    #expect(whisperArgs.contains("8080"))

    let kokoroDict = try #require(PropertyListSerialization.propertyList(from: kokoro.xmlData, options: [], format: nil) as? [String: Any])
    let kokoroArgs = try #require(kokoroDict["ProgramArguments"] as? [String])
    let kokoroEnv = try #require(kokoroDict["EnvironmentVariables"] as? [String: String])
    #expect(kokoroArgs.contains("127.0.0.1"))
    #expect(kokoroEnv["HOST"] == "127.0.0.1")

    // Verify optional cacheReuse can be disabled
    let llmNoCache = try LaunchAgentGenerator.generateLLM(.init(
        executablePath: "/opt/local/bin/llama-server",
        modelPath: "/srv/models/qwen-7b.gguf",
        cacheReuse: nil,
        logDirectory: "/tmp/homejarvis-logs"
    ))
    #expect(!llmNoCache.xmlString.contains("--cache-reuse"))
}

@Test func serviceSupervisorDetectsHealthyAndSingleServiceFailures() async throws {
    let targets = LocalServiceTargets(
        llm: LocalServiceTarget(kind: .llm, enabled: true, probeURL: URL(string: "http://127.0.0.1:11434/v1/models")),
        asr: LocalServiceTarget(kind: .asr, enabled: true, probeURL: URL(string: "http://127.0.0.1:8080/health")),
        tts: LocalServiceTarget(kind: .tts, enabled: true, probeURL: URL(string: "http://127.0.0.1:8880/v1/models"))
    )

    // All healthy
    let healthySupervisor = ServiceSupervisor { _, _ in
        ServiceProbeResult(state: .healthy, detail: "在线（HTTP 200）", latencyMs: 12)
    }
    let allOk = await healthySupervisor.inspect(targets: targets)
    #expect(allOk.allHealthy)
    #expect(!allOk.hasIssue)
    #expect(allOk.degradedGuidance == nil)
    #expect(allOk.llm.state == .healthy)
    #expect(allOk.asr.state == .healthy)
    #expect(allOk.tts.state == .healthy)

    // Single service failure (TTS down)
    let partialSupervisor = ServiceSupervisor { kind, _ in
        if kind == .tts {
            return ServiceProbeResult(state: .down, detail: "连接被拒绝")
        }
        return ServiceProbeResult(state: .healthy, detail: "在线（HTTP 200）", latencyMs: 9)
    }
    let partial = await partialSupervisor.inspect(targets: targets)
    #expect(!partial.allHealthy)
    #expect(partial.hasIssue)
    #expect(partial.llm.state == .healthy)
    #expect(partial.asr.state == .healthy)
    #expect(partial.tts.state == .down)
    #expect(partial.tts.recoveryHint != nil)
    #expect(partial.degradedGuidance?.contains("Apple 系统语音") == true)
    #expect(partial.summaryLabel.contains("TTS"))
}

// MARK: - 2. FamilyMembers, Role Guardrails, Memory Isolation & Safe QR Payload Tests

@Test func familyMemberStorePersistsAndSafePairingPayloadExcludesCloudKeys() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-family-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("family-members.json")

    let store = FamilyMemberStore(fileURL: fileURL)
    let owner = try await store.add(name: "爸爸", role: .owner, deviceIdentifier: "iPhone-Dad", memoryScope: "家庭")
    let child = try await store.add(name: "乐乐", role: .child, deviceIdentifier: "iPhone-Kid", memoryScope: "家庭")
    _ = try await store.add(name: "访客小王", role: .guest)

    // Reload from disk with a new store instance
    let reloaded = FamilyMemberStore(fileURL: fileURL)
    let list = await reloaded.list()
    #expect(list.count == 3)
    #expect(list.first?.id == owner.id)
    #expect(await reloaded.find(deviceIdentifier: "iPhone-Kid")?.id == child.id)

    // Restricted member memory scope is always isolated to personal scope even if "家庭" was requested
    #expect(child.effectiveMemoryScope() == .personal("乐乐"))
    #expect(owner.effectiveMemoryScope() == .shared)

    // Safe QR pairing payload contains only LAN/Tailnet hub address + member info, zero cloud API keys
    let pairing = Pairing(
        host: "192.168.1.50",
        port: 54321,
        key: Data(repeating: 0xAB, count: 32),
        remoteHost: "100.64.0.12",
        memberName: child.name
    )
    let payload = FamilyPairingPayload.make(pairing: pairing, member: child)
    let json = String(data: try payload.encodedJSON(), encoding: .utf8) ?? ""
    #expect(json.contains("192.168.1.50"))
    #expect(json.contains("100.64.0.12"))
    #expect(json.contains("乐乐"))
    #expect(json.contains("\"child\""))
    #expect(!json.lowercased().contains("apikey"))
    #expect(!json.lowercased().contains("openai"))
    #expect(!json.lowercased().contains("gemini"))
    #expect(!json.contains("sk-"))
    #expect(payload.summaryLine.contains("不含云端 API Key"))
}

@Test func executionPolicyEnforcesMemberRoleGuardrails() {
    let bindings = [
        HomeBinding(name: "客厅灯", entity: "light.living"),
        HomeBinding(name: "大门门锁", entity: "switch.front_lock")
    ]

    // Owner can perform routine home write, whitelisted Mac app open, and memory forget
    let ownerHomeWrite = ExecutionPolicy.evaluate(
        [ToolCall(.homeOn, text: "客厅灯")],
        entry: .compatible,
        bindings: bindings,
        confirmationMode: .autonomous,
        memberRole: .owner
    )
    if case .allow = ownerHomeWrite {} else {
        Issue.record("Owner should be allowed to turn on living room light, got \(ownerHomeWrite)")
    }

    let ownerMacOpen = ExecutionPolicy.evaluate(
        [ToolCall(.macOpenApp, text: "Safari")],
        entry: .compatible,
        bindings: bindings,
        memberRole: .owner
    )
    if case .allow = ownerMacOpen {} else {
        Issue.record("Owner should be allowed to open whitelisted Mac app, got \(ownerMacOpen)")
    }

    // Child & Guest: allowed read-only status, media control, timers, reading lists
    for role in [FamilyRole.child, FamilyRole.guest] {
        let statusQuery = ExecutionPolicy.evaluate(
            [ToolCall(.homeStatus, text: "客厅灯")],
            entry: .compatible,
            bindings: bindings,
            memberRole: role
        )
        if case .allow(let risk, _) = statusQuery {
            #expect(risk == .readOnly)
        } else {
            Issue.record("\(role) should be allowed read-only home status")
        }

        let mediaPause = ExecutionPolicy.evaluate(
            [ToolCall(.pause)],
            entry: .compatible,
            bindings: bindings,
            memberRole: role
        )
        if case .allow = mediaPause {} else {
            Issue.record("\(role) should be allowed basic media control")
        }

        let timerAdd = ExecutionPolicy.evaluate(
            [ToolCall(.familyTimerAdd, value: 300, text: "看动画")],
            entry: .compatible,
            bindings: bindings,
            memberRole: role
        )
        if case .allow = timerAdd {} else {
            Issue.record("\(role) should be allowed to set a normal timer")
        }

        let listRead = ExecutionPolicy.evaluate(
            [ToolCall(.familyListRead, scope: "购物清单")],
            entry: .compatible,
            bindings: bindings,
            memberRole: role
        )
        if case .allow = listRead {} else {
            Issue.record("\(role) should be allowed to read family list")
        }

        // Blocked: sensitive/any home write, Mac app open, Mac system status, Mac dangerous, memory forget
        let blockedCalls: [ToolCall] = [
            ToolCall(.homeOn, text: "大门门锁"),
            ToolCall(.homeOff, text: "客厅灯"),
            ToolCall(.macOpenApp, text: "Safari"),
            ToolCall(.macSystemStatus),
            ToolCall(.macDangerousAction, text: MacDangerousOperation.shutdown.rawValue),
            ToolCall(.memoryForget, text: "全部记忆"),
            ToolCall(.familySceneRun, text: "晚安")
        ]
        for call in blockedCalls {
            let decision = ExecutionPolicy.evaluate(
                [call],
                entry: .standard,
                bindings: bindings,
                desktopEnabled: true,
                confirmationMode: .autonomous,
                memberRole: role
            )
            if case .deny(let message) = decision {
                #expect(message == FamilyRole.restrictedActionPrompt)
            } else {
                Issue.record("\(role) should be gently denied for \(call.action), got \(decision)")
            }
        }
    }
}

@Test @MainActor func childMemoryScopeIsIsolatedAndCannotOverwriteOwnerMemory() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-mem-iso-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let memoryStore = MemoryStore(fileURL: dir.appendingPathComponent("memory.json"))

    // Owner saves a private memory
    _ = try await memoryStore.rememberFact("爸爸的咖啡喜欢不加糖", scope: .personal("爸爸"))

    // Child saves a memory using effectiveMemoryScope() -> isolated to personal("乐乐")
    let child = FamilyMember(name: "乐乐", role: .child, memoryScope: "家庭")
    _ = try await memoryStore.rememberFact("喜欢恐龙故事", scope: child.effectiveMemoryScope())

    let childVisible = await memoryStore.list(member: child.memoryMemberKey)
    #expect(childVisible.contains { $0.value.contains("恐龙故事") })
    #expect(!childVisible.contains { $0.value.contains("不加糖") })

    let dadVisible = await memoryStore.list(member: "爸爸")
    #expect(dadVisible.contains { $0.value.contains("不加糖") })
    #expect(!dadVisible.contains { $0.value.contains("恐龙故事") })
}

// MARK: - 3. AuditLogStore: Persistence, 500-Cap Ring Buffer, Redaction & Local DataPolicy

@Test func auditLogStorePersistsEnforces500CapAndRedactsSecrets() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-audit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("audit-log.jsonl")

    let store = AuditLogStore(fileURL: fileURL, maxEntries: 500)

    // Secret redaction check
    let secretText = "配置 sk-proj-ABCDEF1234567890 和 Bearer eyJhbGciOiJIUzI1NiJ9.payload123.sig456789 以及 token=super_secret_val_999 和 AIzaSyD1234567890abcdef"
    let saved = await store.record(AuditLogEntry(
        memberName: "爸爸",
        source: .mac,
        route: .localLLM,
        outbound: .none,
        summary: secretText,
        actionsExecuted: ["header Authorization=secret_abc_123"],
        verified: true,
        latencyMs: 140
    ))

    #expect(!saved.summary.contains("sk-proj-"))
    #expect(!saved.summary.contains("super_secret_val_999"))
    #expect(!saved.summary.contains("AIzaSyD"))
    #expect(!saved.summary.contains("eyJhbGci"))
    #expect(saved.summary.contains("[REDACTED]"))
    #expect(saved.actionsExecuted.allSatisfy { !$0.contains("secret_abc_123") })

    // Verify raw file on disk contains zero secrets
    let diskRaw = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(!diskRaw.contains("sk-proj-"))
    #expect(!diskRaw.contains("super_secret_val_999"))
    #expect(!diskRaw.contains("AIzaSyD"))
    #expect(!diskRaw.contains("secret_abc_123"))

    // 500-entry ring buffer cap
    for i in 1...515 {
        _ = await store.record(AuditLogEntry(
            memberName: "测试",
            source: i.isMultiple(of: 2) ? .iphone : .mac,
            route: .fastPath,
            outbound: i == 515 ? .lanHomeAssistant : .none,
            summary: "轮次 #\(i)",
            actionsExecuted: i == 515 ? ["客厅灯已打开"] : [],
            verified: true,
            latencyMs: 25
        ))
    }

    #expect(await store.count() == 500)
    let latest = await store.list(filter: .all, limit: 5)
    #expect(latest.first?.summary == "轮次 #515")

    // Reload from disk and verify cap + stats + filters
    let reloaded = AuditLogStore(fileURL: fileURL, maxEntries: 500)
    #expect(await reloaded.count() == 500)
    let stats = await reloaded.stats(recentCount: 100)
    #expect(stats.total == 100)
    #expect(stats.cloudOutboundCount == 0)
    #expect(stats.headline == "最近 100 条中云端外连 0 次")

    let deviceChanges = await reloaded.list(filter: .deviceChanges, limit: 10)
    #expect(deviceChanges.count == 1)
    #expect(deviceChanges.first?.outbound == .lanHomeAssistant)

    let cloudEntries = await reloaded.list(filter: .cloud, limit: 10)
    #expect(cloudEntries.isEmpty)
}

@Test @MainActor func localDataPolicyInteractionRecordsZeroCloudOutboundAudit() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-ctrl-audit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let auditStore = AuditLogStore(fileURL: dir.appendingPathComponent("audit.jsonl"))
    let memoryStore = MemoryStore(fileURL: dir.appendingPathComponent("memory.json"))

    let controller = Controller(
        hub: nil,
        media: { call, _ in "已执行 \(call.action.rawValue)" },
        audio: { _ in "音量正常" },
        memoryStore: memoryStore,
        auditLogStore: auditStore
    )
    controller.applyDataPolicy(.local, allowLAN: false)
    controller.automatic = true

    _ = await controller.handle(.text("暂停一下"))

    // Allow non-blocking audit Task to flush
    try await Task.sleep(for: .milliseconds(80))

    let entries = await auditStore.list(filter: .all, limit: 10)
    #expect(entries.count >= 1)
    #expect(entries.allSatisfy { $0.outbound != .cloud })
    let stats = await auditStore.stats(recentCount: 10)
    #expect(stats.cloudOutboundCount == 0)
}

// MARK: - 4. Scripts/install-local-services.sh Syntax & Dry-Run Verification

@Test func installLocalServicesScriptDryRunProducesValidPlistsWithoutTouchingDisk() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let scriptURL = repoRoot.appendingPathComponent("Scripts/install-local-services.sh")
    #expect(FileManager.default.fileExists(atPath: scriptURL.path))

    // 1. bash -n syntax check
    let syntaxProc = Process()
    syntaxProc.executableURL = URL(fileURLWithPath: "/bin/bash")
    syntaxProc.arguments = ["-n", scriptURL.path]
    try syntaxProc.run()
    syntaxProc.waitUntilExit()
    #expect(syntaxProc.terminationStatus == 0)

    // 2. --dry-run pointing at an isolated non-existent temp directory (must NOT create or write anything)
    let fakeAgentsDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("jarvis-dryrun-agents-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: fakeAgentsDir) }

    let dryRunProc = Process()
    dryRunProc.executableURL = URL(fileURLWithPath: "/bin/bash")
    dryRunProc.arguments = [
        scriptURL.path,
        "--dry-run",
        "install",
        "--agents-dir", fakeAgentsDir.path,
        "--speech-root", "/opt/home-jarvis/speech",
        "--log-dir", "/tmp/home-jarvis-logs",
        "--cache-reuse", "256"
    ]
    let pipe = Pipe()
    dryRunProc.standardOutput = pipe
    dryRunProc.standardError = pipe
    try dryRunProc.run()
    let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
    dryRunProc.waitUntilExit()
    #expect(dryRunProc.terminationStatus == 0)

    // Ensure dry-run did not touch the filesystem
    #expect(!FileManager.default.fileExists(atPath: fakeAgentsDir.path))

    let output = String(data: outputData, encoding: .utf8) ?? ""
    #expect(output.contains("local.homejarvis.llama-server"))
    #expect(output.contains("local.homejarvis.whisper-server"))
    #expect(output.contains("local.homejarvis.kokoro-tts"))
    #expect(output.contains("local.homejarvis.app"))
    #expect(output.contains("--cache-reuse"))
    #expect(output.contains("127.0.0.1"))

    // Extract every XML plist block from dry-run output and validate via PropertyListSerialization
    let regex = try NSRegularExpression(pattern: #"<\?xml[\s\S]*?</plist>"#)
    let matches = regex.matches(in: output, range: NSRange(output.startIndex..<output.endIndex, in: output))
    #expect(matches.count == 4)
    for match in matches {
        let range = try #require(Range(match.range, in: output))
        let xmlChunk = String(output[range])
        let data = Data(xmlChunk.utf8)
        let parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try #require(parsed as? [String: Any])
        #expect(dict["RunAtLoad"] as? Bool == true)
        #expect(dict["KeepAlive"] as? Bool == true)
        #expect((dict["Label"] as? String)?.hasPrefix("local.homejarvis.") == true)
    }
}

@Test func installLocalServicesScriptOllamaBackendDryRunIncludesLowMemoryEnvVars() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let scriptURL = repoRoot.appendingPathComponent("Scripts/install-local-services.sh")

    let fakeAgentsDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("jarvis-dryrun-ollama-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: fakeAgentsDir) }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
    proc.arguments = [
        scriptURL.path,
        "--dry-run",
        "install",
        "--llm-backend", "ollama",
        "--agents-dir", fakeAgentsDir.path,
        "--log-dir", "/tmp/home-jarvis-logs",
        "--no-app"
    ]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    try proc.run()
    let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)
    #expect(!FileManager.default.fileExists(atPath: fakeAgentsDir.path))

    let output = String(data: outputData, encoding: .utf8) ?? ""
    let regex = try NSRegularExpression(pattern: #"<\?xml[\s\S]*?</plist>"#)
    let matches = regex.matches(in: output, range: NSRange(output.startIndex..<output.endIndex, in: output))
    #expect(matches.count == 3)

    var foundOllama = false
    for match in matches {
        let range = try #require(Range(match.range, in: output))
        let xmlChunk = String(output[range])
        let parsed = try PropertyListSerialization.propertyList(from: Data(xmlChunk.utf8), options: [], format: nil)
        let dict = try #require(parsed as? [String: Any])
        if dict["Label"] as? String == "local.homejarvis.ollama" {
            foundOllama = true
            let env = try #require(dict["EnvironmentVariables"] as? [String: String])
            #expect(env["OLLAMA_HOST"] == "127.0.0.1:11434")
            #expect(env["OLLAMA_FLASH_ATTENTION"] == "1")
            #expect(env["OLLAMA_KV_CACHE_TYPE"] == "q8_0")
            #expect(env["OLLAMA_KEEP_ALIVE"] == "30m")
        }
    }
    #expect(foundOllama)
}

// MARK: - 5. Multi-Member Device Auto-Identification & Safe Member QR

@Test(.timeLimit(.minutes(1)))
@MainActor func persistentIdentifySwitchesMemberRoleMemoryAndBlocksChildWrites() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-identify-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let memberStore = FamilyMemberStore(fileURL: dir.appendingPathComponent("members.json"))
    let memoryStore = MemoryStore(fileURL: dir.appendingPathComponent("memory.json"))
    let auditStore = AuditLogStore(fileURL: dir.appendingPathComponent("audit.jsonl"))

    let dad = try await memberStore.add(name: "爸爸", role: .owner, deviceIdentifier: "device-dad-001")
    _ = try await memberStore.add(name: "小明", role: .child, deviceIdentifier: nil)
    _ = try await memoryStore.remember(key: "喜欢的故事", value: "宇宙探险", scope: .personal("小明"))
    _ = try await memoryStore.remember(key: "书房密码提示", value: "仅爸爸可见", scope: .personal("爸爸"))

    let controller = Controller(
        hub: nil,
        memoryStore: memoryStore,
        familyMemberStore: memberStore,
        auditLogStore: auditStore
    )
    controller.applyDataPolicy(.local, allowLAN: false)
    controller.setActiveMember(dad)
    controller.bindings = try HomeBinding.parse("客厅灯=light.living")
    controller.desktopEnabled = true

    controller.start("127.0.0.1")
    defer { controller.stop() }
    for _ in 0..<60 where controller.pairing == nil {
        try await Task.sleep(for: .milliseconds(25))
    }
    let basePair = try #require(controller.pairing)

    // 1. Safe member pairing payload embeds memberName and zero cloud keys
    let childPair = try #require(controller.pairingPayload(forMember: "小明"))
    #expect(childPair.memberName == "小明")
    let pairJSON = String(decoding: try JSONEncoder().encode(childPair), as: UTF8.self)
    #expect(!pairJSON.contains("sk-"))
    #expect(!pairJSON.contains("AIza"))
    #expect(controller.qr(forMember: "小明") != nil)

    // 2. Connect persistent client and send `.identify` for child member by memberName + new deviceID
    let phone = PersistentClient()
    defer { phone.disconnect() }
    var events = [StreamEvent]()
    phone.onEvent = { events.append($0) }
    phone.connect(to: basePair)
    for _ in 0..<80 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
        try await Task.sleep(for: .milliseconds(25))
    }

    phone.sendControl(.identify(memberName: "小明", deviceID: "device-child-002"))
    for _ in 0..<80 where controller.activeMember?.name != "小明" {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(controller.activeMember?.name == "小明")
    #expect(controller.activeMemberRole == .child)
    // Personal memory context refreshed to child's scope (never leaks dad's private memory)
    let instructions = controller.realtimeHub.buildInstructions()
    #expect(instructions.contains("宇宙探险"))
    #expect(!instructions.contains("仅爸爸可见"))

    // 3. Child device is automatically blocked from high-risk / Mac control writes
    let macDeny = await controller.realtimeHub.runSingleTool(
        RealtimeFunctionCall(callID: "c1", name: "mac_control", arguments: #"{"action":"open_app","app":"Safari"}"#),
        turnID: UUID()
    )
    #expect(macDeny.contains(FamilyRole.restrictedActionPrompt))

    // 4. Subsequent reconnect by deviceIdentifier alone matches dad even if memberName is nil
    phone.sendControl(.identify(memberName: nil, deviceID: "device-dad-001"))
    for _ in 0..<80 where controller.activeMember?.name != "爸爸" {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(controller.activeMember?.name == "爸爸")
    #expect(controller.activeMemberRole == .owner)

    // 5. Unknown/legacy device gracefully preserves existing active member
    phone.sendControl(.identify(memberName: "陌生设备", deviceID: "unknown-999"))
    try await Task.sleep(for: .milliseconds(120))
    #expect(controller.activeMember?.name == "爸爸")
    #expect(controller.activeMemberRole == .owner)

    // 6. Sanitized audit entries recorded without leaking raw device UUIDs
    let entries = await auditStore.list(filter: .all, limit: 10)
    #expect(entries.contains { $0.summary.contains("小明") && $0.actionsExecuted.contains("device_identify: child") })
    #expect(entries.allSatisfy { !$0.summary.contains("device-child-002") })
}

