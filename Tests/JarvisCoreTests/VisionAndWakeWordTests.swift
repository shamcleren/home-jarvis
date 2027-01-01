import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

// MARK: - Synthetic Test Helpers (Zero Real Hardware / Zero Keychain / Zero Public Network)

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
    func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
}

private struct MockLocalASR: LocalASRProvider {
    let reply: String
    let callCount = LockedBox(0)

    func transcribe(pcm16k: Data, language: String) async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: language, prompt: nil)
    }

    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String {
        callCount.modify { $0 += 1 }
        return reply
    }

    func probe() async throws -> String { "ok" }
}

/// Generates synthetic 16 kHz mono Int16 LE PCM with controlled amplitude (0.0 = silence, 0.3 = speech).
private func makeSyntheticPCM16k(durationMs: Int, amplitude: Double) -> Data {
    let sampleCount = max(1, (SatelliteAudio.satelliteSampleRate * durationMs) / 1000)
    var data = Data(capacity: sampleCount * 2)
    let clampedAmp = max(0.0, min(1.0, amplitude))
    for i in 0..<sampleCount {
        let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(SatelliteAudio.satelliteSampleRate)
        let sample = Int16((sin(phase) * clampedAmp * 32767.0).rounded())
        var le = sample.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    return data
}

/// Minimal valid synthetic JPEG-like bytes for unit tests without touching camera/screen hardware.
private func makeSyntheticJPEG(size: Int = 256) -> Data {
    var bytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
    if size > 6 {
        bytes.append(Data(repeating: 0x42, count: size - 6))
    }
    bytes.append(contentsOf: [0xFF, 0xD9])
    return bytes
}

private func makeTempAuditURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("jarvis-v047-\(name)-\(UUID().uuidString).jsonl")
}

// MARK: - 1. VisionRouter & Multimodal OpenAI-Compatible Protocol Tests

@Test func visionRouterLocalPolicyBlocksPublicVisionURLWithZeroOutboundRequests() async throws {
    let transportCalls = LockedBox(0)
    let router = VisionRouter(transport: { _ in
        transportCalls.modify { $0 += 1 }
        return (Data(), 200)
    })
    let settings = LocalVisionSettings(
        enabled: true,
        address: "https://api.openai.com/v1",
        model: "gpt-4o-mini",
        preferLocal: true
    )

    var blocked = false
    do {
        _ = try await router.analyze(
            question: "这张图里是什么药",
            jpeg: makeSyntheticJPEG(),
            scene: .phonePhoto,
            policy: .local,
            allowLAN: false,
            localSettings: settings
        )
    } catch {
        blocked = true
        #expect(error.localizedDescription.contains("本地数据策略"))
    }
    #expect(blocked)
    #expect(transportCalls.get() == 0)
}

@Test func visionRouterLocalPolicyUnconfiguredReturnsGentleMandarinPrompt() async throws {
    let transportCalls = LockedBox(0)
    let auditURL = makeTempAuditURL("unconfigured")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let router = VisionRouter(transport: { _ in
        transportCalls.modify { $0 += 1 }
        return (Data(), 200)
    })

    let result = try await router.analyze(
        question: "帮我看看这个报错",
        jpeg: makeSyntheticJPEG(),
        scene: .phonePhoto,
        policy: .local,
        localSettings: LocalVisionSettings(enabled: false),
        auditStore: auditStore
    )

    #expect(transportCalls.get() == 0)
    #expect(result.route == .fastPath)
    #expect(result.outbound == .none)
    #expect(result.answer == VisionRouter.localUnconfiguredPrompt)
    let entries = await auditStore.list()
    #expect(entries.count == 1)
    #expect(entries[0].outbound == .none)
}

@Test func visionRouterLocalLoopbackMultimodalImageURLAndAuditNeverLogsBase64() async throws {
    let capturedBody = LockedBox<Data?>(nil)
    let capturedURL = LockedBox<String?>(nil)
    let auditURL = makeTempAuditURL("local-vision")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let router = VisionRouter(transport: { req in
        capturedURL.set(req.url?.absoluteString)
        capturedBody.set(req.httpBody)
        let replyJSON = """
        {"choices":[{"message":{"role":"assistant","content":"这是一盒布洛芬缓释胶囊，成人每次一粒，饭后温水服用。"}}]}
        """
        return (Data(replyJSON.utf8), 200)
    })

    let jpeg = makeSyntheticJPEG(size: 320)
    let base64Snippet = jpeg.base64EncodedString().prefix(24)

    let result = try await router.analyze(
        question: "这个药怎么吃？",
        jpeg: jpeg,
        scene: .phonePhoto,
        policy: .local,
        localSettings: LocalVisionSettings(
            enabled: true,
            address: "http://127.0.0.1:11434/v1",
            model: "qwen3-vl:4b-instruct",
            preferLocal: true
        ),
        memberName: "妈妈",
        auditStore: auditStore
    )

    #expect(capturedURL.get() == "http://127.0.0.1:11434/v1/chat/completions")
    #expect(result.route == .localLLM)
    #expect(result.outbound == .none)
    #expect(result.answer.contains("布洛芬"))

    // Inspect OpenAI-compatible multimodal request structure
    let bodyData = try #require(capturedBody.get())
    let root = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    #expect(root["model"] as? String == "qwen3-vl:4b-instruct")
    let messages = try #require(root["messages"] as? [[String: Any]])
    let userMsg = try #require(messages.last)
    let content = try #require(userMsg["content"] as? [[String: Any]])
    #expect(content.count == 2)
    #expect(content[0]["type"] as? String == "text")
    #expect(content[1]["type"] as? String == "image_url")
    let imageURLDict = try #require(content[1]["image_url"] as? [String: Any])
    let dataURI = try #require(imageURLDict["url"] as? String)
    #expect(dataURI.hasPrefix("data:image/jpeg;base64,"))
    #expect(dataURI.contains(String(base64Snippet)))

    // Verify audit log contains route/outbound and ZERO base64 image content
    let entries = await auditStore.list()
    #expect(entries.count == 1)
    #expect(entries[0].route == .localLLM)
    #expect(entries[0].outbound == .none)
    #expect(entries[0].memberName == "妈妈")
    #expect(!entries[0].summary.contains("data:image"))
    #expect(!entries[0].summary.contains(String(base64Snippet)))

    let rawDisk = try String(contentsOf: auditURL, encoding: .utf8)
    #expect(!rawDisk.contains("data:image"))
    #expect(!rawDisk.contains(String(base64Snippet)))
}

@Test func visionRouterRejectsOversizedImageBeforeNetworkCall() async throws {
    let transportCalls = LockedBox(0)
    let router = VisionRouter(transport: { _ in
        transportCalls.modify { $0 += 1 }
        return (Data(), 200)
    })

    var failed = false
    do {
        _ = try await router.analyze(
            question: "看看这张大图",
            jpeg: Data(repeating: 0xAA, count: 2048),
            scene: .phonePhoto,
            policy: .local,
            localSettings: LocalVisionSettings(enabled: true),
            maxImageBytes: 1024
        )
    } catch {
        failed = true
        #expect(error.localizedDescription.contains("安全上限"))
    }
    #expect(failed)
    #expect(transportCalls.get() == 0)
}

@Test func visionRouterHybridRoutesToCloudWhenPreferredAndEnabled() async throws {
    let cloudCalls = LockedBox(0)
    let router = VisionRouter(
        cloudVisionOverride: { question, _ in
            cloudCalls.modify { $0 += 1 }
            return "云端识别结果：\(question)"
        }
    )

    let result = try await router.analyze(
        question: "冰箱里有哪些食材",
        jpeg: makeSyntheticJPEG(),
        scene: .phonePhoto,
        policy: .hybrid,
        localSettings: LocalVisionSettings(enabled: true, preferLocal: false),
        cloudVisionEnabled: true
    )

    #expect(cloudCalls.get() == 1)
    #expect(result.route == .cloud)
    #expect(result.outbound == .cloud)
    #expect(result.answer.contains("云端识别结果"))
}

@Test func visionRouterMacScreenCaptureBlocksChildAndGuestButAllowsOwner() async throws {
    let captureCount = LockedBox(0)
    let auditURL = makeTempAuditURL("screen-role")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let router = VisionRouter(
        transport: { _ in
            let json = #"{"choices":[{"message":{"role":"assistant","content":"屏幕显示 Safari 正在播放《三体》第 3 集。"}}]}"#
            return (Data(json.utf8), 200)
        },
        screenCapture: {
            captureCount.modify { $0 += 1 }
            return makeSyntheticJPEG()
        }
    )

    let settings = LocalVisionSettings(
        enabled: true,
        address: "http://127.0.0.1:11434/v1",
        model: "qwen3-vl:4b-instruct"
    )

    // Child and guest must be blocked BEFORE any screenshot capture
    for role in [FamilyRole.child, FamilyRole.guest] {
        let denied = try await router.inspectMacScreen(
            question: "看看电脑屏幕上在播什么",
            memberRole: role,
            memberName: role.shortLabel,
            policy: .local,
            localSettings: settings,
            auditStore: auditStore
        )
        #expect(denied.warning == true)
        #expect(denied.answer == FamilyRole.restrictedActionPrompt)
    }
    #expect(captureCount.get() == 0)

    // Owner is allowed and receives the local vision answer
    let allowed = try await router.inspectMacScreen(
        question: "看看电脑屏幕上在播什么",
        memberRole: .owner,
        memberName: "主人",
        policy: .local,
        localSettings: settings,
        auditStore: auditStore
    )
    #expect(captureCount.get() == 1)
    #expect(allowed.warning == false)
    #expect(allowed.route == .localLLM)
    #expect(allowed.outbound == .none)
    #expect(allowed.answer.contains("三体"))

    // Intent classifier sanity check
    #expect(VisionRouter.isMacScreenInspectIntent("看看电脑屏幕上现在报什么错"))
    #expect(VisionRouter.isMacScreenInspectIntent("帮我看看屏幕上在播什么"))
    #expect(!VisionRouter.isMacScreenInspectIntent("把客厅灯打开"))
    #expect(!VisionRouter.isMacScreenInspectIntent("今天天气怎么样"))
}

// MARK: - 2. JarvisLink Backward-Compatible Multimodal Protocol Tests

@Test func jarvisLinkImageQuestionAndStreamControlRoundTripBackwardCompatible() throws {
    let sampleJPEG = makeSyntheticJPEG(size: 128)
    let turnID = UUID()

    // New Request.imageQuestion round-trip
    let req = Request.imageQuestion(question: "这个报错码是什么意思", jpeg: sampleJPEG)
    let reqData = try JSONEncoder().encode(req)
    let decodedReq = try JSONDecoder().decode(Request.self, from: reqData)
    if case .imageQuestion(let q, let data) = decodedReq {
        #expect(q == "这个报错码是什么意思")
        #expect(data == sampleJPEG)
    } else {
        Issue.record("Expected Request.imageQuestion")
    }

    // Legacy Request cases remain 100% compatible
    let legacyTextData = try JSONEncoder().encode(Request.text("客厅灯开着吗"))
    let decodedLegacy = try JSONDecoder().decode(Request.self, from: legacyTextData)
    if case .text(let s) = decodedLegacy {
        #expect(s == "客厅灯开着吗")
    } else {
        Issue.record("Expected legacy Request.text")
    }

    // New StreamControl.imageTurn via StreamFrame wireData round-trip
    let ctrl = StreamControl.imageTurn(turnID: turnID, question: "帮我看下药品说明", jpeg: sampleJPEG)
    let frame = try StreamFrame.control(ctrl)
    let wire = frame.encode()
    let restoredFrame = try #require(StreamFrame(wireData: wire))
    #expect(restoredFrame.decodeControl() == ctrl)

    // Legacy StreamControl.textTurn remains 100% compatible
    let legacyCtrl = StreamControl.textTurn(turnID: turnID, text: "暂停一下")
    let legacyFrame = try StreamFrame.control(legacyCtrl)
    #expect(StreamFrame(wireData: legacyFrame.encode())?.decodeControl() == legacyCtrl)
}

// MARK: - 3. WakeWordEngine Offline Detection, State Machine, Echo Suppression & VAD Tests

@Test func wakeWordEngineMatchesDefaultAndHomophonesAndStripsPrefix() {
    let engine = WakeWordEngine(config: WakeWordConfig(enabled: true))
    let now = Date()

    #expect(engine.evaluateTranscript("嘿 Jarvis，客厅灯开着吗", now: now) == .command("客厅灯开着吗"))
    #expect(engine.evaluateTranscript("Hey Jarvis, 把音量调小一点", now: now) == .command("把音量调小一点"))
    #expect(engine.evaluateTranscript("黑贾维斯，现在几点了", now: now) == .command("现在几点了"))
    #expect(engine.evaluateTranscript("嘿加维斯 暂停一下", now: now) == .command("暂停一下"))
    #expect(engine.evaluateTranscript("小贾，提醒我十分钟后关火", now: now) == .command("提醒我十分钟后关火"))
    #expect(engine.evaluateTranscript("你好 Jarvis，打开卧室灯", now: now) == .command("打开卧室灯"))
    #expect(engine.state(at: now) == .idle)
}

@Test func wakeWordEngineStandaloneWakeEntersListeningAndTimesOutToIdle() {
    let engine = WakeWordEngine(config: WakeWordConfig(enabled: true, commandTimeoutSeconds: 8.0))
    let t0 = Date(timeIntervalSince1970: 1_000)

    let ack = engine.evaluateTranscript("嘿 Jarvis", now: t0)
    if case .wakeAcknowledged = ack {
        // Expected
    } else {
        Issue.record("Expected .wakeAcknowledged, got \(ack)")
    }
    if case .listeningCommand(let expires) = engine.state(at: t0.addingTimeInterval(2)) {
        #expect(expires == t0.addingTimeInterval(8))
    } else {
        Issue.record("Expected .listeningCommand state")
    }

    // Follow-up command within 8s succeeds without repeating wake word
    #expect(engine.evaluateTranscript("打开客厅灯", now: t0.addingTimeInterval(3)) == .command("打开客厅灯"))
    #expect(engine.state(at: t0.addingTimeInterval(3)) == .idle)

    // Wake again, then let 8s timeout expire -> automatically returns to idle
    _ = engine.evaluateTranscript("小贾", now: t0.addingTimeInterval(10))
    let timeoutEvent = engine.checkTimeout(now: t0.addingTimeInterval(18.5))
    #expect(timeoutEvent == .timeoutReturnedToIdle)
    #expect(engine.state(at: t0.addingTimeInterval(18.5)) == .idle)

    // Normal chat after timeout must NOT trigger
    #expect(engine.evaluateTranscript("今天晚饭吃什么", now: t0.addingTimeInterval(19)) == .ignored)
}

@Test func wakeWordEngineZeroFalseTriggersOnNormalChat() {
    let engine = WakeWordEngine(config: WakeWordConfig(enabled: true))
    let now = Date()

    let chatSamples = [
        "今天天气真不错",
        "晚饭想吃西红柿炒鸡蛋",
        "把电视声音调小一点",
        "明天早上七点要出门",
        "刚才电影演得真精彩"
    ]
    for sample in chatSamples {
        #expect(engine.evaluateTranscript(sample, now: now) == .ignored)
    }
    #expect(engine.state(at: now) == .idle)
}

@Test func wakeWordEnginePlaybackAndCooldownSuppressionPreventsSelfWake() {
    let engine = WakeWordEngine(config: WakeWordConfig(enabled: true, playbackCooldownMs: 600))
    let t0 = Date(timeIntervalSince1970: 2_000)

    // Start TTS playback: PCM and transcripts must be dropped
    engine.setPlaybackActive(true, now: t0)
    #expect(engine.state(at: t0) == .suppressed)
    #expect(engine.processPCM16k(makeSyntheticPCM16k(durationMs: 300, amplitude: 0.4), now: t0) == nil)
    #expect(engine.evaluateTranscript("嘿 Jarvis，打开客厅灯", now: t0) == .ignored)

    // End TTS playback: still suppressed during 600ms cooldown
    let tEnd = t0.addingTimeInterval(1.0)
    engine.setPlaybackActive(false, now: tEnd)
    #expect(engine.state(at: tEnd.addingTimeInterval(0.2)) == .suppressed)
    #expect(engine.processPCM16k(makeSyntheticPCM16k(durationMs: 300, amplitude: 0.4), now: tEnd.addingTimeInterval(0.3)) == nil)
    #expect(engine.evaluateTranscript("嘿 Jarvis，打开客厅灯", now: tEnd.addingTimeInterval(0.4)) == .ignored)

    // After cooldown expires (> 600ms): normal detection resumes cleanly
    let tAfter = tEnd.addingTimeInterval(0.7)
    #expect(engine.state(at: tAfter) == .idle)
    #expect(engine.evaluateTranscript("嘿 Jarvis，打开客厅灯", now: tAfter) == .command("打开客厅灯"))
}

@Test func wakeWordEngineEnergyVADFiltersSilenceAndSegmentsSpeech() {
    let engine = WakeWordEngine(config: WakeWordConfig(
        enabled: true,
        vadEnergyThreshold: 0.02,
        silenceTailMs: 400,
        minSpeechMs: 200
    ))
    let now = Date()

    // Pure silence never emits a segment
    for _ in 0..<5 {
        let seg = engine.processPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.001), now: now)
        #expect(seg == nil)
    }

    // Active speech chunks buffer up without premature emission
    #expect(engine.processPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.25), now: now) == nil)
    #expect(engine.processPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.25), now: now) == nil)

    // Trailing silence below threshold emits segmented speech once silenceTailMs is reached
    #expect(engine.processPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.001), now: now) == nil)
    let emitted = engine.processPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.001), now: now)
    #expect(emitted != nil)
    #expect((emitted?.count ?? 0) >= 400 * WakeWordEngine.bytesPerMillisecond)
}

// MARK: - 4. End-to-End Satellite Mic -> WakeWordEngine -> Controller Offline Closed Loop

@Test @MainActor func satelliteMicToWakeWordToControllerOfflineEndToEndZeroCloudOutbound() async throws {
    let auditURL = makeTempAuditURL("satellite-e2e")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let mediaActions = LockedBox<[Tool]>([])
    let controller = Controller(
        hub: nil,
        media: { call, _ in
            mediaActions.modify { $0.append(call.action) }
            return "已暂停播放"
        },
        auditLogStore: auditStore,
        wakeWordConfig: WakeWordConfig(enabled: false)
    )
    controller.applyDataPolicy(.local, allowLAN: false)
    // Verify default config never silently enables far-field mic
    #expect(controller.wakeWordConfig.enabled == false)

    let engine = WakeWordEngine(config: WakeWordConfig(
        enabled: true,
        vadEnergyThreshold: 0.02,
        silenceTailMs: 300,
        minSpeechMs: 150,
        playbackCooldownMs: 600
    ))
    let mockASR = MockLocalASR(reply: "嘿 Jarvis，暂停一下")

    let loop = SatelliteWakeLoop(
        engine: engine,
        asr: mockASR,
        onCommand: { command in
            let fb = await controller.handle(.conversation(command), auditSource: .mac)
            return fb.answer ?? fb.message
        }
    )

    let now = Date()
    // 1. Idle silence -> 0 ASR calls
    #expect(try await loop.ingestPCM16k(makeSyntheticPCM16k(durationMs: 200, amplitude: 0.0005), now: now) == nil)
    #expect(mockASR.callCount.get() == 0)

    // 2. Speech + trailing silence -> ASR runs once -> strips wake prefix -> executes local media pause
    #expect(try await loop.ingestPCM16k(makeSyntheticPCM16k(durationMs: 250, amplitude: 0.30), now: now) == nil)
    let event = try await loop.ingestPCM16k(makeSyntheticPCM16k(durationMs: 350, amplitude: 0.0005), now: now)

    #expect(event == .command("暂停一下"))
    #expect(mockASR.callCount.get() == 1)
    #expect(mediaActions.get() == [.pause])

    // 3. Verify audit recorded zero cloud outbound
    try await Task.sleep(for: .milliseconds(50))
    let stats = await auditStore.stats()
    #expect(stats.total >= 1)
    #expect(stats.cloudOutboundCount == 0)
}

@Test @MainActor func controllerImageQuestionAndScreenInspectRespectRoleAndDataPolicy() async throws {
    let auditURL = makeTempAuditURL("controller-vision")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let captureCount = LockedBox(0)
    let router = VisionRouter(
        transport: { _ in
            let json = #"{"choices":[{"message":{"role":"assistant","content":"洗衣机显示 E4，表示进水超时，请检查水龙头是否打开。"}}]}"#
            return (Data(json.utf8), 200)
        },
        screenCapture: {
            captureCount.modify { $0 += 1 }
            return makeSyntheticJPEG()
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

    // 1. iPhone photo question via Controller
    let photoReply = await controller.handle(
        .imageQuestion(question: "洗衣机这个报错码是什么意思", jpeg: makeSyntheticJPEG()),
        auditSource: .iphone
    )
    #expect(photoReply.warning != true)
    #expect((photoReply.answer ?? photoReply.message).contains("E4"))

    // 2. Child role attempting Mac screen inspection -> denied with 0 captures
    controller.setActiveMember(FamilyMember(name: "小明", role: .child))
    let childReply = await controller.handle(.text("看看电脑屏幕上现在报什么错"))
    #expect(childReply.warning == true)
    #expect((childReply.answer ?? childReply.message) == FamilyRole.restrictedActionPrompt)
    #expect(captureCount.get() == 0)

    // 3. Owner role attempting Mac screen inspection -> succeeds
    controller.setActiveMember(FamilyMember(name: "爸爸", role: .owner))
    let ownerReply = await controller.handle(.text("看看电脑屏幕上现在报什么错"))
    #expect(ownerReply.warning != true)
    #expect(captureCount.get() == 1)

    let stats = await auditStore.stats()
    #expect(stats.cloudOutboundCount == 0)
}

@Test @MainActor func visionRouterMatchesColloquialBrowserAndDesktopPhrasesWithASRNormalizationAndPolicyGates() async throws {
    // Regression 5: ASR homophone "流染器" -> "浏览器" & natural desktop/browser/app inspection phrasings
    #expect(VisionRouter.isMacScreenInspectIntent("看下我流染器上面开了那些网站"))
    #expect(VisionRouter.isMacScreenInspectIntent("看下我浏览器上面开了哪些网站"))
    #expect(VisionRouter.isMacScreenInspectIntent("看看我电脑上开了什么"))
    #expect(VisionRouter.isMacScreenInspectIntent("看看我桌面上开了什么"))
    #expect(VisionRouter.isMacScreenInspectIntent("帮我看下屏幕上和窗口里的内容"))
    #expect(VisionRouter.isMacScreenInspectIntent("看下我刚才打开的网页"))
    #expect(VisionRouter.isMacScreenInspectIntent("看下我刚才打开的应用"))

    // Conservative negatives: must NOT false-trigger on pure app launches, negations, home control, or unknown abbreviations
    #expect(!VisionRouter.isMacScreenInspectIntent("打开浏览器"))
    #expect(!VisionRouter.isMacScreenInspectIntent("打开 Safari"))
    #expect(!VisionRouter.isMacScreenInspectIntent("别看我的浏览器"))
    #expect(!VisionRouter.isMacScreenInspectIntent("Mac mini 现在状态怎么样"))
    #expect(!VisionRouter.isMacScreenInspectIntent("帮我重启一下 Mac mini"))
    #expect(!VisionRouter.isMacScreenInspectIntent("把客厅灯关了"))
    #expect(!VisionRouter.isMacScreenInspectIntent("请看我的O卡!"))

    // End-to-end Controller test: 「看下我流染器上面开了那些网站」
    let captureCount = LockedBox(0)
    let capturedPrompt = LockedBox<String?>(nil)
    let auditURL = makeTempAuditURL("browser-homophone")
    defer { try? FileManager.default.removeItem(at: auditURL) }
    let auditStore = AuditLogStore(fileURL: auditURL)

    let router = VisionRouter(
        transport: { req in
            if let body = req.httpBody,
               let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let messages = root["messages"] as? [[String: Any]],
               let content = messages.last?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String {
                capturedPrompt.set(text)
            }
            let json = #"{"choices":[{"message":{"role":"assistant","content":"浏览器当前打开了 GitHub 和 Home Assistant 两个网页。"}}]}"#
            return (Data(json.utf8), 200)
        },
        screenCapture: {
            captureCount.modify { $0 += 1 }
            return makeSyntheticJPEG()
        }
    )

    // 1. Local mode with local vision UNCONFIGURED -> honest Mandarin prompt BEFORE any screen capture, never empty promise
    let unconfiguredController = Controller(
        auditLogStore: auditStore,
        visionRouter: router,
        visionSettings: LocalVisionSettings(enabled: false)
    )
    unconfiguredController.applyDataPolicy(.local, allowLAN: false)
    unconfiguredController.setActiveMember(FamilyMember(name: "主人", role: .owner))
    let unconfiguredReply = await unconfiguredController.handle(.text("看下我流染器上面开了那些网站"), auditSource: .iphone)
    #expect(unconfiguredReply.warning == true)
    #expect(unconfiguredReply.answer == VisionRouter.localUnconfiguredPrompt)
    #expect(unconfiguredReply.answer?.contains("这就去") != true)
    #expect(captureCount.get() == 0)

    // 2. Child role blocked BEFORE any screen capture even when local vision is configured
    let configuredController = Controller(
        auditLogStore: auditStore,
        visionRouter: router,
        visionSettings: LocalVisionSettings(
            enabled: true,
            address: "http://127.0.0.1:11434/v1",
            model: "qwen3-vl:4b-instruct",
            preferLocal: true
        )
    )
    configuredController.applyDataPolicy(.local, allowLAN: false)
    configuredController.setActiveMember(FamilyMember(name: "宝宝", role: .child))
    let childReply = await configuredController.handle(.text("看下我流染器上面开了那些网站"), auditSource: .iphone)
    #expect(childReply.warning == true)
    #expect(childReply.answer == FamilyRole.restrictedActionPrompt)
    #expect(captureCount.get() == 0)

    // 3. Owner role with local vision configured -> captures screen, normalizes prompt to "浏览器", preserves original ASR in audit
    configuredController.setActiveMember(FamilyMember(name: "主人", role: .owner))
    let ownerReply = await configuredController.handle(.text("看下我流染器上面开了那些网站"), auditSource: .iphone)
    #expect(ownerReply.warning != true)
    #expect(captureCount.get() == 1)
    #expect(ownerReply.answer?.contains("GitHub") == true)
    #expect(!(ownerReply.actions ?? []).isEmpty)
    #expect(capturedPrompt.get()?.contains("浏览器") == true)

    let entries = await auditStore.list(limit: 10)
    let successAudit = try #require(entries.first { $0.verified })
    #expect(successAudit.source == .iphone)
    #expect(successAudit.route == .localLLM)
    #expect(successAudit.outbound == .none)
    #expect(successAudit.summary.contains("流染器"))
    #expect(!successAudit.actionsExecuted.isEmpty)
}
