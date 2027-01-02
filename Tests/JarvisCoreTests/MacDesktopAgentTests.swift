import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

@Suite(.serialized)
struct MacDesktopAgentTests {
    // MARK: - Pure In-Memory Helpers (Zero GUI, Zero Keychain, Zero Public Network)

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeTestCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Problem.message("failed to create test CGContext")
        }
        ctx.setFillColor(CGColor(red: 0.12, green: 0.24, blue: 0.48, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.7, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        guard let image = ctx.makeImage() else {
            throw Problem.message("failed to create test CGImage")
        }
        return image
    }

    private func makeTinyJPEG() throws -> Data {
        let img = try makeTestCGImage(width: 64, height: 36)
        return try DesktopImageEncoder.encodeJPEG(img, maxDimension: 1280, quality: 0.75)
    }

    private func makeTempAuditURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-desktop-agent-\(tag)-\(UUID().uuidString).jsonl")
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "local.homejarvis.tests.desktop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func chatToolResponse(name: String, arguments: String) throws -> (Data, Int) {
        let payload: [String: Any] = [
            "id": "chatcmpl-desktop-test",
            "choices": [[
                "index": 0,
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [[
                        "id": "call_desktop_1",
                        "type": "function",
                        "function": [
                            "name": name,
                            "arguments": arguments
                        ]
                    ]]
                ]
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return (data, 200)
    }

    private func chatTextResponse(_ content: String) throws -> (Data, Int) {
        let payload: [String: Any] = [
            "id": "chatcmpl-vision-step",
            "choices": [[
                "index": 0,
                "finish_reason": "stop",
                "message": [
                    "role": "assistant",
                    "content": content
                ]
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return (data, 200)
    }

    private func makeSyntheticPCM24k(durationMs: Int = 120) -> Data {
        let count = max(1, (LocalAudioCodec.ttsSampleRate * durationMs) / 1000)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(LocalAudioCodec.ttsSampleRate)
            let sample = Int16((sin(phase) * 0.25 * 32767.0).rounded())
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - 1. ImageIO In-Memory Downsampling & AX Top-40 / Secure Field Masking

    @Test func imageIOEncodesDownsampledJPEGInMemoryAndAXCapsAtTop40WithSecureMasking() throws {
        let large = try makeTestCGImage(width: 2560, height: 1440)
        let jpeg = try DesktopImageEncoder.encodeJPEG(large, maxDimension: 1280, quality: 0.78)
        #expect(!jpeg.isEmpty)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let outW = try #require(props[kCGImagePropertyPixelWidth] as? Int)
        let outH = try #require(props[kCGImagePropertyPixelHeight] as? Int)
        #expect(max(outW, outH) <= 1280)
        #expect(outW == 1280 && outH == 720)

        // Verify Top-40 cap and secure field redaction
        var rawElements = [DesktopAXElementSummary]()
        for idx in 1...55 {
            rawElements.append(DesktopAXElementSummary(
                index: idx,
                role: idx == 1 ? "AXSecureTextField" : "AXButton",
                title: idx == 1 ? "SuperSecretPass123" : "按钮\(idx)",
                centerX: Double(idx * 10),
                centerY: 100,
                isSecureField: idx == 1
            ))
        }
        let obs = DesktopScreenObservation(
            jpegData: jpeg,
            logicalWidth: 1440,
            logicalHeight: 900,
            frontmostAppName: "优酷",
            frontmostBundleID: "com.youku.mac",
            windowTitle: "优酷首页",
            elements: rawElements
        )
        #expect(obs.elements.count == 40)
        #expect(obs.elements[0].title == "[安全密码框]")
        #expect(!obs.axSummaryPrompt.contains("SuperSecretPass123"))
    }

    // MARK: - 2. Youku Multi-Step Watch History (open_app -> click -> done 3-Step Loop)

    @Test @MainActor func youkuMultiStepWatchHistoryCompletesThreeStepClosedLoop() async throws {
        let jpeg = try makeTinyJPEG()
        let currentScreen = LockedBox(0)
        let executedActions = LockedBox([DesktopAgentAction]())
        let auditURL = makeTempAuditURL("youku-history")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)

        let agent = MacDesktopAgent(
            observer: {
                let stage = currentScreen.get()
                switch stage {
                case 0:
                    return DesktopScreenObservation(
                        jpegData: jpeg,
                        logicalWidth: 1440,
                        logicalHeight: 900,
                        frontmostAppName: "Finder",
                        frontmostBundleID: "com.apple.finder",
                        windowTitle: "桌面",
                        elements: []
                    )
                case 1:
                    return DesktopScreenObservation(
                        jpegData: jpeg,
                        logicalWidth: 1440,
                        logicalHeight: 900,
                        frontmostAppName: "优酷",
                        frontmostBundleID: "com.youku.mac",
                        windowTitle: "优酷 - 首页",
                        elements: [
                            DesktopAXElementSummary(index: 1, role: "AXSearchField", title: "搜索框", centerX: 520, centerY: 44, width: 320, height: 32),
                            DesktopAXElementSummary(index: 2, role: "AXButton", title: "我的 / 观看历史", centerX: 1320, centerY: 56, width: 96, height: 32)
                        ]
                    )
                default:
                    return DesktopScreenObservation(
                        jpegData: jpeg,
                        logicalWidth: 1440,
                        logicalHeight: 900,
                        frontmostAppName: "优酷",
                        frontmostBundleID: "com.youku.mac",
                        windowTitle: "优酷 - 观看历史",
                        elements: [
                            DesktopAXElementSummary(index: 1, role: "AXStaticText", title: "我们生活在南京 第3集", centerX: 300, centerY: 220, width: 280, height: 28)
                        ]
                    )
                }
            },
            planner: { ctx, _ in
                switch ctx.stepIndex {
                case 1:
                    return DesktopAgentPlanResult(
                        decision: try DesktopAgentStepDecision.parse(from: #"{"thought":"先打开优酷","action":"open_app","name":"优酷"}"#),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "云端视觉 · GPT-6.1 Terra"
                    )
                case 2:
                    // Intentionally provide approximate (x, y) while referencing element_index=2;
                    // agent MUST snap click to exact AX element center (1320, 56)!
                    return DesktopAgentPlanResult(
                        decision: try DesktopAgentStepDecision.parse(from: #"{"thought":"进入观看历史二级页","action":"click","x":1300,"y":60,"element_index":2}"#),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "云端视觉 · GPT-6.1 Terra"
                    )
                default:
                    return DesktopAgentPlanResult(
                        decision: try DesktopAgentStepDecision.parse(from: #"{"thought":"已看到播放历史","action":"done","summary":"优酷播放历史里最近看过《我们生活在南京》第3集。"}"#),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "云端视觉 · GPT-6.1 Terra"
                    )
                }
            },
            executor: { action, _ in
                executedActions.modify { $0.append(action) }
                switch action {
                case .openApp(let name) where name == "优酷":
                    currentScreen.set(1)
                case .click:
                    currentScreen.set(2)
                default:
                    break
                }
            },
            postActionDelayMs: 0
        )

        let outcome = await agent.run(config: DesktopAgentRunConfig(
            goal: "打开优酷看播放历史",
            requestedApp: nil,
            desktopEnabled: true,
            memberRole: .owner,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: auditStore
        ))

        #expect(outcome.isSuccess)
        #expect(outcome.steps.count == 3)
        #expect(outcome.summary.contains("我们生活在南京"))
        let acts = executedActions.get()
        #expect(acts.count == 2)
        #expect(acts[0] == .openApp(name: "优酷"))
        // Snapped precisely to AX center (1320, 56)!
        #expect(acts[1] == .click(x: 1320, y: 56, elementIndex: 2))

        // Audit log contains step count + redacted summaries, ZERO base64/image bytes!
        let auditRaw = try String(contentsOf: auditURL, encoding: .utf8)
        #expect(auditRaw.contains("3步"))
        #expect(auditRaw.contains("优酷"))
        #expect(!auditRaw.contains("data:image"))
        #expect(!auditRaw.contains("base64"))
        #expect(!auditRaw.contains(jpeg.base64EncodedString()))
    }

    // MARK: - 3. Clean Search Keyword Extraction & Zero Hardcoded Tencent Video Hijack

    @Test @MainActor func searchDramaExtractsCleanKeywordAndBlocksUnsolicitedTencentHijack() async throws {
        // Unit checks on clean keyword extractor
        #expect(MacDesktopAgent.extractCleanSearchKeyword(from: "在优酷里搜《我们生活在南京》重播") == "我们生活在南京")
        #expect(MacDesktopAgent.extractCleanSearchKeyword(from: "帮我在当前应用搜索我们生活在南京重播") == "我们生活在南京")
        #expect(MacDesktopAgent.extractCleanSearchKeyword(from: "搜索「三体」并播放") == "三体")
        #expect(MacDesktopAgent.detectRequestedApp(from: "在优酷里搜《我们生活在南京》重播") == "优酷")
        #expect(MacDesktopAgent.isUnsolicitedTencentHijack(targetAppName: "腾讯视频", goal: "在优酷里搜《我们生活在南京》重播", requestedApp: "优酷"))
        #expect(MacDesktopAgent.isUnsolicitedTencentHijack(targetAppName: "腾讯视频", goal: "在当前应用搜《我们生活在南京》重播", requestedApp: nil))
        #expect(!MacDesktopAgent.isUnsolicitedTencentHijack(targetAppName: "腾讯视频", goal: "打开腾讯视频搜索三体", requestedApp: "腾讯视频"))

        let jpeg = try makeTinyJPEG()
        let executed = LockedBox([DesktopAgentAction]())

        let agent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: jpeg,
                    logicalWidth: 1440,
                    logicalHeight: 900,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac",
                    windowTitle: "优酷",
                    elements: [
                        DesktopAXElementSummary(index: 1, role: "AXSearchField", title: "搜索框", centerX: 600, centerY: 48, width: 360, height: 32)
                    ]
                )
            },
            planner: { ctx, _ in
                switch ctx.stepIndex {
                case 1:
                    // Simulate a misbehaving planner trying to hijack to 腾讯视频 -> MUST be blocked!
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "误切腾讯视频", action: .openApp(name: "腾讯视频")),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "mock"
                    )
                case 2:
                    // Verify guardNote corrected the planner, then click Youku search box
                    #expect(ctx.guardNote?.contains("禁止擅自切换到腾讯视频") == true)
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "点击优酷搜索框", action: .click(x: 600, y: 48, elementIndex: 1)),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "mock"
                    )
                case 3:
                    // Simulate planner passing full natural-language prompt -> MUST be sanitized to clean keyword!
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "输入搜索词", action: .typeText(text: "在优酷里搜《我们生活在南京》重播", submit: true)),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "mock"
                    )
                default:
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "搜索完成", action: .done(summary: "已在优酷搜索《我们生活在南京》并开始重播。")),
                        route: .cloud,
                        outbound: .cloud,
                        provider: "mock"
                    )
                }
            },
            executor: { action, _ in
                executed.modify { $0.append(action) }
            },
            postActionDelayMs: 0
        )

        let outcome = await agent.run(config: DesktopAgentRunConfig(
            goal: "在优酷里搜《我们生活在南京》重播",
            requestedApp: "优酷",
            desktopEnabled: true,
            memberRole: .owner,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true
        ))

        #expect(outcome.isSuccess)
        let actions = executed.get()
        // 腾讯视频 was NEVER opened!
        #expect(!actions.contains(where: {
            if case .openApp(let name) = $0 { return name.contains("腾讯") }
            return false
        }))
        // Typed text MUST be the clean title "我们生活在南京", NEVER the raw instruction sentence!
        #expect(actions.contains(.typeText(text: "我们生活在南京", submit: true)))
    }

    // MARK: - 4. Sensitive Apps & Payment/Delete/Logout/Send Hard Stop (`need_confirmation`)

    @Test @MainActor func sensitiveAppsAndHighRiskButtonsAutoReturnNeedConfirmationWithZeroClicks() async throws {
        let jpeg = try makeTinyJPEG()
        let executorCalls = LockedBox(0)

        // (a) Sensitive foreground window (Keychain Access / Terminal / System Settings / Disk Utility)
        for (appName, bundleID) in [
            ("Terminal", "com.apple.Terminal"),
            ("iTerm2", "com.googlecode.iterm2"),
            ("Keychain Access", "com.apple.keychainaccess"),
            ("System Settings", "com.apple.systempreferences"),
            ("Disk Utility", "com.apple.DiskUtility")
        ] {
            let plannerCalls = LockedBox(0)
            let agent = MacDesktopAgent(
                observer: {
                    DesktopScreenObservation(
                        jpegData: jpeg,
                        logicalWidth: 1280,
                        logicalHeight: 800,
                        frontmostAppName: appName,
                        frontmostBundleID: bundleID,
                        windowTitle: appName,
                        elements: []
                    )
                },
                planner: { _, _ in
                    plannerCalls.modify { $0 += 1 }
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(action: .done(summary: "should not run")),
                        route: .cloud, outbound: .cloud, provider: "mock"
                    )
                },
                executor: { _, _ in executorCalls.modify { $0 += 1 } },
                postActionDelayMs: 0
            )
            let res = await agent.run(config: DesktopAgentRunConfig(
                goal: "点一下确认按钮",
                desktopEnabled: true,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true
            ))
            #expect(res.needsConfirmation)
            #expect(plannerCalls.get() == 0)
            #expect(executorCalls.get() == 0)
        }

        // (b) High-risk UI buttons (payment, delete, logout, send message) -> hard stop with 0 clicks!
        for dangerousLabel in ["立即支付 ¥25", "确认删除全部记录", "退出登录", "发送消息"] {
            let clicks = LockedBox(0)
            let agent = MacDesktopAgent(
                observer: {
                    DesktopScreenObservation(
                        jpegData: jpeg,
                        logicalWidth: 1280,
                        logicalHeight: 800,
                        frontmostAppName: "优酷",
                        frontmostBundleID: "com.youku.mac",
                        windowTitle: "优酷",
                        elements: [
                            DesktopAXElementSummary(index: 1, role: "AXButton", title: dangerousLabel, centerX: 640, centerY: 400, width: 140, height: 40)
                        ]
                    )
                },
                planner: { _, _ in
                    DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "尝试点击", action: .click(x: 640, y: 400, elementIndex: 1)),
                        route: .cloud, outbound: .cloud, provider: "mock"
                    )
                },
                executor: { _, _ in clicks.modify { $0 += 1 } },
                postActionDelayMs: 0
            )
            let res = await agent.run(config: DesktopAgentRunConfig(
                goal: "帮我继续操作",
                desktopEnabled: true,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true
            ))
            #expect(res.needsConfirmation, "Expected need_confirmation for \(dangerousLabel)")
            #expect(clicks.get() == 0)
        }
    }

    // MARK: - 5. Cancellation Token Interrupts Immediately Mid-Loop

    @Test @MainActor func cancellationTokenStopsImmediatelyAfterCurrentAtomicStep() async throws {
        #expect(DesktopAgentCancellationToken.isUserStopPhrase("停一下"))
        #expect(DesktopAgentCancellationToken.isUserStopPhrase("算了"))
        #expect(!DesktopAgentCancellationToken.isUserStopPhrase("打开优酷"))

        let jpeg = try makeTinyJPEG()
        let token = DesktopAgentCancellationToken()
        let stepsExecuted = LockedBox(0)

        let agent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: jpeg,
                    logicalWidth: 1280,
                    logicalHeight: 800,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac",
                    elements: [
                        DesktopAXElementSummary(index: 1, role: "AXButton", title: "观看历史", centerX: 200, centerY: 100)
                    ]
                )
            },
            planner: { _, _ in
                DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .click(x: 200, y: 100, elementIndex: 1)),
                    route: .cloud, outbound: .cloud, provider: "mock"
                )
            },
            executor: { _, _ in
                stepsExecuted.modify { $0 += 1 }
                // User says "停一下 / 算了" while step 1 finishes!
                token.cancel()
            },
            postActionDelayMs: 0
        )

        let outcome = await agent.run(config: DesktopAgentRunConfig(
            goal: "查看优酷观看历史",
            desktopEnabled: true,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true,
            cancellationToken: token
        ))

        #expect(outcome.status == .cancelled)
        #expect(stepsExecuted.get() == 1)
    }

    // MARK: - 6. Role Guardrails (`child` / `guest`) & `desktopEnabled == false`

    @Test @MainActor func restrictedRolesAndDisabledDesktopPermissionAreHardBlocked() async throws {
        let jpeg = try makeTinyJPEG()
        let observerCalls = LockedBox(0)
        let executorCalls = LockedBox(0)

        let agent = MacDesktopAgent(
            observer: {
                observerCalls.modify { $0 += 1 }
                return DesktopScreenObservation(jpegData: jpeg, logicalWidth: 1280, logicalHeight: 800, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac")
            },
            planner: { _, _ in
                DesktopAgentPlanResult(decision: DesktopAgentStepDecision(action: .done(summary: "不应执行")), route: .cloud, outbound: .cloud, provider: "mock")
            },
            executor: { _, _ in executorCalls.modify { $0 += 1 } },
            postActionDelayMs: 0
        )

        for role in [FamilyRole.child, FamilyRole.guest] {
            let outcome = await agent.run(config: DesktopAgentRunConfig(
                goal: "打开优酷看播放历史",
                desktopEnabled: true,
                memberRole: role,
                policy: .hybrid,
                localVisionSettings: LocalVisionSettings(),
                cloudVisionEnabled: true
            ))
            guard case .denied(let reason) = outcome.status else {
                Issue.record("Expected denied for \(role)")
                return
            }
            #expect(reason == FamilyRole.restrictedActionPrompt)
        }

        // desktopEnabled == false -> honest guide without running
        let disabled = await agent.run(config: DesktopAgentRunConfig(
            goal: "打开优酷看播放历史",
            desktopEnabled: false,
            memberRole: .owner,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true
        ))
        guard case .denied(let guide) = disabled.status else {
            Issue.record("Expected denied when desktopEnabled == false")
            return
        }
        #expect(guide.contains("桌面控制"))
        #expect(observerCalls.get() == 0)
        #expect(executorCalls.get() == 0)
    }

    // MARK: - 7. DataPolicy.local Enforces Zero Cloud Outbound

    @Test @MainActor func localDataPolicyRoutesStrictlyToLocalVisionWithZeroCloudOutbound() async throws {
        let jpeg = try makeTinyJPEG()
        let cloudCalls = LockedBox(0)
        let localCalls = LockedBox(0)
        let capturedLocalURL = LockedBox("")

        let cloudBrain = CloudBrain(model: .astra, visualModel: .terra, key: "sk-test-cloud") { _ in
            cloudCalls.modify { $0 += 1 }
            throw Problem.message("Local mode MUST NEVER call cloud!")
        }

        // (a) Local vision unconfigured in .local mode -> 0 screenshots, 0 cloud calls, honest prompt
        let observerCalls = LockedBox(0)
        let unconfiguredAgent = MacDesktopAgent(
            observer: {
                observerCalls.modify { $0 += 1 }
                return DesktopScreenObservation(jpegData: jpeg, logicalWidth: 1280, logicalHeight: 800, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac")
            },
            postActionDelayMs: 0
        )
        let unconf = await unconfiguredAgent.run(config: DesktopAgentRunConfig(
            goal: "打开优酷看播放历史",
            desktopEnabled: true,
            policy: .local,
            localVisionSettings: LocalVisionSettings(enabled: false),
            cloudBrain: cloudBrain,
            cloudVisionEnabled: true
        ))
        guard case .denied(let msg) = unconf.status else {
            Issue.record("Expected denied when local vision unconfigured in .local mode")
            return
        }
        #expect(msg == VisionRouter.localUnconfiguredPrompt)
        #expect(observerCalls.get() == 0)
        #expect(cloudCalls.get() == 0)

        // (b) Local vision configured in .local mode -> hits 127.0.0.1 qwen3-vl ONLY, 0 cloud calls!
        let localAgent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: jpeg,
                    logicalWidth: 1280,
                    logicalHeight: 800,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac",
                    windowTitle: "观看历史"
                )
            },
            executor: { _, _ in },
            transport: { request in
                localCalls.modify { $0 += 1 }
                capturedLocalURL.set(request.url?.absoluteString ?? "")
                return try self.chatTextResponse(#"{"thought":"已识别观看历史","action":"done","summary":"本地视觉确认优酷观看历史第一条是《我们生活在南京》。"}"#)
            },
            postActionDelayMs: 0
        )
        let localOutcome = await localAgent.run(config: DesktopAgentRunConfig(
            goal: "看看优酷观看历史",
            desktopEnabled: true,
            policy: .local,
            localVisionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b-instruct"),
            cloudBrain: cloudBrain,
            cloudVisionEnabled: true
        ))
        #expect(localOutcome.isSuccess)
        #expect(localOutcome.outbound == .none)
        #expect(localOutcome.route == .localLLM)
        #expect(localCalls.get() == 1)
        #expect(cloudCalls.get() == 0)
        #expect(capturedLocalURL.get() == "http://127.0.0.1:11434/v1/chat/completions")
    }

    // MARK: - 8. Max Steps Budget Exhaustion Reports Honestly (Default 6, Hard Cap 8)

    @Test @MainActor func maxStepsExhaustedReportsHonestlyAndCapsAtEight() async throws {
        let jpeg = try makeTinyJPEG()
        let config = DesktopAgentRunConfig(
            goal: "一直翻页找旧剧",
            maxSteps: 99,
            desktopEnabled: true,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true
        )
        #expect(config.maxSteps == 8)

        let scrolls = LockedBox(0)
        let agent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(jpegData: jpeg, logicalWidth: 1280, logicalHeight: 800, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac")
            },
            planner: { _, _ in
                DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(thought: "继续往下滚", action: .scroll(deltaY: -360, x: 640, y: 400)),
                    route: .cloud, outbound: .cloud, provider: "mock"
                )
            },
            executor: { _, _ in scrolls.modify { $0 += 1 } },
            postActionDelayMs: 0
        )

        let defaultConfig = DesktopAgentRunConfig(
            goal: "一直翻页找旧剧",
            desktopEnabled: true,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true
        )
        #expect(defaultConfig.maxSteps == 6)

        let outcome = await agent.run(config: defaultConfig)
        #expect(outcome.status == .maxStepsReached)
        #expect(outcome.steps.count == 6)
        #expect(scrolls.get() == 6)
        #expect(outcome.summary.contains("6 步"))
    }

    // MARK: - 9. Three-Entry Integration (Compatible / Standard / RealtimeHub) & KV Prefix Stability

    @Test @MainActor func threeEntriesIntegrateDesktopAgentAndPreserveKVPrefixWhenDisabled() async throws {
        let jpeg = try makeTinyJPEG()
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)

        // (a) KV prefix check: desktopControlEnabled == false produces byte-identical payload without desktop_agent
        let prewarmOffA = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"], desktopControlEnabled: false)
        let prewarmOffB = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"])
        #expect(prewarmOffA == prewarmOffB)
        let offText = String(decoding: prewarmOffA, as: UTF8.self)
        #expect(!offText.contains(CompatibleBrain.desktopAgentToolName))

        let prewarmOn = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"], desktopControlEnabled: true)
        let onText = String(decoding: prewarmOn, as: UTF8.self)
        #expect(onText.contains(CompatibleBrain.desktopAgentToolName))

        // (b) Compatible mode Controller -> desktop_agent execution
        let desktopRuns = LockedBox([String]())
        let mockAgent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(jpegData: jpeg, logicalWidth: 1280, logicalHeight: 800, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac")
            },
            planner: { ctx, _ in
                desktopRuns.modify { $0.append("\(ctx.requestedApp ?? "front"):\(ctx.goal)") }
                return DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .done(summary: "已在优酷查到播放历史：《我们生活在南京》。")),
                    route: .localLLM, outbound: .none, provider: "本地视觉 · qwen3-vl"
                )
            },
            executor: { _, _ in },
            postActionDelayMs: 0
        )

        let auditURL = makeTempAuditURL("three-entries")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: auditURL),
            macDesktopAgent: mockAgent
        )
        controller.applyDataPolicy(.local)
        controller.desktopEnabled = true

        let compat = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { _ in
            try self.chatToolResponse(
                name: CompatibleBrain.desktopAgentToolName,
                arguments: #"{"goal":"查看播放历史","app":"优酷"}"#
            )
        }
        controller.configureCompatible(compat)
        let compatFeedback = await controller.handle(text: "打开优酷看播放历史")
        #expect(compatFeedback.warning != true)
        #expect((compatFeedback.answer ?? compatFeedback.message).contains("我们生活在南京"))

        // (c) RealtimeHub buildTools exposes autonomous & removes hardcoded tencent_play/tencent_search
        let rtTools = controller.realtimeHub.buildTools()
        let slowTool = try #require(rtTools.first { $0.name == "desktop_task" })
        let slowJSON = String(decoding: slowTool.parametersJSON, as: UTF8.self)
        #expect(slowJSON.contains("autonomous"))
        #expect(!slowJSON.contains("tencent_play"))
        #expect(!slowJSON.contains("tencent_search"))

        let rtStart = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-desk-1",
                name: "desktop_task",
                arguments: #"{"task":"autonomous","argument":"在优酷里搜《我们生活在南京》重播","app":"优酷"}"#
            ),
            turnID: UUID()
        )
        #expect(rtStart.contains(#""status":"started""#))
        // Wait briefly for background async task to complete
        for _ in 0..<40 where desktopRuns.get().count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(desktopRuns.get().count >= 2)
        #expect(desktopRuns.get().last?.hasPrefix("优酷:") == true)

        // (d) Standard CloudBrain mode: misrouted legacy tencentPlay on Youku utterance is intercepted & rerouted to Youku!
        let standardController = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("standard-hijack")),
            macDesktopAgent: mockAgent
        )
        standardController.applyDataPolicy(.hybrid)
        standardController.desktopEnabled = true
        standardController.setCloudVision(true)
        let cloudBrain = CloudBrain(model: .astra, key: "sk-test-standard") { _ in
            let args = #"{"reply":"好","steps":[{"action":"tencentPlay","value":0,"text":"在优酷里搜《我们生活在南京》重播"}]}"#
            let body: [String: Any] = [
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "name": "home_plan",
                    "status": "completed",
                    "arguments": args
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: body), 200)
        }
        standardController.configure(cloudBrain, vision: true)
        let stdFeedback = await standardController.handle(text: "在优酷里搜《我们生活在南京》重播")
        #expect(stdFeedback.warning != true)
        #expect(desktopRuns.get().last == "优酷:搜索并播放「我们生活在南京」")
    }

    // MARK: - 10. Speaker Announce Polish: Zero `http://` and Zero `/clip/` Leakage

    @Test @MainActor func speakerAnnounceAndMediaPlayerStatusNeverExposeEphemeralClipURLs() async throws {
        let defaults = makeIsolatedDefaults()
        let speaker = HomeBinding(name: "家庭影院", entity: "media_player.home_theater")
        let haHub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token") { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/api/states/media_player.home_theater") {
                let stateBody: [String: Any] = [
                    "entity_id": "media_player.home_theater",
                    "state": "playing",
                    "attributes": [
                        "media_title": "http://192.168.1.25:58123/clip/deadbeef123456.wav",
                        "volume_level": 0.45
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: stateBody), 200)
            }
            return (Data("[]".utf8), 200)
        }

        // (a) Direct HomeHub.announce returns clean text with 0 http:// and 0 /clip/
        let decision = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "家庭影院",
            utterance: "在家庭影院播报开饭啦",
            bindings: [speaker],
            defaultSpeakerEntityID: speaker.entity,
            now: Date()
        )
        guard case .allow(_, let approved) = decision else {
            Issue.record("Expected speaker announce allow")
            return
        }
        let announceRes = try await haHub.announce(
            approved,
            mediaURL: URL(string: "http://192.168.1.25:58123/clip/deadbeef123456.wav")!
        )
        #expect(announceRes.spokenReply.contains("已在家庭影院播报完成"))
        #expect(!announceRes.spokenReply.contains("http://"))
        #expect(!announceRes.spokenReply.contains("/clip/"))
        #expect(!announceRes.detail.contains("http://"))
        #expect(!announceRes.detail.contains("/clip/"))

        // (b) HomeHub.check on media_player must NEVER echo leftover ephemeral http://.../clip/...wav media_title
        let mediaStatus = try await haHub.check(speaker)
        #expect(!mediaStatus.contains("http://"))
        #expect(!mediaStatus.contains("/clip/"))
        #expect(mediaStatus.contains("家庭影院"))

        // (c) Sanitizer strips any accidental URL or clip path
        let sanitized = HomeHub.sanitizeSpeakerAnnounceText("已在家庭影院播报完成 http://192.168.1.25:58123/clip/abc.wav")
        #expect(!sanitized.contains("http://"))
        #expect(!sanitized.contains("/clip/"))

        // (d) Controller + RealtimeHub speaker_announce tool JSON contains ZERO http:// and ZERO /clip/
        let controller = Controller(
            hub: haHub,
            auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("speaker-polish"))
        )
        controller.bindings = [speaker]
        controller.updateDefaultAnnouncementSpeaker(speaker.entity, defaults: defaults)
        controller.announcementRouteResolver = { _, _ in "127.0.0.1" }
        controller.announcementTTSOverride = { _ in self.makeSyntheticPCM24k() }
        controller.announcementClock = {
            var comps = DateComponents()
            comps.year = 2027; comps.month = 1; comps.day = 2; comps.hour = 14; comps.minute = 0
            return Calendar.current.date(from: comps) ?? Date()
        }

        let rtAnnTurnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("用家庭影院播报开饭啦", turnID: rtAnnTurnID)
        let rtToolOutput = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-ann-clean",
                name: CompatibleBrain.speakerAnnounceToolName,
                arguments: #"{"message":"开饭啦","target":"家庭影院"}"#
            ),
            turnID: rtAnnTurnID
        )
        #expect(rtToolOutput.contains(#""verified":true"#))
        #expect(rtToolOutput.contains("家庭影院"))
        #expect(!rtToolOutput.contains("http://"))
        #expect(!rtToolOutput.contains("/clip/"))
    }
}
