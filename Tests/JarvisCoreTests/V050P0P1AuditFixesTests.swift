import CoreGraphics
import Foundation
import ImageIO
import JarvisLink
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore

@Suite(.serialized)
struct V050P0P1AuditFixesTests {
    // MARK: - Pure In-Memory Helpers (Zero Host GUI / Zero Keychain / Zero Live Network)

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeTempFileURL(_ tag: String, ext: String = "jsonl") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-v050-\(tag)-\(UUID().uuidString).\(ext)")
    }

    private func makeIsolatedDefaults(_ tag: String) -> UserDefaults {
        let suite = "local.homejarvis.tests.v050.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeSolidPNG(
        width: Int = 64,
        height: Int = 48,
        red: CGFloat = 0.2,
        green: CGFloat = 0.5,
        blue: CGFloat = 0.8
    ) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Problem.message("failed to create CGContext")
        }
        ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else {
            throw Problem.message("failed to create CGImage")
        }
        let buf = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buf as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw Problem.message("failed to create PNG destination")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("failed to finalize PNG")
        }
        return buf as Data
    }

    private func makeSyntheticPCM24k(durationMs: Int = 100) -> Data {
        let sampleCount = max(1, 24_000 * durationMs / 1000)
        var data = Data(capacity: sampleCount * 2)
        for i in 0..<sampleCount {
            let sample = Int16(sin(Double(i) * 0.15) * 12_000.0)
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeDate(hour: Int, minute: Int = 0) -> Date {
        var comps = DateComponents()
        comps.year = 2027
        comps.month = 1
        comps.day = 2
        comps.hour = hour
        comps.minute = minute
        return Calendar.current.date(from: comps) ?? Date()
    }

    // MARK: - 1. [P0] Realtime 问句防误写灯具（审计 #378）

    @Test @MainActor
    func realtimeStatusQuestionsAndNegationsNeverWriteToLights() async throws {
        let haPosts = LockedBox<[String]>([])
        let haGets = LockedBox<[String]>([])
        let hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "test-token",
            verificationDelaysMs: [0]
        ) { req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" {
                haPosts.modify { $0.append(path) }
                return (Data("[]".utf8), 200)
            }
            haGets.modify { $0.append(path) }
            if path.hasSuffix("/light.living") {
                return (Data(#"{"entity_id":"light.living","state":"off","attributes":{}}"#.utf8), 200)
            }
            if path.hasSuffix("/light.bedroom") {
                return (Data(#"{"entity_id":"light.bedroom","state":"on","attributes":{}}"#.utf8), 200)
            }
            return (Data("{}".utf8), 404)
        }

        let auditFile = makeTempFileURL("rt-question-guard")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let controller = Controller(hub: hub, auditLogStore: AuditLogStore(fileURL: auditFile))
        controller.bindings = [
            HomeBinding(name: "客厅灯", entity: "light.living"),
            HomeBinding(name: "卧室灯", entity: "light.bedroom")
        ]

        // Pure status question classifier checks
        #expect(ExecutionPolicy.isPureStatusQuestionUtterance("客厅灯开着吗?"))
        #expect(ExecutionPolicy.isPureStatusQuestionUtterance("客厅灯开着吗？"))
        #expect(ExecutionPolicy.isPureStatusQuestionUtterance("卧室灯关了吗"))
        #expect(ExecutionPolicy.isPureStatusQuestionUtterance("卧室灯关了没"))
        #expect(ExecutionPolicy.isPureStatusQuestionUtterance("现在客厅灯亮着吗"))
        #expect(!ExecutionPolicy.isPureStatusQuestionUtterance("能帮我把客厅灯打开吗？"))
        #expect(!ExecutionPolicy.isPureStatusQuestionUtterance("帮我关一下卧室灯好吗"))

        // Case 1: "客厅灯开着吗?" while Realtime hallucinates op="on" -> 0 HA writes, downgraded to read-only status!
        let turn1 = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("客厅灯开着吗?", turnID: turn1)
        let out1 = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "q-1",
                name: "control_home",
                arguments: #"{"operations":[{"op":"on","device":"客厅灯"}]}"#
            ),
            turnID: turn1
        )
        #expect(haPosts.get().isEmpty, "Pure status question must produce 0 HA writes")
        #expect(out1.contains(#""downgraded_to_status":true"#))
        #expect(out1.contains(#""op":"status""#))
        #expect(out1.contains("客厅灯已关"))

        // Case 2: "卧室灯关了吗" while Realtime hallucinates op="off" -> 0 HA writes, returns real status!
        let turn2 = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("卧室灯关了吗", turnID: turn2)
        let out2 = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "q-2",
                name: "control_home",
                arguments: #"{"operations":[{"op":"off","device":"卧室灯"}]}"#
            ),
            turnID: turn2
        )
        #expect(haPosts.get().isEmpty, "Status question '卧室灯关了吗' must produce 0 HA writes")
        #expect(out2.contains(#""downgraded_to_status":true"#))
        #expect(out2.contains("卧室灯已开"))

        // Case 3: "先别开客厅灯" while Realtime hallucinates op="on" -> 0 HA writes, suppressed!
        let turn3 = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("先别开客厅灯", turnID: turn3)
        let out3 = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "q-3",
                name: "control_home",
                arguments: #"{"operations":[{"op":"on","device":"客厅灯"}]}"#
            ),
            turnID: turn3
        )
        #expect(haPosts.get().isEmpty, "Negated utterance '先别开客厅灯' must produce 0 HA writes")
        #expect(out3.contains(#""suppressed":true"#))

        // Case 4: Hypothetical "如果客厅灯关着就帮我打开" -> 0 HA writes, suppressed!
        let turn4 = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("如果客厅灯关着就帮我打开", turnID: turn4)
        let out4 = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "q-4",
                name: "control_home",
                arguments: #"{"operations":[{"op":"on","device":"客厅灯"}]}"#
            ),
            turnID: turn4
        )
        #expect(haPosts.get().isEmpty, "Hypothetical utterance must produce 0 HA writes")
        #expect(out4.contains(#""suppressed":true"#))
        #expect(haGets.get().count >= 2)
    }

    // MARK: - 2. [P0] 语音播报通道规范 + 防并发 HTTP 500（审计 #366/#368/#376/#382）

    @Test @MainActor
    func speakerAnnounceEnforcesExplicitBroadcastIntentAndSerializesHomePodCalls() async throws {
        let speaker = HomeBinding(name: "客厅音箱", entity: "media_player.living_room_homepod")
        let daytime = makeDate(hour: 14, minute: 0)

        // (a) Everyday Q&A, sketch casting, camera look, playback failure -> MUST BE DENIED!
        for everydayUtterance in [
            "在 Mac 上画张客厅涂鸦投屏",
            "拍张客厅照片发给我看看",
            "客厅灯开着吗？",
            "优酷还没播起来怎么办",
            "今天天气怎么样",
            ""
        ] {
            let decision = ExecutionPolicy.evaluateSpeakerAnnounce(
                message: "已经处理好了",
                targetQuery: "客厅音箱",
                utterance: everydayUtterance,
                bindings: [speaker],
                defaultSpeakerEntityID: speaker.entity,
                quietHours: QuietHours(enabled: false),
                now: daytime,
                memberRole: .owner
            )
            if case .deny = decision {
                // Expected!
            } else {
                Issue.record("Everyday utterance '\(everydayUtterance)' must NOT trigger speaker_announce")
            }
        }

        // (b) Explicit broadcast request -> ALLOWED!
        let explicitCall = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "大家出来吃饭啦",
            targetQuery: "客厅音箱",
            utterance: "用客厅音箱喊大家吃饭",
            bindings: [speaker],
            defaultSpeakerEntityID: speaker.entity,
            quietHours: QuietHours(enabled: false),
            now: daytime,
            memberRole: .owner
        )
        guard case .allow(_, let approved1) = explicitCall else {
            Issue.record("Explicit '用客厅音箱喊大家吃饭' must be allowed")
            return
        }

        // (c) Internal timer trigger (`isTimerTriggered: true`) -> ALLOWED even without broadcast keywords!
        let timerDecision = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "关火时间到了",
            targetQuery: "",
            utterance: "提醒到期：关火",
            bindings: [speaker],
            defaultSpeakerEntityID: speaker.entity,
            quietHours: QuietHours(enabled: false),
            now: daytime,
            memberRole: .owner,
            isTimerTriggered: true
        )
        guard case .allow(_, let approvedTimer) = timerDecision else {
            Issue.record("Timer-triggered speaker announcement must be allowed")
            return
        }

        // (d) RealtimeHub denies rogue speaker_announce on photo/sketch turns & instructions clarify channel rule
        let auditFile = makeTempFileURL("rt-speaker-channel")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let haCalled = LockedBox(0)
        let mockHub = try HomeHub(address: "http://127.0.0.1:8123", key: "token", announcementMinGapMs: 0) { _ in
            haCalled.modify { $0 += 1 }
            return (Data("[]".utf8), 200)
        }
        let controller = Controller(hub: mockHub, auditLogStore: AuditLogStore(fileURL: auditFile))
        controller.bindings = [speaker]
        controller.defaultAnnouncementSpeakerEntityID = speaker.entity
        controller.announcementClock = { daytime }
        controller.announcementRouteResolver = { _, _ in "127.0.0.1" }
        controller.announcementTTSOverride = { _ in self.makeSyntheticPCM24k() }

        let instructions = controller.realtimeHub.buildInstructions()
        #expect(instructions.contains("哪里问、哪里答"))
        #expect(instructions.contains("不要误广播"))

        let rogueTurn = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("帮我画一张客厅涂鸦投到 Mac 屏幕", turnID: rogueTurn)
        let rogueOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "ann-rogue",
                name: CompatibleBrain.speakerAnnounceToolName,
                arguments: #"{"message":"涂鸦已经投屏好了","target":"客厅音箱"}"#
            ),
            turnID: rogueTurn
        )
        #expect(rogueOut.contains(#""denied":true"#))
        #expect(haCalled.get() == 0)

        // (e) Two concurrent/back-to-back announcements on the same HomePod MUST serialize cleanly (peak concurrency == 1, 0 HTTP 500)!
        let activeInFlight = LockedBox(0)
        let peakInFlight = LockedBox(0)
        let collisionErrors = LockedBox(0)
        let callOrder = LockedBox<[String]>([])

        let serialHub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "token",
            announcementMinGapMs: 80
        ) { req in
            let body = try #require(req.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let mediaURL = obj["media_content_id"] as? String ?? ""

            var collided = false
            activeInFlight.modify { c in
                c += 1
                peakInFlight.modify { p in if c > p { p = c } }
                if c > 1 { collided = true }
            }
            callOrder.modify { $0.append("start:\(mediaURL)") }
            defer {
                callOrder.modify { $0.append("end:\(mediaURL)") }
                activeInFlight.modify { $0 -= 1 }
            }
            if collided {
                collisionErrors.modify { $0 += 1 }
                return (Data(#"{"message":"HomePod busy"}"#.utf8), 500)
            }
            try await Task.sleep(for: .milliseconds(160))
            return (Data("[]".utf8), 200)
        }

        let url1 = URL(string: "http://127.0.0.1:50001/clip/first.wav")!
        let url2 = URL(string: "http://127.0.0.1:50001/clip/second.wav")!

        async let firstCall = serialHub.announce(approved1, mediaURL: url1, minInterRequestGapMs: 60)
        async let secondCall = serialHub.announce(approvedTimer, mediaURL: url2, minInterRequestGapMs: 60)
        let (r1, r2) = try await (firstCall, secondCall)

        #expect(r1.verified)
        #expect(r2.verified)
        #expect(peakInFlight.get() == 1, "Concurrent play_media must be serialized; peak was \(peakInFlight.get())")
        #expect(collisionErrors.get() == 0)
        let order = callOrder.get()
        #expect(order.count == 4)
        #expect(order[0].hasPrefix("start:"))
        #expect(order[1].hasPrefix("end:"))
        #expect(order[2].hasPrefix("start:"))
        #expect(order[3].hasPrefix("end:"))
    }

    // MARK: - 3. [P1] 高清生图 Schema 约束 + 自动归一化（审计 #362）

    @Test @MainActor
    func generateImageSchemaHasEnumsAndNormalizesMalformedHighModelWithZeroWastedRequests() async throws {
        // (a) Deterministic model+quality normalization unit checks
        let normHigh = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2.6-high", quality: nil)
        #expect(normHigh.model == "gpt-image-2.6-sunburst")
        #expect(normHigh.quality == "high")

        let normHD = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2.6-hd", quality: nil)
        #expect(normHD.model == "gpt-image-2.6-sunburst")
        #expect(normHD.quality == "high")

        let normUltra = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2-ultra", quality: nil)
        #expect(normUltra.model == "gpt-image-2.6-sunburst")
        #expect(normUltra.quality == "high")

        // Explicit quality is preserved when normalizing malformed model
        let normExplicitQuality = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2.6-high", quality: "medium")
        #expect(normExplicitQuality.model == "gpt-image-2.6-sunburst")
        #expect(normExplicitQuality.quality == "medium")

        let normFast = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2.6-fast", quality: nil)
        #expect(normFast.model == "gpt-image-2.6-flare")
        #expect(normFast.quality == "low")

        let normLow = ImageGenerationSettings.normalizeCloudModelAndQuality(model: "gpt-image-2.6-low", quality: nil)
        #expect(normLow.model == "gpt-image-2.6-flare")
        #expect(normLow.quality == "low")

        // (b) RealtimeHub `generate_image` schema exposes explicit `enum` for both `model` and `quality`
        let png = try makeSolidPNG()
        let b64 = png.base64EncodedString()
        let sentBodies = LockedBox<[[String: Any]]>([])
        let gen = ImageGenerator(transport: { req in
            let body = try #require(req.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            sentBodies.modify { $0.append(obj) }
            return (try JSONSerialization.data(withJSONObject: ["data": [["b64_json": b64]]]), 200)
        })

        let auditFile = makeTempFileURL("img-norm")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let defaults = makeIsolatedDefaults("img-norm")
        let noopCompat = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noopSpeech = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let controller = Controller(
            auditLogStore: AuditLogStore(fileURL: auditFile),
            imageGenerator: gen,
            imageGenerationSettings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare", defaultQuality: "medium")
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noopCompat,
            speechStore: noopSpeech,
            cloudKeyLoader: { _ in "sk-proj-test-norm-9999" }
        )
        controller.applyDataPolicy(.hybrid, allowLAN: false)
        controller.realtimeEnabled = true

        let tools = controller.realtimeHub.buildTools()
        let imgTool = try #require(tools.first(where: { $0.name == CompatibleBrain.generateImageToolName }))
        let paramsObj = try #require(JSONSerialization.jsonObject(with: imgTool.parametersJSON) as? [String: Any])
        let props = try #require(paramsObj["properties"] as? [String: [String: Any]])
        let modelEnum = try #require(props["model"]?["enum"] as? [String])
        let qualityEnum = try #require(props["quality"]?["enum"] as? [String])
        #expect(modelEnum == ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"])
        #expect(qualityEnum == ["low", "medium", "high", "auto"])
        let modelDesc = props["model"]?["description"] as? String ?? ""
        #expect(modelDesc.contains("gpt-image-2.6-sunburst"))
        #expect(modelDesc.contains("quality=high"))

        // (c) End-to-end: upstream passes malformed `gpt-image-2.6-high` -> 0 wasted requests, strictly 1 request to sunburst + high, quality audited!
        let turnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("给我画一张高清赛博朋克城市夜景", turnID: turnID)
        let rtOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "img-hd-1",
                name: CompatibleBrain.generateImageToolName,
                arguments: #"{"prompt":"赛博朋克城市夜景","model":"gpt-image-2.6-high"}"#
            ),
            turnID: turnID
        )
        #expect(rtOut.contains(#""ok":true"#))
        #expect(rtOut.contains(#""photo_sent":true"#))
        #expect(sentBodies.get().count == 1, "Expected 0 wasted invalid requests; got \(sentBodies.get().count)")
        let reqObj = try #require(sentBodies.get().first)
        #expect(reqObj["model"] as? String == "gpt-image-2.6-sunburst")
        #expect(reqObj["quality"] as? String == "high")

        let auditRaw = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(auditRaw.contains("gpt-image-2.6-sunburst"))
        #expect(auditRaw.contains("quality=high"))
    }

    // MARK: - 4. [P1] 优酷播放态确定性读回 + 自动全屏 + 定向暂停锁前台（审计 #374/#375）

    @Test @MainActor
    func youkuPlaybackReadbackCompletesEarlyTriggersAutoFullscreenAndTargetedPauseLocksForeground() async throws {
        let frameStill = try makeSolidPNG(width: 96, height: 64, red: 0.15, green: 0.2, blue: 0.25)
        let frameMoving = try makeSolidPNG(width: 96, height: 64, red: 0.85, green: 0.75, blue: 0.2)

        // (a) Pure in-memory dual-frame playback probe distinguishes static vs moving video frames
        let staticDelta = try #require(MacDesktopAgent.measureVideoMotionDelta(frameA: frameStill, frameB: frameStill))
        #expect(staticDelta < 0.01)
        let movingDelta = try #require(MacDesktopAgent.measureVideoMotionDelta(frameA: frameStill, frameB: frameMoving))
        #expect(movingDelta > MacDesktopAgent.defaultPlaybackMotionThreshold)

        let probeCallIdx = LockedBox(0)
        let dualFrameRes = try await MacDesktopAgent.defaultDualFramePlaybackProbe(
            requestedApp: "优酷",
            capture: {
                let idx = probeCallIdx.get()
                probeCallIdx.set(idx + 1)
                return DesktopScreenObservation(
                    jpegData: idx == 0 ? frameStill : frameMoving,
                    logicalWidth: 1440,
                    logicalHeight: 900,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac"
                )
            },
            sleepMs: { _ in },
            delayMs: 10
        )
        #expect(dualFrameRes.isPlaying)
        #expect(dualFrameRes.frontmostAppName == "优酷")

        // (b) Audit #375 regression: Step 2 clicks play (906, 247) -> dual-frame probe confirms playing ->
        //     completes at step 2 (NEVER clicks step 3/4 to accidentally pause!) AND triggers auto-fullscreen!
        let plannerCalls = LockedBox(0)
        let clickPoints = LockedBox<[CGPoint]>([])
        let probeStep = LockedBox(0)
        let expandedApps = LockedBox<[String]>([])

        let youkuAgent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: frameStill,
                    logicalWidth: 1440,
                    logicalHeight: 900,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac"
                )
            },
            planner: { ctx, _ in
                plannerCalls.modify { $0 += 1 }
                if ctx.stepIndex == 1 {
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(action: .click(x: 420, y: 300, elementIndex: nil)),
                        route: .cloud, outbound: .cloud, provider: "mock-vl"
                    )
                }
                // Step 2 clicks play button at (906, 247); if step 3/4 were ever reached it would toggle-pause!
                return DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .click(x: 906, y: 247, elementIndex: nil)),
                    route: .cloud, outbound: .cloud, provider: "mock-vl"
                )
            },
            executor: { action, _ in
                if case .click(let x, let y, _) = action {
                    clickPoints.modify { $0.append(CGPoint(x: x, y: y)) }
                }
            },
            postActionDelayMs: 0,
            playbackStateProbe: { obs, reqApp in
                let count = probeStep.get() + 1
                probeStep.set(count)
                if count == 1 {
                    // Step 1 clicked show card (not yet playing)
                    return DesktopPlaybackProbeResult(isPlaying: false, frontmostAppName: obs.frontmostAppName, frontmostBundleID: obs.frontmostBundleID, frameDelta: 0.0, reason: "静态页面")
                }
                // Step 2 clicked play -> dual-frame motion confirms playback!
                let frameSeq = LockedBox(0)
                return try await MacDesktopAgent.defaultDualFramePlaybackProbe(
                    requestedApp: reqApp,
                    capture: {
                        let i = frameSeq.get()
                        frameSeq.set(i + 1)
                        return DesktopScreenObservation(
                            jpegData: i == 0 ? frameStill : frameMoving,
                            logicalWidth: 1440,
                            logicalHeight: 900,
                            frontmostAppName: "优酷",
                            frontmostBundleID: "com.youku.mac"
                        )
                    },
                    sleepMs: { _ in },
                    delayMs: 0
                )
            }
        )

        let auditFile = makeTempFileURL("youku-playback")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let controller = Controller(
            auditLogStore: AuditLogStore(fileURL: auditFile),
            macDesktopAgent: youkuAgent
        )
        controller.desktopEnabled = true
        controller.automatic = true
        controller.movieFullScreen = true
        controller.videoFullScreenExpander = { appName, _ in
            expandedApps.modify { $0.append(appName ?? "unknown") }
            return "已进入全屏 优酷"
        }

        let summary = try await controller.runSlowDesktopTask(
            task: "autonomous",
            argument: "在优酷里播放《我们生活在南京》",
            app: "优酷",
            maxSteps: 4
        ) { _, _, _, _ in }

        #expect(plannerCalls.get() == 2, "Must complete at step 2 without clicking step 3/4; plannerCalls=\(plannerCalls.get())")
        #expect(clickPoints.get().count == 2)
        #expect(clickPoints.get().last == CGPoint(x: 906, y: 247))
        #expect(expandedApps.get() == ["优酷"])
        #expect(summary.contains("全屏"))
        #expect(controller.lastControlledVideoAppName == "优酷")

        // (c) Last-step post-verification: even when play happens on step 2 of maxSteps=2, still returns `.completed`!
        let lastStepAgent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: frameStill,
                    logicalWidth: 1440,
                    logicalHeight: 900,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac"
                )
            },
            planner: { _, _ in
                DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .click(x: 906, y: 247, elementIndex: nil)),
                    route: .cloud, outbound: .cloud, provider: "mock-vl"
                )
            },
            executor: { _, _ in },
            postActionDelayMs: 0,
            playbackStateProbe: { _, _ in
                DesktopPlaybackProbeResult(isPlaying: true, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac", frameDelta: 9.4, reason: "双帧画面运动")
            }
        )
        let lastOutcome = await lastStepAgent.run(config: DesktopAgentRunConfig(
            goal: "在优酷播放视频",
            requestedApp: "优酷",
            maxSteps: 1,
            desktopEnabled: true,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true
        ))
        #expect(lastOutcome.status == .completed)

        // (d) Audit #374 targeted video pause: foreground > recent controlled app > NEVER blind fallback to background Tencent Video!
        let tencentBg = Media.RunningAppInfo(bundleID: "com.tencent.tenvideo", localizedName: "腾讯视频", isActive: false, isHidden: false)
        let youkuFg = Media.RunningAppInfo(bundleID: "com.youku.mac", localizedName: "Youku", isActive: true, isHidden: false)
        let youkuBg = Media.RunningAppInfo(bundleID: "com.youku.mac", localizedName: "Youku", isActive: false, isHidden: false)
        let finderFg = Media.RunningAppInfo(bundleID: "com.apple.finder", localizedName: "Finder", isActive: true, isHidden: false)

        // Youku foreground + Tencent Video background -> strictly picks Youku!
        let pickFg = Media.selectTargetVideoPlayer(
            frontmost: youkuFg,
            recentTarget: tencentBg,
            recentAppName: "腾讯视频",
            runningApps: [tencentBg, youkuFg]
        )
        #expect(pickFg?.bundleID == "com.youku.mac")

        // Finder foreground + Youku recently controlled + Tencent Video earlier in runningApps -> picks Youku, NEVER Tencent Video!
        let pickRecent = Media.selectTargetVideoPlayer(
            frontmost: finderFg,
            recentTarget: nil,
            recentAppName: "优酷",
            runningApps: [tencentBg, youkuBg, finderFg]
        )
        #expect(pickRecent?.bundleID == "com.youku.mac")

        // Finder foreground + NO recent target + both Tencent Video & Youku in background -> returns nil (never blind-fires into background Tencent Video!)
        let pickAmbiguous = Media.selectTargetVideoPlayer(
            frontmost: finderFg,
            recentTarget: nil,
            recentAppName: nil,
            runningApps: [tencentBg, youkuBg, finderFg]
        )
        #expect(pickAmbiguous == nil)
    }

    // MARK: - 5. [P1] Realtime 高危关机确认 + 取消指令 + 防空承诺 + 视觉文案修正（审计 #383–#385/#391–#393/#377）

    @Test @MainActor
    func realtimeDangerousMacConfirmCancelNoEmptyPromiseAndCameraWordingCleanup() async throws {
        // (a) Spoken normalization: "Bank Mini" / "麦克米尼" + power verbs -> "Mac mini" (leaves unrelated "Bank" untouched)
        #expect(SpokenChineseNormalizer.normalize("把 Bank Mini 关机") == "把 Mac mini 关机")
        #expect(SpokenChineseNormalizer.normalize("把麦克米尼重启一下") == "把Mac mini重启一下")
        #expect(SpokenChineseNormalizer.normalize("让 bank mini 睡眠") == "让 Mac mini 睡眠")
        #expect(SpokenChineseNormalizer.normalize("我去 Bank 取点现金") == "我去 Bank 取点现金")

        // (b) Realtime `mac_dangerous` tool stages pending confirmation (NEVER executes directly!) and `confirm_pending` confirms or cancels
        let dangerousCalls = LockedBox<[String]>([])
        let memFile = makeTempFileURL("rt-cancel-mem", ext: "json")
        let auditFile = makeTempFileURL("rt-dangerous-audit")
        defer {
            try? FileManager.default.removeItem(at: memFile)
            try? FileManager.default.removeItem(at: auditFile)
        }
        let memoryStore = MemoryStore(fileURL: memFile)
        let controller = Controller(
            memoryStore: memoryStore,
            auditLogStore: AuditLogStore(fileURL: auditFile),
            dangerousMacHandler: { op, target in
                dangerousCalls.modify { $0.append("\(op.rawValue):\(target ?? "")") }
                return "模拟执行：\(op.label)"
            }
        )
        controller.confirmationMode = .autonomous

        let tools = controller.realtimeHub.buildTools()
        let dangerTool = try #require(tools.first(where: { $0.name == "mac_dangerous" }))
        let dangerParams = try #require(JSONSerialization.jsonObject(with: dangerTool.parametersJSON) as? [String: Any])
        let dangerProps = try #require(dangerParams["properties"] as? [String: [String: Any]])
        let opEnum = try #require(dangerProps["operation"]?["enum"] as? [String])
        #expect(opEnum.contains("shutdown"))
        #expect(opEnum.contains("restart"))
        #expect(opEnum.contains("sleep"))
        #expect(opEnum.contains("force_quit"))
        #expect(opEnum.contains("delete_file"))

        let shutdownTurn = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("把 Bank Mini 关机", turnID: shutdownTurn)
        let stageOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "danger-1", name: "mac_dangerous", arguments: #"{"operation":"shutdown"}"#),
            turnID: shutdownTurn
        )
        #expect(stageOut.contains(#""requires_confirmation":true"#))
        #expect(stageOut.contains(#""executed":false"#))
        #expect(controller.pending != nil)
        #expect(dangerousCalls.get().isEmpty, "Dangerous shutdown must NEVER execute without confirmation")

        // (c) Audit #385: Active pending + user says "取消" while model hallucinates `memory_manage(remember)` ->
        //     cancels pending, returns "好的，已取消。", and writes 0 memories!
        let cancelTurn = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("取消", turnID: cancelTurn)
        let cancelOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "mem-hallucination",
                name: "memory_manage",
                arguments: #"{"action":"remember","key":"用户操作","value":"取消"}"#
            ),
            turnID: cancelTurn
        )
        #expect(cancelOut.contains(#""cancelled":true"#))
        #expect(cancelOut.contains("好的，已取消。"))
        #expect(controller.pending == nil)
        #expect(await memoryStore.list().isEmpty, "Must write 0 memories when cancelling pending confirmation")

        // Also test standalone memory suppression on "算了" / "别执行" / "取消"
        #expect(ExecutionPolicy.isMemoryWriteSuppressedByUtterance("取消"))
        #expect(ExecutionPolicy.isMemoryWriteSuppressedByUtterance("算了"))
        #expect(ExecutionPolicy.isMemoryWriteSuppressedByUtterance("别执行"))

        // Re-stage & confirm via `confirm_pending(decision: "confirm")` -> executes injected handler once
        let restartTurn = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("把 Mac mini 重启", turnID: restartTurn)
        _ = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "danger-2", name: "mac_dangerous", arguments: #"{"operation":"restart"}"#),
            turnID: restartTurn
        )
        #expect(controller.pending != nil)
        let confirmOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "confirm-1", name: "confirm_pending", arguments: #"{"decision":"confirm"}"#),
            turnID: UUID()
        )
        #expect(confirmOut.contains(#""ok":true"#))
        #expect(dangerousCalls.get() == ["restart:"])
        #expect(controller.pending == nil)

        // (d) Audit #391-#393: Interrupted camera look (-999 / URLError.cancelled) returns explicit cancellation receipt (no empty promise!)
        let cancellingCameraClient = CameraGatewayClient(transport: { _ in
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        })
        let cancelCamController = Controller(
            auditLogStore: AuditLogStore(fileURL: makeTempFileURL("cam-cancel-999")),
            cameraGatewayClient: cancellingCameraClient
        )
        cancelCamController.cameraGatewayAddress = "http://127.0.0.1:1984"
        cancelCamController.cameraBindings = [
            CameraBinding(alias: "客厅摄像头", streamName: "living_cam", room: "客厅")
        ]
        cancelCamController.visionSettings = LocalVisionSettings(enabled: true)
        cancelCamController.applyDataPolicy(.hybrid, allowLAN: true)

        let camTurn = UUID()
        cancelCamController.realtimeHub.setTurnUserTranscriptForTesting("看看客厅摄像头现在怎么样", turnID: camTurn)
        let camCancelOut = await cancelCamController.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "cam-999",
                name: CompatibleBrain.cameraLookToolName,
                arguments: #"{"camera":"客厅摄像头","question":"看看客厅现在怎么样"}"#
            ),
            turnID: camTurn
        )
        #expect(camCancelOut.contains(#""cancelled":true"#))
        #expect(camCancelOut.contains(#""running_in_background":false"#))
        #expect(camCancelOut.contains("后台不再运行"))
        #expect(camCancelOut.contains("严禁声称"))
        #expect(cancelCamController.realtimeHub.buildInstructions().contains("防空承诺"))

        // (e) Audit #377: Camera photo summary forbids "照片尚未发送/无法发图" AND post-processor strips contradictory clauses
        let prompt = VisionRouter.buildCameraVisionPrompt(question: "拍张客厅照片发我", sendPhoto: true)
        #expect(prompt.contains("自动附带原图发送给用户"))
        #expect(prompt.contains("照片尚未发送"))
        #expect(prompt.contains("无法发图"))

        let tinyPNG = try makeSolidPNG()
        let camBinding = CameraBinding(alias: "客厅摄像头", streamName: "living_cam", room: "客厅")
        guard case .allow(let approvedLook) = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "拍张客厅照片发我",
            utterance: "拍张客厅照片发我",
            bindings: [camBinding],
            sendPhoto: true
        ) else {
            Issue.record("Expected camera look allow")
            return
        }
        let contradictoryVisionRouter = VisionRouter(cloudVisionOverride: { _, _ in
            "客厅灯光柔和，沙发上没有人，茶几上放着一个水杯。不过照片尚未发送，我目前无法发图给你。"
        })
        let camRes = try await contradictoryVisionRouter.inspectCamera(
            approvedLook,
            policy: .hybrid,
            localSettings: LocalVisionSettings(enabled: false),
            cloudVisionEnabled: true,
            snapshotCapture: { _ in
                CameraSnapshotResult(jpegData: tinyPNG, width: 640, height: 360, sourceLabel: "go2rtc", latencyMs: 120)
            }
        )
        #expect(camRes.answer.contains("客厅灯光柔和"))
        #expect(!camRes.answer.contains("照片尚未发送"))
        #expect(!camRes.answer.contains("无法发图"))
        #expect(camRes.snapshotJPEG != nil)
    }

    // MARK: - 6. MacDesktopAgent Visual Perception Hook (`DesktopAgentVisualEvent`)

    @Test @MainActor
    func desktopAgentEmitsCleanVisualPerceptionLifecycleEventsAndStaysZeroSideEffectWhenNil() async throws {
        let png = try makeSolidPNG()
        let playButton = DesktopAXElementSummary(
            index: 1,
            role: "AXButton",
            title: "播放",
            centerX: 906,
            centerY: 247,
            width: 80,
            height: 44
        )
        let obs = DesktopScreenObservation(
            jpegData: png,
            logicalWidth: 1440,
            logicalHeight: 900,
            frontmostAppName: "优酷",
            frontmostBundleID: "com.youku.mac",
            elements: [playButton]
        )

        let events = LockedBox<[DesktopAgentVisualEvent]>([])
        let stepCounter = LockedBox(0)
        let agent = MacDesktopAgent(
            observer: { obs },
            planner: { ctx, _ in
                stepCounter.set(ctx.stepIndex)
                if ctx.stepIndex == 1 {
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(action: .click(x: 0, y: 0, elementIndex: 1)),
                        route: .cloud, outbound: .cloud, provider: "mock-vl"
                    )
                }
                return DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .done(summary: "已完成播放")),
                    route: .cloud, outbound: .cloud, provider: "mock-vl"
                )
            },
            executor: { _, _ in },
            postActionDelayMs: 0
        )

        let outcome = await agent.run(
            config: DesktopAgentRunConfig(
                goal: "点击优酷播放按钮",
                requestedApp: "优酷",
                maxSteps: 4,
                desktopEnabled: true,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true
            ),
            onVisualEvent: { event in
                events.modify { $0.append(event) }
            }
        )
        #expect(outcome.status == .completed)
        let recorded = events.get()
        #expect(recorded.map(\.phase) == [.started, .highlighting, .acting, .completed])
        let highlight = try #require(recorded.first(where: { $0.phase == .highlighting }))
        #expect(highlight.stepIndex == 1)
        #expect(highlight.maxSteps == 4)
        #expect(highlight.actionKind == "click")
        #expect(highlight.targetPoint == CGPoint(x: 906, y: 247))
        #expect(highlight.targetRect == CGRect(x: 866, y: 225, width: 80, height: 44))

        // Cancelled visual lifecycle
        let cancelToken = DesktopAgentCancellationToken()
        cancelToken.cancel()
        let cancelEvents = LockedBox<[DesktopAgentVisualEvent]>([])
        let cancelOutcome = await agent.run(
            config: DesktopAgentRunConfig(
                goal: "打开优酷",
                desktopEnabled: true,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true,
                cancellationToken: cancelToken
            ),
            onVisualEvent: { e in cancelEvents.modify { $0.append(e) } }
        )
        #expect(cancelOutcome.status == .cancelled)
        #expect(cancelEvents.get().last?.phase == .cancelled)

        // Default nil callback succeeds with zero side effects
        let nilHookOutcome = await agent.run(
            config: DesktopAgentRunConfig(
                goal: "点击优酷播放按钮",
                requestedApp: "优酷",
                maxSteps: 4,
                desktopEnabled: true,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true
            )
        )
        #expect(nilHookOutcome.status == .completed)
    }
}
