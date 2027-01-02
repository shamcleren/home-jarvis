import Foundation
import Testing
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

// MARK: - Isolated Test Doubles (Zero Keychain / Zero Network / Zero Real HA Writes)

private final class ScriptedRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var closed = false
    private let stream: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var iterator: AsyncThrowingStream<String, Error>.AsyncIterator?

    var onSend: (@Sendable (String) -> Void)?

    init() {
        var cont: AsyncThrowingStream<String, Error>.Continuation!
        self.stream = AsyncThrowingStream { cont = $0 }
        self.continuation = cont
    }

    var sentMessages: [String] {
        lock.withLock { sent }
    }

    func connect(request: URLRequest) async throws {
        lock.withLock {
            closed = false
            iterator = stream.makeAsyncIterator()
        }
    }

    func send(text: String) async throws {
        let callback = try lock.withLock { () -> (@Sendable (String) -> Void)? in
            if closed { throw CancellationError() }
            sent.append(text)
            return onSend
        }
        callback?(text)
    }

    func receive() async throws -> String {
        let iter = lock.withLock { iterator }
        guard var current = iter else { throw CancellationError() }
        let value = try await current.next()
        lock.withLock { iterator = current }
        guard let value else { throw CancellationError() }
        return value
    }

    func push(_ text: String) {
        continuation.yield(text)
    }

    func close() {
        lock.withLock { closed = true }
        continuation.finish(throwing: CancellationError())
    }
}

private final class StubHomeAssistant: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [String: String]
    private var calls: [(method: String, path: String, entity: String?)] = []

    init(states: [String: String]) {
        self.states = states
    }

    var recordedCalls: [(method: String, path: String, entity: String?)] {
        lock.withLock { calls }
    }

    var writeEntities: [String] {
        lock.withLock {
            calls.filter { $0.method == "POST" }.compactMap(\.entity)
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        var entityFromBody: String?
        if let body = request.httpBody,
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            entityFromBody = obj["entity_id"] as? String
        }
        lock.withLock { calls.append((method, path, entityFromBody)) }

        if method == "GET", path.hasPrefix("/api/states/") {
            let entity = String(path.dropFirst("/api/states/".count))
            let state = lock.withLock { states[entity] ?? "off" }
            let json = #"{"entity_id":"\#(entity)","state":"\#(state)","attributes":{}}"#
            return (Data(json.utf8), 200)
        }

        if method == "POST", let entity = entityFromBody {
            if path.contains("turn_on") {
                lock.withLock { states[entity] = "on" }
            } else if path.contains("turn_off") {
                lock.withLock { states[entity] = "off" }
            }
            return (Data("[]".utf8), 200)
        }

        return (Data("{}".utf8), 200)
    }
}

private final class RecordingTTSProvider: LocalTTSProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let chunks: [Data]
    private var texts: [String] = []

    init(chunks: [Data] = [Data(repeating: 0x33, count: 1920), Data(repeating: 0x44, count: 1920)]) {
        self.chunks = chunks
    }

    var spokenTexts: [String] { lock.withLock { texts } }

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { texts.append(text) }
        let chunks = self.chunks
        return AsyncThrowingStream { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }

    func probe() async throws -> String { "recording-tts ok" }
}

private final class MockMCPTransport: MCPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calledTools: [String] = []
    private let tools: [[String: Any]]

    init(tools: [[String: Any]]) {
        self.tools = tools
    }

    var invokedToolNames: [String] { lock.withLock { calledTools } }

    func sendJSONRPC(_ request: Data) async throws -> Data {
        let obj = (try? JSONSerialization.jsonObject(with: request) as? [String: Any]) ?? [:]
        let method = obj["method"] as? String ?? ""
        let id = obj["id"] ?? 1
        switch method {
        case "initialize":
            return try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": id,
                "result": ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any], "serverInfo": ["name": "mock", "version": "1.0"]]
            ])
        case "tools/list":
            return try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": id,
                "result": ["tools": tools]
            ])
        case "tools/call":
            let params = obj["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            lock.withLock { calledTools.append(name) }
            return try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": id,
                "result": ["content": [["type": "text", "text": "executed:\(name)"]]]
            ])
        default:
            return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]])
        }
    }

    func close() async {}
}

private func makeIsolatedDefaults(_ tag: String) throws -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suite = "local.homejarvis.tests.parity.\(tag).\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
}

private func makeTempDir(_ tag: String) throws -> (url: URL, cleanup: () -> Void) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-parity-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return (url, { try? FileManager.default.removeItem(at: url) })
}

private let noKeychainCompatibleStore = CompatibleSettings.CredentialStore(
    load: { _ in nil }, save: { _, _ in }, delete: { _ in }
)

private let noKeychainSpeechStore = LocalSpeechSettings.CredentialStore(
    load: { _ in nil }, save: { _, _ in }, delete: { _ in }
)

private func makeFakeJPEG() -> Data {
    Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])
}

@Suite("Mode Switch & Realtime Parity Tests")
struct ModeSwitchAndRealtimeParityTests {

    // MARK: - Part B: Bidirectional Mode Switching & Persistence

    @Test(.timeLimit(.minutes(1)))
    @MainActor func localRealtimeHybridRoundTripAndRestartRestorePreservesLastSwitch() async throws {
        let (defaults, cleanDefaults) = try makeIsolatedDefaults("roundtrip")
        defer { cleanDefaults() }
        let (tempDir, cleanDir) = try makeTempDir("roundtrip")
        defer { cleanDir() }

        // Seed a valid local compatible service in isolated UserDefaults.
        _ = try CompatibleSettings.save(
            address: "http://127.0.0.1:11434/v1",
            model: "gemma4:12b",
            enteredKey: "",
            in: defaults,
            store: noKeychainCompatibleStore,
            policy: .local,
            allowLAN: false
        )
        BrainSettings.saveDataPolicy(.local, allowLAN: false, to: defaults)
        defaults.set(RealtimeModel.full.rawValue, forKey: BrainSettings.realtimeModelPreference)
        defaults.set(RealtimeVoice.cedar.rawValue, forKey: BrainSettings.realtimeVoicePreference)

        let fakeCloudKeys: (CloudModel) -> String? = { model in
            model.isGoogle ? nil : "sk-test-openai-fixture"
        }

        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatibleStore,
            speechStore: noKeychainSpeechStore,
            cloudKeyLoader: fakeCloudKeys
        )
        controller.activeMemberRole = .owner

        #expect(controller.dataPolicy == .local)
        #expect(controller.compatibleBrain?.model == "gemma4:12b")
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)

        // Attach a loopback iPhone client to verify `.ready` broadcast on switch.
        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)
        let phone = PersistentClient()
        defer { phone.disconnect() }
        var phoneEvents = [StreamEvent]()
        phone.onEvent = { phoneEvents.append($0) }
        phone.connect(to: pair)
        for _ in 0..<60 where !phoneEvents.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        phoneEvents.removeAll()

        // 1. Local -> Realtime via conversational `assistant_config`
        let revBefore = controller.configRevision
        let toRealtime = await controller.applyConversationalConfig("切到实时语音模式", speechStore: noKeychainSpeechStore)
        #expect(toRealtime.ok)
        #expect(controller.dataPolicy == .realtime)
        #expect(controller.compatibleBrain == nil)
        #expect(!CompatibleSettings.enabled(in: defaults))
        #expect(controller.brain != nil)
        #expect(controller.realtimeEnabled)
        #expect(controller.realtimeHub.isRealtimeReady)
        #expect(controller.realtimeModel == .full)
        #expect(controller.realtimeVoice == .cedar)
        #expect(defaults.bool(forKey: BrainSettings.realtimeEnabledPreference))
        #expect(controller.configRevision > revBefore)

        for _ in 0..<60 where !phoneEvents.contains(where: {
            if case .ready(_, let rt, _) = $0 { return rt }; return false
        }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(phoneEvents.contains(where: { if case .ready(_, let rt, _) = $0 { return rt }; return false }))

        // 2. Simulated restart restores exact `.realtime` state even if a stale `compatible.enabled` flag existed
        defaults.set(true, forKey: CompatibleSettings.enabledPreference)
        let restartedRealtime = Controller(hub: nil)
        restartedRealtime.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatibleStore,
            speechStore: noKeychainSpeechStore,
            cloudKeyLoader: fakeCloudKeys
        )
        #expect(restartedRealtime.dataPolicy == .realtime)
        #expect(restartedRealtime.compatibleBrain == nil)
        #expect(restartedRealtime.brain != nil)
        #expect(restartedRealtime.realtimeEnabled)
        #expect(restartedRealtime.realtimeHub.isRealtimeReady)
        #expect(!CompatibleSettings.enabled(in: defaults))

        // 3. Realtime -> Hybrid keeps cloud brain and shuts down Realtime audio
        let toHybrid = await controller.applyConversationalConfig("切到混合模式", speechStore: noKeychainSpeechStore)
        #expect(toHybrid.ok)
        #expect(controller.dataPolicy == .hybrid)
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)
        #expect(controller.brain != nil)
        #expect(defaults.bool(forKey: BrainSettings.realtimeEnabledPreference) == false)

        // 4. Hybrid -> Local disables cloud/realtime and automatically restores saved local compatible brain
        let toLocal = await controller.applyConversationalConfig("切到仅本地模式", speechStore: noKeychainSpeechStore)
        #expect(toLocal.ok)
        #expect(controller.dataPolicy == .local)
        #expect(controller.brain == nil)
        #expect(!controller.realtimeEnabled)
        #expect(!controller.realtimeHub.isRealtimeReady)
        #expect(controller.compatibleBrain?.model == "gemma4:12b")
        #expect(controller.realtimeHub.isLocalVoiceReady)
        #expect(CompatibleSettings.enabled(in: defaults))

        // 5. Restart after switching back to `.local` preserves `.local` + `gemma4:12b`
        let restartedLocal = Controller(hub: nil)
        restartedLocal.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatibleStore,
            speechStore: noKeychainSpeechStore,
            cloudKeyLoader: fakeCloudKeys
        )
        #expect(restartedLocal.dataPolicy == .local)
        #expect(restartedLocal.compatibleBrain?.model == "gemma4:12b")
        #expect(restartedLocal.brain == nil)
        #expect(!restartedLocal.realtimeEnabled)

        // 6. Local -> Hybrid preserves the active local compatible brain without destroying it
        let localToHybrid = await restartedLocal.applyConversationalConfig("切到混合模式", speechStore: noKeychainSpeechStore)
        #expect(localToHybrid.ok)
        #expect(restartedLocal.dataPolicy == .hybrid)
        #expect(restartedLocal.compatibleBrain?.model == "gemma4:12b")
        #expect(!restartedLocal.realtimeEnabled)
    }

    @Test @MainActor func switchToRealtimeWithoutOpenAIKeyRejectsWithoutCorruptingStateAndShowsToast() async throws {
        let (defaults, cleanDefaults) = try makeIsolatedDefaults("missing-key")
        defer { cleanDefaults() }
        let (tempDir, cleanDir) = try makeTempDir("missing-key")
        defer { cleanDir() }

        _ = try CompatibleSettings.save(
            address: "http://127.0.0.1:11434/v1",
            model: "qwen3:8b",
            enteredKey: "",
            in: defaults,
            store: noKeychainCompatibleStore,
            policy: .local,
            allowLAN: false
        )
        BrainSettings.saveDataPolicy(.local, allowLAN: false, to: defaults)

        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatibleStore,
            speechStore: noKeychainSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        controller.activeMemberRole = .owner

        // Direct Controller API rejects cleanly
        #expect(throws: Problem.self) {
            try controller.switchDataPolicy(.realtime)
        }
        #expect(controller.dataPolicy == .local)
        #expect(controller.compatibleBrain?.model == "qwen3:8b")
        #expect(!controller.realtimeEnabled)
        #expect(BrainSettings.savedDataPolicy(defaults) == .local)

        // Mini Dock context menu (`QuickPaletteModel.switchDataPolicy`) rejects and surfaces non-blocking Toast
        let palette = QuickPaletteModel(controller)
        let dockResult = await palette.switchDataPolicy(.realtime)
        #expect(!dockResult.ok)
        #expect(dockResult.reply.contains("OpenAI"))
        #expect(controller.dataPolicy == .local)
        #expect(controller.compatibleBrain?.model == "qwen3:8b")
        #expect(palette.notice?.text.contains("OpenAI") == true)
    }

    @Test func brainSettingsPolicySyncAndRealtimeOpenAIKeyValidation() {
        var mode: BrainPanel.Mode = .compatible
        var realtimeEnabled = false

        BrainSettings.syncDraftForPolicyChange(.realtime, mode: &mode, realtimeEnabled: &realtimeEnabled)
        #expect(mode == .cloud)
        #expect(realtimeEnabled == true)

        BrainSettings.syncDraftForPolicyChange(.hybrid, mode: &mode, realtimeEnabled: &realtimeEnabled)
        #expect(mode == .cloud)
        #expect(realtimeEnabled == false)

        BrainSettings.syncDraftForPolicyChange(.local, mode: &mode, realtimeEnabled: &realtimeEnabled)
        #expect(mode == .compatible)
        #expect(realtimeEnabled == false)

        // Validation blocks empty OpenAI key when realtime is enabled (e.g., Gemini selected with no OpenAI key)
        #expect(throws: Problem.self) {
            try BrainSettings.validateRealtimeOpenAIKey(effectiveRealtime: true, openAIKey: "   ")
        }
        #expect(throws: Never.self) {
            try BrainSettings.validateRealtimeOpenAIKey(effectiveRealtime: true, openAIKey: "sk-valid-fixture")
            try BrainSettings.validateRealtimeOpenAIKey(effectiveRealtime: false, openAIKey: "")
        }
    }

    // MARK: - Part C1: Multi-Light Room Aggregation, All-Home, Exclusion & Custom Room Aliases

    @Test @MainActor func realtimeHomeToolSupportsRoomAggregationAllHomeExclusionCustomAliasesAndOverSixTargets() async throws {
        let bindings = try HomeBinding.parse("""
        客厅主灯=light.living_main
        客厅灯带=light.living_strip
        卧室主灯=light.bedroom_main
        卧室床头灯=light.bedroom_bedside
        书房主灯=light.study_main
        书房台灯=light.study_desk
        玄关灯=light.entryway
        阳台灯=light.balcony
        """)
        let initialStates = Dictionary(uniqueKeysWithValues: bindings.map { ($0.entity, "on") })
        let ha = StubHomeAssistant(states: initialStates)

        let controller = Controller(hub: nil)
        controller.bindings = bindings
        controller.confirmationMode = .autonomous
        controller.activeMemberRole = .owner
        controller.roomAliases = [
            "影音室": ["客厅主灯", "客厅灯带"],
            "书房": ["书房主灯", "书房台灯"]
        ]
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }

        // buildInstructions includes custom roomAliases in stable sorted order
        let instructions = controller.realtimeHub.buildInstructions()
        #expect(instructions.contains("自定义房间灯组："))
        let studyIdx = try #require(instructions.range(of: "书房→书房主灯、书房台灯")?.lowerBound)
        let cinemaIdx = try #require(instructions.range(of: "影音室→客厅主灯、客厅灯带")?.lowerBound)
        #expect(studyIdx < cinemaIdx)

        // 1. All-home status query resolves all 8 fixtures (> legacy 6-item cap!)
        let statusOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "c-all",
                name: "control_home",
                arguments: #"{"operations":[{"op":"status","device":"全屋所有灯"}]}"#
            ),
            turnID: UUID()
        )
        let statusJSON = try #require(JSONSerialization.jsonObject(with: Data(statusOut.utf8)) as? [String: Any])
        #expect(statusJSON["ok"] as? Bool == true)
        let statusRows = try #require(statusJSON["results"] as? [[String: Any]])
        #expect(statusRows.count == 8)

        // 2. Exclusion expression ("除了客厅以外的所有灯") turns off exactly the 6 non-living-room lights
        let excludeOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "c-excl",
                name: "control_home",
                arguments: #"{"operations":[{"op":"off","device":"除了客厅以外的所有灯"}]}"#
            ),
            turnID: UUID()
        )
        let excludeJSON = try #require(JSONSerialization.jsonObject(with: Data(excludeOut.utf8)) as? [String: Any])
        #expect(excludeJSON["ok"] as? Bool == true)
        let written = Set(ha.writeEntities)
        #expect(written.count == 6)
        #expect(!written.contains("light.living_main"))
        #expect(!written.contains("light.living_strip"))

        // 3. Custom room alias ("影音室") turns off the 2 aliased living-room fixtures via HomeResolvedStep gate
        let aliasOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "c-alias",
                name: "control_home",
                arguments: #"{"operations":[{"op":"off","device":"影音室"}]}"#
            ),
            turnID: UUID()
        )
        let aliasJSON = try #require(JSONSerialization.jsonObject(with: Data(aliasOut.utf8)) as? [String: Any])
        #expect(aliasJSON["ok"] as? Bool == true)
        #expect(Set(ha.writeEntities).contains("light.living_main"))
        #expect(Set(ha.writeEntities).contains("light.living_strip"))
    }

    // MARK: - Part C2 & C6: Audit Ledger Coverage & WakeWord Playback Sync

    @Test(.timeLimit(.minutes(1)))
    @MainActor func realtimeHubWritesRedactedAuditAndSynchronizesWakeWordPlaybackState() async throws {
        let (tempDir, cleanDir) = try makeTempDir("audit-wake")
        defer { cleanDir() }
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))

        let wakeEngine = WakeWordEngine(config: WakeWordConfig(
            enabled: true,
            playbackCooldownMs: 0
        ))
        let controller = Controller(
            hub: nil,
            auditLogStore: auditStore,
            wakeWordEngine: wakeEngine
        )
        controller.applyDataPolicy(.realtime, allowLAN: false)
        controller.activeMemberRole = .owner

        let transport = ScriptedRealtimeTransport()
        controller.realtimeHub = RealtimeHub(
            controller: controller,
            metered: false,
            transportFactory: { transport }
        )
        controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture-key")

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)
        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        phone.onEvent = { events.append($0) }
        phone.connect(to: pair)
        for _ in 0..<60 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1. Normal Realtime turn: check wakeWord playbackActive transitions + redacted audit on finalizeTurn
        let turn1 = UUID()
        phone.sendControl(.textTurn(turnID: turn1, text: "记一下我的临时密钥 sk-secret1234567890abcdef 不要念出来"))
        for _ in 0..<80 where !transport.sentMessages.contains(where: { $0.contains("response.create") }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pcm = Data(repeating: 0x12, count: 640).base64EncodedString()
        transport.push(#"{"type":"response.output_audio.delta","response_id":"r1","delta":"\#(pcm)"}"#)
        for _ in 0..<60 where !wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(wakeEngine.isPlaybackSuppressed())

        transport.push(#"{"type":"response.output_audio_transcript.delta","response_id":"r1","delta":"好的，不会念出密钥。"}"#)
        transport.push(#"{"type":"response.output_audio.done","response_id":"r1"}"#)
        for _ in 0..<60 where wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!wakeEngine.isPlaybackSuppressed())

        transport.push(#"{"type":"response.done","response":{"id":"r1","status":"completed","output":[]}}"#)
        for _ in 0..<80 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turn1 }; return false }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        // 2. Interrupted turn resets wakeWord playbackActive and writes canceled audit entry
        let turn2 = UUID()
        let prevSendCount = transport.sentMessages.count
        phone.sendControl(.textTurn(turnID: turn2, text: "介绍一下太阳系"))
        for _ in 0..<80 where transport.sentMessages.count <= prevSendCount {
            try await Task.sleep(for: .milliseconds(20))
        }
        transport.push(#"{"type":"response.output_audio.delta","response_id":"r2","delta":"\#(pcm)"}"#)
        for _ in 0..<60 where !wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(wakeEngine.isPlaybackSuppressed())
        phone.sendControl(.interrupt)
        for _ in 0..<60 where wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!wakeEngine.isPlaybackSuppressed())

        // 3. Error turn writes unverified audit entry and resets playbackActive
        let turn3 = UUID()
        let prevCount3 = transport.sentMessages.count
        phone.sendControl(.textTurn(turnID: turn3, text: "触发错误测试"))
        for _ in 0..<80 where transport.sentMessages.count <= prevCount3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        transport.push(#"{"type":"response.output_audio.delta","response_id":"r3","delta":"\#(pcm)"}"#)
        for _ in 0..<60 where !wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        transport.push(#"{"type":"error","error":{"code":"server_error","message":"上游临时故障"}}"#)
        for _ in 0..<80 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == turn3 }; return false }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!wakeEngine.isPlaybackSuppressed())

        // 4. Disconnected event resets wakeWord playbackActive and logs unverified audit entry
        let turn4 = UUID()
        let prevCount4 = transport.sentMessages.count
        phone.sendControl(.textTurn(turnID: turn4, text: "断线恢复测试"))
        for _ in 0..<80 where transport.sentMessages.count <= prevCount4 {
            try await Task.sleep(for: .milliseconds(20))
        }
        transport.push(#"{"type":"response.output_audio.delta","response_id":"r4","delta":"\#(pcm)"}"#)
        for _ in 0..<60 where !wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(wakeEngine.isPlaybackSuppressed())
        transport.close()
        for _ in 0..<80 where wakeEngine.isPlaybackSuppressed() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!wakeEngine.isPlaybackSuppressed())

        // stopAll() also guarantees playbackActive == false
        wakeEngine.setPlaybackActive(true)
        controller.realtimeHub.stopAll()
        #expect(!wakeEngine.isPlaybackSuppressed())

        // Verify all 4 audit entries persisted with zero secret leakage
        try await Task.sleep(for: .milliseconds(80))
        let audits = await auditStore.list(limit: 20)
        #expect(audits.count == 4)
        #expect(audits.allSatisfy { $0.source == .iphone && $0.route == .realtime && $0.outbound == .cloud })
        #expect(audits.allSatisfy { !$0.summary.contains("sk-secret1234567890abcdef") })
        #expect(audits.contains { $0.verified && !$0.canceled && $0.summary.contains("不会念出密钥") })
        #expect(audits.contains { $0.canceled && !$0.verified })
        #expect(audits.contains { !$0.canceled && !$0.verified && $0.summary.contains("上游临时故障") })
        #expect(audits.contains { !$0.canceled && !$0.verified && $0.summary.contains("实时语音连接中断") })
    }

    // MARK: - Part C3: Image Turn & Timer Alert Voice Announcements (Realtime + LocalVoice)

    @Test(.timeLimit(.minutes(1)))
    @MainActor func imageTurnAndTimerAlertSpeakViaLocalVoiceAndRealtime() async throws {
        let (tempDir, cleanDir) = try makeTempDir("voice-announce")
        defer { cleanDir() }
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))

        let router = VisionRouter(
            transport: { _ in
                let json = #"{"choices":[{"message":{"role":"assistant","content":"这是一盒感冒药，每日两次每次一粒。"}}]}"#
                return (Data(json.utf8), 200)
            }
        )
        let controller = Controller(
            hub: nil,
            auditLogStore: auditStore,
            visionRouter: router,
            visionSettings: LocalVisionSettings(
                enabled: true,
                address: "http://127.0.0.1:11434/v1",
                model: "qwen3-vl:4b-instruct",
                preferLocal: true
            )
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.activeMemberRole = .owner

        let tts = RecordingTTSProvider()
        controller.configureLocalSpeech(
            asrMode: .appleOnDevice,
            externalASR: nil,
            ttsMode: .externalOpenAICompatible,
            externalTTS: tts,
            ttsEndpoint: try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        )

        controller.start("127.0.0.1")
        defer { controller.stop() }
        for _ in 0..<60 where controller.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pair = try #require(controller.pairing)
        let phone = PersistentClient()
        defer { phone.disconnect() }
        var events = [StreamEvent]()
        var audioChunks = [Data]()
        phone.onEvent = { events.append($0) }
        phone.onAudioDown = { audioChunks.append($0) }
        phone.connect(to: pair)
        for _ in 0..<60 where !events.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1A. LocalVoice imageTurn synthesizes 24kHz PCM + turnDone
        let imgTurn = UUID()
        phone.sendControl(.imageTurn(turnID: imgTurn, question: "这盒药怎么吃", jpeg: makeFakeJPEG()))
        for _ in 0..<100 where !events.contains(where: { if case .turnDone(let id, _) = $0 { return id == imgTurn }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!audioChunks.isEmpty)
        #expect(tts.spokenTexts.contains(where: { $0.contains("感冒药") }))
        #expect(events.contains(where: { if case .assistantAudioDone(let id) = $0 { return id == imgTurn }; return false }))

        // 1B. LocalVoice notifyTimerAlert sends both turnDone text card and 24kHz PCM audio
        let audioBeforeTimer = audioChunks.count
        events.removeAll()
        controller.realtimeHub.notifyTimerAlert(spoken: "煮面时间到啦，记得关火。", label: "煮面")
        for _ in 0..<80 where audioChunks.count <= audioBeforeTimer {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(events.contains(where: {
            if case .turnDone(_, let fb) = $0 { return (fb.answer ?? fb.message).contains("煮面") }
            return false
        }))
        #expect(audioChunks.count > audioBeforeTimer)
        #expect(tts.spokenTexts.contains(where: { $0.contains("煮面时间到") }))

        // 2. Realtime mode: imageTurn and notifyTimerAlert inject into Realtime session (no duplicate VisionRouter audit)
        let rtTransport = ScriptedRealtimeTransport()
        let rtController = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: tempDir.appendingPathComponent("audit-rt.jsonl")),
            visionRouter: router,
            visionSettings: LocalVisionSettings(
                enabled: true,
                address: "http://127.0.0.1:11434/v1",
                model: "qwen3-vl:4b-instruct",
                preferLocal: true
            )
        )
        rtController.applyDataPolicy(.realtime, allowLAN: false)
        rtController.activeMemberRole = .owner
        rtController.realtimeHub = RealtimeHub(
            controller: rtController,
            metered: false,
            transportFactory: { rtTransport }
        )
        rtController.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "sk-test-fixture")

        rtController.start("127.0.0.1")
        defer { rtController.stop() }
        for _ in 0..<60 where rtController.pairing == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let rtPair = try #require(rtController.pairing)
        let rtPhone = PersistentClient()
        defer { rtPhone.disconnect() }
        var rtEvents = [StreamEvent]()
        rtPhone.onEvent = { rtEvents.append($0) }
        rtPhone.connect(to: rtPair)
        for _ in 0..<60 where !rtEvents.contains(where: { if case .ready = $0 { return true }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        let rtImgTurn = UUID()
        rtPhone.sendControl(.imageTurn(turnID: rtImgTurn, question: "这是什么药", jpeg: makeFakeJPEG()))
        for _ in 0..<100 where !rtTransport.sentMessages.contains(where: { $0.contains("感冒药") }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rtTransport.sentMessages.contains(where: { $0.contains("感冒药") }))
        rtTransport.push(#"{"type":"response.output_audio_transcript.delta","response_id":"ri1","delta":"这是感冒药，一天两次每次一粒。"}"#)
        rtTransport.push(#"{"type":"response.done","response":{"id":"ri1","status":"completed","output":[]}}"#)
        for _ in 0..<80 where !rtEvents.contains(where: { if case .turnDone(let id, _) = $0 { return id == rtImgTurn }; return false }) {
            try await Task.sleep(for: .milliseconds(25))
        }

        // VisionRouter logged once; RealtimeHub finalizeTurn must not duplicate it
        try await Task.sleep(for: .milliseconds(80))
        let rtAudits = await rtController.auditLogStore.list(limit: 10)
        #expect(rtAudits.count == 1)

        // Realtime notifyTimerAlert injects spoken prompt when idle
        rtController.realtimeHub.notifyTimerAlert(spoken: "关火提醒到点啦", label: "关火")
        for _ in 0..<80 where !rtTransport.sentMessages.contains(where: { $0.contains("关火提醒到点啦") }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rtTransport.sentMessages.contains(where: { $0.contains("关火提醒到点啦") }))
    }

    // MARK: - Part C4 & C5: VisionRouter Inspect Screen + Unified Member Role Guardrails

    @Test(.timeLimit(.minutes(1)))
    @MainActor func realtimeHubInspectScreenUsesVisionRouterAndEnforcesUnifiedMemberRoleGuardrails() async throws {
        let (tempDir, cleanDir) = try makeTempDir("vision-roles")
        defer { cleanDir() }
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        let vaultInbox = tempDir.appendingPathComponent("inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultInbox, withIntermediateDirectories: true)
        let vaultRead = tempDir.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultRead, withIntermediateDirectories: true)
        try "客厅空调滤网每季度清洗一次".write(to: vaultRead.appendingPathComponent("home.md"), atomically: true, encoding: .utf8)

        let captureCounter = LockedBox(0)
        let router = VisionRouter(
            transport: { _ in
                let json = #"{"choices":[{"message":{"role":"assistant","content":"浏览器当前打开了 Home Assistant 和本地文档。"}}]}"#
                return (Data(json.utf8), 200)
            },
            screenCapture: {
                captureCounter.modify { $0 += 1 }
                return makeFakeJPEG()
            }
        )

        let mockMCP = MockMCPTransport(tools: [
            ["name": "get_weather", "description": "查询天气", "annotations": ["readOnlyHint": true]],
            ["name": "delete_file", "description": "删除文件", "annotations": ["readOnlyHint": false]]
        ])
        let mcpRegistry = MCPRegistry(
            configs: [MCPServerConfig(
                id: "srv1",
                name: "home-tools",
                transport: .http(url: "http://127.0.0.1:19999/mcp", headers: [:]),
                enabled: true,
                readOnlyOnly: false
            )],
            policy: .local,
            allowLAN: false,
            transportOverride: { _ in mockMCP }
        )

        let vault = LocalKnowledgeVault(config: KnowledgeVaultConfig(
            enabled: true,
            rootPath: tempDir.path,
            allowedReadSubdirs: ["notes"],
            inboxSubdir: "inbox"
        ))

        let controller = Controller(
            hub: nil,
            auditLogStore: auditStore,
            visionRouter: router,
            visionSettings: LocalVisionSettings(
                enabled: true,
                address: "http://127.0.0.1:11434/v1",
                model: "qwen3-vl:4b-instruct",
                preferLocal: true
            )
        )
        controller.knowledgeVault = vault
        controller.mcpRegistry = mcpRegistry
        // Deliberately keep cloudVision = false & desktopEnabled = false to prove inspect_screen uses VisionRouter!
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.desktopEnabled = false
        #expect(!controller.cloudVision)

        // 1. Child / Guest blocked across Mac, Desktop inspect_screen, Vault write, and MCP write
        for role in [FamilyRole.child, FamilyRole.guest] {
            controller.activeMemberRole = role

            let macOut = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "m1", name: "mac_control", arguments: #"{"action":"system_status"}"#),
                turnID: UUID()
            )
            #expect(macOut.contains(FamilyRole.restrictedActionPrompt))

            let inspectBlocked = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "v1", name: "desktop_task", arguments: #"{"task":"inspect_screen","argument":"看看屏幕开了什么"}"#),
                turnID: UUID()
            )
            #expect(inspectBlocked.contains(FamilyRole.restrictedActionPrompt))
            #expect(captureCounter.get() == 0)

            let vaultReadOut = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "vr1", name: "vault_notes", arguments: #"{"action":"search","query":"空调"}"#),
                turnID: UUID()
            )
            #expect(vaultReadOut.contains(#""ok":true"#))

            let vaultWriteBlocked = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "vw1", name: "vault_notes", arguments: #"{"action":"append_inbox","title":"测试","content":"内容"}"#),
                turnID: UUID()
            )
            #expect(vaultWriteBlocked.contains(FamilyRole.restrictedActionPrompt))

            let mcpReadOut = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "mr1", name: "mcp_tool", arguments: #"{"action":"call","server":"home-tools","tool":"get_weather"}"#),
                turnID: UUID()
            )
            #expect(mcpReadOut.contains(#""ok":true"#))

            let mcpWriteBlocked = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "mw1", name: "mcp_tool", arguments: #"{"action":"call","server":"home-tools","tool":"delete_file"}"#),
                turnID: UUID()
            )
            #expect(mcpWriteBlocked.contains(FamilyRole.restrictedActionPrompt))
        }
        #expect(!mockMCP.invokedToolNames.contains("delete_file"))

        // 2. Owner calling desktop_task(inspect_screen) succeeds via VisionRouter even with cloudVision=false
        controller.activeMemberRole = .owner
        let inspectStarted = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "v2", name: "desktop_task", arguments: #"{"task":"inspect_screen","argument":"看看浏览器开了哪些网站"}"#),
            turnID: UUID()
        )
        #expect(inspectStarted.contains(#""status":"started""#))

        for _ in 0..<100 where captureCounter.get() == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(captureCounter.get() == 1)

        // Wait for audit write and assert zero base64 image data leaked into audit log
        try await Task.sleep(for: .milliseconds(100))
        let audits = await auditStore.list(limit: 20)
        #expect(audits.contains { $0.summary.contains("浏览器") && $0.outbound == .none })
        #expect(audits.allSatisfy { !$0.summary.contains("base64") && !$0.summary.contains("/9j/") })
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
}
