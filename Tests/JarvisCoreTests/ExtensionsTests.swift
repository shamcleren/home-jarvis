import Foundation
import Testing
@testable import JarvisCore
@testable import JarvisLink

// MARK: - Stage 7: MemoryStore Tests

@Test func memoryStorePersistsScopesAndEnforcesPromptBudget() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-mem-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("memory.json")

    let store = MemoryStore(fileURL: fileURL)
    try await store.remember(key: "客厅空调偏好", value: "26度微风", scope: .shared, tags: ["家居"])
    try await store.remember(key: "咖啡偏好", value: "燕麦拿铁少冰", scope: .personal("Alice"), tags: ["饮食"])
    try await store.remember(key: "咖啡偏好", value: "美式不加糖", scope: .personal("Bob"), tags: ["饮食"])

    // Update existing key in-place
    try await store.remember(key: "客厅空调偏好", value: "25度除湿", scope: .shared)

    // Reload from disk with a fresh instance
    let reloaded = MemoryStore(fileURL: fileURL)
    let aliceItems = await reloaded.list(member: "Alice")
    #expect(aliceItems.count == 2)
    #expect(aliceItems.contains { $0.key == "客厅空调偏好" && $0.value == "25度除湿" })
    #expect(aliceItems.contains { $0.key == "咖啡偏好" && $0.value == "燕麦拿铁少冰" })
    #expect(!aliceItems.contains { $0.value == "美式不加糖" })

    // Shared-only visibility when member is nil
    let sharedOnly = await reloaded.list(member: nil)
    #expect(sharedOnly.count == 1)
    #expect(sharedOnly[0].key == "客厅空调偏好")

    // Search & forget
    let hits = await reloaded.search(query: "拿铁", member: "Alice")
    #expect(hits.count == 1)
    #expect(hits[0].key == "咖啡偏好")

    let forgotten = try await reloaded.forget(keyOrID: "咖啡偏好", member: "Alice")
    #expect(forgotten)
    #expect(await reloaded.list(member: "Alice").count == 1)
    // Bob's personal memory must stay intact
    #expect(await reloaded.list(member: "Bob").count == 2)

    // Prompt budget strictly bounded
    for i in 0..<20 {
        try await reloaded.remember(key: "条目\(i)", value: String(repeating: "测", count: 40), scope: .shared)
    }
    let prompt = await reloaded.promptContext(member: "Bob", maxChars: 200)
    #expect(!prompt.isEmpty)
    #expect(prompt.count <= 200)
}

// MARK: - Stage 7: LocalKnowledgeVault Security & Allowlist Tests

@Test func knowledgeVaultEnforcesAllowlistBlocklistAndAppendOnlyInbox() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("jarvis-vault-\(UUID().uuidString)", isDirectory: true)
    let outside = fm.temporaryDirectory.appendingPathComponent("jarvis-outside-\(UUID().uuidString)", isDirectory: true)
    defer {
        try? fm.removeItem(at: root)
        try? fm.removeItem(at: outside)
    }

    try fm.createDirectory(at: root.appendingPathComponent("Notes"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Private"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Notes/credentials"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)

    try "# 咖啡冲煮指南\n水温 92 度，粉水比 1:15。".write(
        to: root.appendingPathComponent("Notes/coffee.md"), atomically: true, encoding: .utf8
    )
    try "---\ncredential_status: encrypted-body\n---\n# 咖啡账号密码\n不应被读取".write(
        to: root.appendingPathComponent("Notes/encrypted.md"), atomically: true, encoding: .utf8
    )
    try "---\njarvis_ignore: true\n---\n# 咖啡私密记录\n不应被读取".write(
        to: root.appendingPathComponent("Notes/ignored.md"), atomically: true, encoding: .utf8
    )
    try "咖啡密钥=secret".write(
        to: root.appendingPathComponent("Notes/api.key"), atomically: true, encoding: .utf8
    )
    try "# 凭据\n咖啡 token".write(
        to: root.appendingPathComponent("Notes/credentials/token.md"), atomically: true, encoding: .utf8
    )
    try "# 未授权目录\n咖啡配方".write(
        to: root.appendingPathComponent("Private/diary.md"), atomically: true, encoding: .utf8
    )
    try "# 越权外部文件\n咖啡".write(
        to: outside.appendingPathComponent("leak.md"), atomically: true, encoding: .utf8
    )
    try fm.createSymbolicLink(
        at: root.appendingPathComponent("Notes/symlink-leak.md"),
        withDestinationURL: outside.appendingPathComponent("leak.md")
    )

    // Default disabled -> rejects search
    let defaultVault = LocalKnowledgeVault()
    #expect(await !defaultVault.isReadable())
    await #expect(throws: Error.self) {
        _ = try await defaultVault.search(query: "咖啡")
    }

    // Enabled but empty allowlist -> deny-all by default
    let emptyAllow = LocalKnowledgeVault(config: KnowledgeVaultConfig(enabled: true, rootPath: root.path))
    #expect(await !emptyAllow.isReadable())
    await #expect(throws: Error.self) {
        _ = try await emptyAllow.search(query: "咖啡")
    }

    // Allowlist "Notes" + inbox "00-Inbox"
    let vault = LocalKnowledgeVault(config: KnowledgeVaultConfig(
        enabled: true,
        rootPath: root.path,
        allowedReadSubdirs: ["Notes"],
        inboxSubdir: "00-Inbox"
    ))
    #expect(await vault.isReadable())
    #expect(await vault.isWritable())

    let hits = try await vault.search(query: "咖啡")
    // Only Notes/coffee.md should pass; encrypted, ignored, .key, credentials/, Private/, symlink must all be blocked!
    #expect(hits.count == 1)
    #expect(hits[0].relativePath == "Notes/coffee.md")
    #expect(hits[0].title == "咖啡冲煮指南")

    let content = try await vault.readNote(relativePath: "Notes/coffee.md")
    #expect(content.contains("92 度"))

    // Direct reads of denied / out-of-allowlist / traversal / symlink targets must throw
    for forbidden in ["Private/diary.md", "Notes/encrypted.md", "Notes/ignored.md", "Notes/api.key",
                      "Notes/credentials/token.md", "../\(outside.lastPathComponent)/leak.md", "Notes/symlink-leak.md"] {
        await #expect(throws: Error.self) {
            _ = try await vault.readNote(relativePath: forbidden)
        }
    }

    // Append-only inbox write works and appends without overwriting
    let rel1 = try await vault.appendInboxNote(title: "买豆子", content: "下单埃塞俄比亚水洗豆", tags: ["咖啡"])
    let rel2 = try await vault.appendInboxNote(title: "换滤纸", content: "V60 02 号滤纸")
    #expect(rel1 == rel2)
    #expect(rel1.hasPrefix("00-Inbox/jarvis-inbox-"))
    let inboxText = try String(contentsOf: root.appendingPathComponent(rel1), encoding: .utf8)
    #expect(inboxText.contains("买豆子"))
    #expect(inboxText.contains("换滤纸"))
}

// MARK: - Stage 8: Native MCPClient & MCPRegistry Tests

private actor MockMCPTransport: MCPTransport {
    private(set) var methods = [String]()
    private(set) var lastCallArgs: [String: Any] = [:]

    func sendJSONRPC(_ requestBody: Data) async throws -> Data {
        let req = (try JSONSerialization.jsonObject(with: requestBody) as? [String: Any]) ?? [:]
        let id = req["id"] ?? 1
        let method = req["method"] as? String ?? ""
        methods.append(method)

        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": "2025-03-26", "serverInfo": ["name": "mock"]]
        case "tools/list":
            result = [
                "tools": [
                    [
                        "name": "get_weather",
                        "description": "查询城市天气",
                        "annotations": ["readOnlyHint": true]
                    ],
                    [
                        "name": "delete_calendar_event",
                        "description": "删除日程事件",
                        "annotations": ["readOnlyHint": false]
                    ],
                    [
                        "name": "hidden_tool",
                        "description": "不在白名单中"
                    ]
                ]
            ]
        case "tools/call":
            let params = req["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            lastCallArgs = params["arguments"] as? [String: Any] ?? [:]
            result = [
                "content": [["type": "text", "text": "调用成功:\(name)=\(lastCallArgs["city"] ?? "")"]],
                "isError": false
            ]
        default:
            result = [:]
        }
        return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    func close() async {}
}

@Test func mcpRegistryEnforcesAllowlistAndReadOnlyGuard() async throws {
    let mock = MockMCPTransport()
    let config = MCPServerConfig(
        name: "home-tools",
        transport: .http(url: "https://example.invalid/mcp", headers: [:]),
        enabled: true,
        allowedTools: ["get_weather", "delete_calendar_event"],
        readOnlyOnly: true
    )

    let registry = MCPRegistry(configs: [config], transportOverride: { _ in mock })
    let discovery = await registry.discoverTools()
    #expect(discovery.errors.isEmpty)
    #expect(discovery.tools.map(\.name) == ["get_weather", "delete_calendar_event"])
    #expect(discovery.tools[0].isReadOnly)
    #expect(!discovery.tools[1].isReadOnly)

    // Read-only tool succeeds
    let argsData = try JSONSerialization.data(withJSONObject: ["city": "深圳"])
    let out = try await registry.call(serverName: "home-tools", toolName: "get_weather", argumentsJSON: argsData)
    #expect(out == "调用成功:get_weather=深圳")

    // Mutating tool blocked when readOnlyOnly == true
    await #expect(throws: Error.self) {
        _ = try await registry.call(serverName: "home-tools", toolName: "delete_calendar_event")
    }

    // Non-allowlisted tool blocked
    await #expect(throws: Error.self) {
        _ = try await registry.call(serverName: "home-tools", toolName: "hidden_tool")
    }

    // SSE response parser extracts final JSON-RPC message cleanly
    let sse = """
    event: message
    data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}

    event: message
    data: {"jsonrpc":"2.0","id":2,"result":{"ok":true}}
    """
    let extracted = try #require(MCPHTTPTransport.extractLastSSEData(from: Data(sse.utf8)))
    let obj = try #require((try JSONSerialization.jsonObject(with: extracted)) as? [String: Any])
    #expect((obj["id"] as? Int) == 2)
}

// MARK: - Stage 9: Hardware Satellite Audio Resampler & Bridge Tests

@Test func satelliteAudioResamplerAndBridgeRoundTrip() throws {
    // Generate 100ms of 16kHz 440Hz sine wave (1600 Int16 samples = 3200 bytes)
    let count16k = 1600
    var pcm16k = Data(capacity: count16k * 2)
    for i in 0..<count16k {
        let angle = 2.0 * Double.pi * 440.0 * Double(i) / 16000.0
        let sample = Int16((sin(angle) * 16000.0).rounded())
        let bits = UInt16(bitPattern: sample)
        pcm16k.append(UInt8(bits & 0xFF))
        pcm16k.append(UInt8(bits >> 8))
    }

    let upsampled = SatelliteAudio.upsample16kTo24k(pcm16k)
    #expect(upsampled.count == 2400 * 2)

    let downsampled = SatelliteAudio.downsample24kTo16k(upsampled)
    #expect(downsampled.count == 1600 * 2)

    let rmsOrig = SatelliteAudio.rmsEnergy(pcm16k)
    let rmsRoundTrip = SatelliteAudio.rmsEnergy(downsampled)
    #expect(abs(rmsOrig - rmsRoundTrip) < 0.03)

    // Satellite adapter protocol flow: wake -> audioUp(24k) -> commit -> audioDown(16k) -> turnDone
    let adapter = SatelliteSessionAdapter(room: "客厅")
    let wakeData = try JSONEncoder().encode(SatelliteCommand.wake(room: "客厅", sampleRate: 16_000))
    let wakeFrame = try #require(adapter.adaptInboundCommand(wakeData))
    guard case .startTalk(let turnID) = wakeFrame.decodeControl() else {
        Issue.record("Expected startTalk control frame")
        return
    }
    #expect(adapter.currentTurnID() == turnID)

    let upFrame = adapter.adaptInboundAudio(pcm16k)
    #expect(upFrame.kind == .audioUp)
    #expect(upFrame.payload.count == 2400 * 2)

    let commitData = try JSONEncoder().encode(SatelliteCommand.commit)
    let commitFrame = try #require(adapter.adaptInboundCommand(commitData))
    #expect(commitFrame.decodeControl() == .commitTalk(turnID: turnID))

    let downOut = adapter.adaptOutbound(StreamFrame(kind: .audioDown, payload: upsampled))
    if case .audioPCM(let outPCM, let rate) = downOut {
        #expect(rate == 16_000)
        #expect(outPCM.count == 1600 * 2)
    } else {
        Issue.record("Expected resampled audioPCM outbound")
    }

    let doneFrame = try StreamFrame.event(.turnDone(turnID: turnID, feedback: Feedback("好的")))
    let doneOut = adapter.adaptOutbound(doneFrame)
    if case .jsonEvent = doneOut {
        #expect(adapter.currentTurnID() == nil)
    } else {
        Issue.record("Expected jsonEvent outbound")
    }
}
