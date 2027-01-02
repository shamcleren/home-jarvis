import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

@Suite(.serialized)
struct MacOrbHUDCanvasTests {

    private func makeIsolatedDefaults(_ tag: String) throws -> (defaults: UserDefaults, suite: String) {
        let suite = "jarvis.test.mac-orb-hud-canvas.\(tag).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeTempDir(_ tag: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-mac-upgrade-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 1. Living Nebula Orb: 5-State Mapping, Low-Power Policy & 68x68 Retina Edge Transparency

    @Test func macLivingNebulaFiveStateMappingAndLowPowerPolicy() {
        // 1. Idle
        let idle = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: false,
            isOnline: true
        )
        #expect(idle == .idle)
        #expect(!idle.isBusy)

        // 2. Listening
        let listening = MacNebulaOrbState.resolve(
            isListening: true,
            isSpeaking: false,
            isBusy: false,
            isOnline: true
        )
        #expect(listening == .listening)
        #expect(!listening.isBusy)

        // 3. Working: Thinking / Looking / Acting (incl. iPhone-triggered Mac autonomous control) / Drawing
        let thinking = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: true,
            activeStage: "思考中…",
            isOnline: true
        )
        #expect(thinking == .working(kind: .thinking))
        #expect(thinking.isBusy)

        let looking = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: false,
            isRealtimePhoneActive: true,
            activeStage: "正在查看客厅摄像头画面…",
            activeActivity: .looking,
            isOnline: true
        )
        #expect(looking == .working(kind: .looking))

        let drawing = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: false,
            isRealtimePhoneActive: true,
            activeStage: "正在生图…",
            isOnline: true
        )
        #expect(drawing == .working(kind: .drawing))

        // iPhone-triggered Mac autonomous control MUST surface as live working(.acting) even during realtime turn.
        let desktopControl = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: false,
            isDesktopAgentActive: true,
            isRealtimePhoneActive: true,
            isOnline: true
        )
        #expect(desktopControl == .working(kind: .acting))
        #expect(desktopControl.statusTitle.contains("操控"))

        // 4. Speaking
        let speaking = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: true,
            isBusy: true,
            isOnline: true
        )
        #expect(speaking == .speaking)
        #expect(speaking.isBusy)

        // 5. Offline / Warning
        let offline = MacNebulaOrbState.resolve(
            isListening: false,
            isSpeaking: false,
            isBusy: false,
            isOnline: false
        )
        #expect(offline == .warning(.offlineOrIssue))

        let pending = MacNebulaOrbState.resolve(
            isListening: true,
            isSpeaking: true,
            isBusy: true,
            isDesktopAgentActive: true,
            hasPendingConfirmation: true,
            isOnline: true
        )
        #expect(pending == .warning(.pendingConfirmation))

        // Low-power cadence policy: standby runs slower than active working states, pauses completely when hidden or Reduce Motion.
        let idlePolicy = MiniDockMotionPolicy.resolve(state: .ready, isOrbVisible: true, reduceMotion: false)
        let activePolicy = MiniDockMotionPolicy.resolve(state: .acting, isOrbVisible: true, reduceMotion: false)
        let hiddenPolicy = MiniDockMotionPolicy.resolve(state: .acting, isOrbVisible: false, reduceMotion: false)
        let reducedPolicy = MiniDockMotionPolicy.resolve(state: .listening, isOrbVisible: true, reduceMotion: true)

        #expect(!idlePolicy.nebulaTimelinePaused)
        #expect(!activePolicy.nebulaTimelinePaused)
        #expect(idlePolicy.nebulaMinimumInterval > activePolicy.nebulaMinimumInterval)
        #expect(hiddenPolicy.nebulaTimelinePaused)
        #expect(reducedPolicy.nebulaTimelinePaused)
    }

    @Test @MainActor
    func livingNebulaOrb68x68RetinaBordersAre100PercentTransparentAcrossAllFiveStates() throws {
        let controller = Controller(hub: nil)
        let vm = QuickPaletteModel(controller)

        let states: [MacNebulaOrbState] = [
            .idle,
            .listening,
            .working(kind: .thinking),
            .working(kind: .acting),
            .working(kind: .drawing),
            .speaking,
            .warning(.offlineOrIssue)
        ]

        for state in states {
            let orb = MiniDockOrbView(
                vm: vm,
                currentOrigin: { .zero },
                onDrag: { _ in },
                onDragEnd: {},
                expand: {},
                openConsole: {},
                openSettings: {},
                switchPolicy: { _ in },
                resetPosition: {},
                unpin: {},
                stateOverride: state
            )
            let host = NSHostingView(rootView: orb)
            PalettePanel.configureTransparentHostingView(host)
            host.frame = NSRect(origin: .zero, size: MiniDockVisualState.panelSize)
            host.layoutSubtreeIfNeeded()
            #expect(host.frame.size == CGSize(width: 68, height: 68))

            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let w = bitmap.pixelsWide
            let h = bitmap.pixelsHigh
            #expect(w >= 68)
            #expect(h >= 68)

            // Center core must be richly rendered
            let centerAlpha = bitmap.colorAt(x: w / 2, y: h / 2)?.alphaComponent ?? 0
            #expect(centerAlpha > 0.85, "State \(state) center alpha too low: \(centerAlpha)")

            // All 4 outer edges must be 100% transparent (zero black square border / clipping)
            for x in 0..<w {
                let topAlpha = bitmap.colorAt(x: x, y: 0)?.alphaComponent ?? 1
                let bottomAlpha = bitmap.colorAt(x: x, y: h - 1)?.alphaComponent ?? 1
                #expect(topAlpha < 0.01, "State \(state) top border non-transparent at x=\(x): \(topAlpha)")
                #expect(bottomAlpha < 0.01, "State \(state) bottom border non-transparent at x=\(x): \(bottomAlpha)")
            }
            for y in 0..<h {
                let leftAlpha = bitmap.colorAt(x: 0, y: y)?.alphaComponent ?? 1
                let rightAlpha = bitmap.colorAt(x: w - 1, y: y)?.alphaComponent ?? 1
                #expect(leftAlpha < 0.01, "State \(state) left border non-transparent at y=\(y): \(leftAlpha)")
                #expect(rightAlpha < 0.01, "State \(state) right border non-transparent at y=\(y): \(rightAlpha)")
            }
        }
    }

    // MARK: - 2. Mac Autonomous Desktop Agent Visual HUD & Global Esc Takeover

    @Test @MainActor
    func desktopAgentHUDStateMachineCoordinatesAndZeroTestWindows() {
        #expect(!JarvisStorage.allowsLiveGUISideEffects())

        // Coordinate transforms from top-left CoreGraphics display space to bottom-left Cocoa space
        let cocoaPt = ScreenOverlay.cocoaPoint(fromDisplayPoint: CGPoint(x: 320, y: 180), primaryHeight: 900)
        #expect(cocoaPt == CGPoint(x: 320, y: 720))

        let cocoaRect = ScreenOverlay.cocoaRect(fromDisplayRect: CGRect(x: 100, y: 200, width: 160, height: 40), primaryHeight: 900)
        #expect(cocoaRect == CGRect(x: 100, y: 660, width: 160, height: 40))

        let bannerFrame = ScreenOverlay.hudBannerFrame(
            width: 480,
            height: 38,
            in: CGRect(x: 0, y: 0, width: 1440, height: 875),
            topInset: 14
        )
        #expect(bannerFrame.minX == 480)
        #expect(bannerFrame.maxY == 861)

        // Full HUD lifecycle flow
        let overlay = ScreenOverlay()
        defer { overlay.hideAll() }

        overlay.handleDesktopAgentVisualEvent(DesktopAgentVisualEvent(
            stepIndex: 0,
            maxSteps: 6,
            goal: "打开优酷搜索电影",
            summary: "开始操作「优酷」",
            actionKind: "start",
            phase: .started
        ))
        #expect(overlay.hudState.isVisible)
        #expect(overlay.hudState.isRunning)
        #expect(overlay.hudState.showsStopButton)
        #expect(!overlay.hudState.showsTargetHighlight)
        #expect(overlay.hudState.bannerText.contains("Jarvis 操控中"))
        #expect(overlay.hudState.bannerText.contains("按 Esc 随时接管"))
        // Strictly guarded in tests: 0 real NSPanels, 0 host Esc monitors!
        #expect(!overlay.hasVisibleHUDPanels)
        #expect(!overlay.isEscapeMonitorInstalled)

        // Highlighting with rect & point
        let box = CGRect(x: 400, y: 120, width: 180, height: 36)
        overlay.handleDesktopAgentVisualEvent(DesktopAgentVisualEvent(
            stepIndex: 2,
            maxSteps: 6,
            goal: "打开优酷搜索电影",
            summary: "点击控件 #3（490, 138）",
            actionKind: "click",
            targetPoint: CGPoint(x: 490, y: 138),
            targetRect: box,
            phase: .highlighting
        ))
        #expect(overlay.hudState.bannerText.contains("第 2/6 步"))
        #expect(overlay.hudState.showsTargetHighlight)
        #expect(!overlay.hudState.shouldTriggerClickRipple)
        #expect(overlay.hudState.targetRect == box)

        // Acting emits click ripple
        overlay.handleDesktopAgentVisualEvent(DesktopAgentVisualEvent(
            stepIndex: 2,
            maxSteps: 6,
            goal: "打开优酷搜索电影",
            summary: "点击控件 #3（490, 138）",
            actionKind: "click",
            targetPoint: CGPoint(x: 490, y: 138),
            targetRect: box,
            phase: .acting
        ))
        #expect(overlay.hudState.showsTargetHighlight)
        #expect(overlay.hudState.shouldTriggerClickRipple)

        // Completed clears highlight, removes stop button, and sets ~1.2s terminal fade delay
        overlay.handleDesktopAgentVisualEvent(DesktopAgentVisualEvent(
            stepIndex: 2,
            maxSteps: 6,
            goal: "打开优酷搜索电影",
            summary: "已打开并开始播放",
            actionKind: "done",
            phase: .completed
        ))
        #expect(!overlay.hudState.isRunning)
        #expect(!overlay.hudState.showsStopButton)
        #expect(!overlay.hudState.showsTargetHighlight)
        #expect(overlay.hudState.autoHideDelaySeconds == DesktopAgentHUDState.terminalFadeDelaySeconds)
        #expect(overlay.hudState.bannerText.contains("已完成"))
        #expect(!overlay.hasVisibleHUDPanels)
        #expect(!overlay.isEscapeMonitorInstalled)
    }

    @Test @MainActor
    func escapeTakeoverCancelsActiveDesktopAgentTokenMidLoopAndUpdatesPaletteHUD() async throws {
        let sandbox = try makeTempDir("esc-takeover")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: sandbox.appendingPathComponent("audit.jsonl"))
        )
        let palette = QuickPaletteModel(controller)
        defer { palette.overlay.hideAll() }

        let token = DesktopAgentCancellationToken()
        controller.activeDesktopCancelToken = token

        var step1Executed = false
        var step2Executed = false

        let mockObs = DesktopScreenObservation(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            logicalWidth: 1440,
            logicalHeight: 900,
            frontmostAppName: "Youku",
            frontmostBundleID: "com.youku.mac",
            windowTitle: "优酷首页",
            elements: [
                DesktopAXElementSummary(index: 1, role: "AXButton", title: "搜索", centerX: 600, centerY: 80, width: 120, height: 32)
            ]
        )

        let agent = MacDesktopAgent(
            observer: { mockObs },
            planner: { ctx, _ in
                if ctx.stepIndex == 1 {
                    return DesktopAgentPlanResult(
                        decision: DesktopAgentStepDecision(thought: "点搜索", action: .click(x: 600, y: 80, elementIndex: 1)),
                        route: .localLLM,
                        outbound: .none,
                        provider: "mock-vl"
                    )
                }
                return DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(thought: "第二步", action: .typeText(text: "三体", submit: true)),
                    route: .localLLM,
                    outbound: .none,
                    provider: "mock-vl"
                )
            },
            executor: { action, _ in
                if case .click = action {
                    step1Executed = true
                    // Simulate user hitting Esc right after step 1 begins executing!
                    let triggered = palette.overlay.triggerEscapeTakeover(notifyCallback: true)
                    #expect(triggered)
                    // Duplicate Esc press is idempotent
                    #expect(!palette.overlay.triggerEscapeTakeover(notifyCallback: true))
                } else {
                    step2Executed = true
                }
            },
            postActionDelayMs: 0,
            sleep: { _ in }
        )

        let config = DesktopAgentRunConfig(
            goal: "在优酷搜索三体",
            requestedApp: "优酷",
            maxSteps: 4,
            desktopEnabled: true,
            memberRole: .owner,
            policy: .local,
            localVisionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b"),
            cancellationToken: token
        )

        let outcome = await agent.run(
            config: config,
            onVisualEvent: controller.onDesktopAgentVisualEvent
        )

        #expect(step1Executed)
        #expect(!step2Executed)
        #expect(token.isCancelled)
        #expect(outcome.status == .cancelled)
        #expect(palette.desktopAgentHUD.phase == .cancelled)
        #expect(palette.desktopAgentHUD.bannerText.contains("已交还控制权"))
        #expect(!palette.desktopAgentHUD.isRunning)
        #expect(!palette.overlay.hasVisibleHUDPanels)
        #expect(!palette.overlay.isEscapeMonitorInstalled)
    }

    @Test @MainActor
    func orbOneClickStopInterruptsActiveDesktopControlCleanly() {
        let controller = Controller(hub: nil)
        let palette = QuickPaletteModel(controller)
        defer { palette.overlay.hideAll() }

        #expect(!palette.canStopActiveTask)

        let token = DesktopAgentCancellationToken()
        controller.activeDesktopCancelToken = token
        controller.onDesktopAgentVisualEvent?(DesktopAgentVisualEvent(
            stepIndex: 1,
            maxSteps: 5,
            goal: "打开备忘录",
            summary: "打开应用「备忘录」",
            actionKind: "open_app",
            phase: .started
        ))
        #expect(palette.canStopActiveTask)
        #expect(palette.desktopAgentHUD.isRunning)

        palette.stopCurrentTask()
        #expect(token.isCancelled)
        #expect(controller.activeDesktopCancelToken == nil)
        #expect(!palette.desktopAgentHUD.isRunning)
        #expect(palette.desktopAgentHUD.phase == .cancelled)
        #expect(palette.desktopAgentHUD.bannerText.contains("已交还控制权"))
    }

    // MARK: - 3. Global Transparent Overlay Canvas, Click-Through, Preference Persistence & Conversational Config

    @Test @MainActor
    func transparentOverlayCanvasModeClickThroughEscExitAndIsolatedPersistence() throws {
        let standard = UserDefaults.standard
        let hostCanvasBefore = standard.object(forKey: MacCanvasDisplayMode.preferenceKey) as? String

        let (defaults, suite) = try makeIsolatedDefaults("canvas-overlay")
        defer { defaults.removePersistentDomain(forName: suite) }

        let panel = DesktopCanvasPanel(defaults: defaults)
        defer { panel.close() }

        #expect(panel.displayMode == .card)
        #expect(!panel.isClickThrough)
        #expect(!panel.hasVisiblePanels)

        // Open blank sketchpad, draw a stroke, switch to Global Transparent Overlay Mode
        panel.openBlankSketchpad(title: "批注测试")
        #expect(panel.isVisible)
        let stroke = MacCanvasStroke(
            points: [CGPoint(x: 0.15, y: 0.25), CGPoint(x: 0.45, y: 0.55), CGPoint(x: 0.75, y: 0.35)],
            colorHex: MacCanvasColorPreset.presets[2].hex,
            lineWidth: 6.0
        )
        panel.state.appendStroke(stroke)

        panel.setDisplayMode(.transparentOverlay, persist: true)
        #expect(panel.displayMode == .transparentOverlay)
        #expect(panel.state.strokes.count == 1)
        #expect(MacCanvasDisplayMode.load(from: defaults) == .transparentOverlay)
        // Must NEVER pollute host UserDefaults.standard!
        #expect((standard.object(forKey: MacCanvasDisplayMode.preferenceKey) as? String) == hostCanvasBefore)

        // Click-through toggle works in transparentOverlay mode and preserves strokes
        panel.setClickThrough(true)
        #expect(panel.isClickThrough)
        let exportedPNG = try #require(panel.state.compositeImageData())
        #expect(exportedPNG.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])) // Valid PNG
        #expect(CGImageSourceCreateWithData(exportedPNG as CFData, nil) != nil)

        // Switching back to card automatically disables click-through and persists preference
        panel.setDisplayMode(.card, persist: true)
        #expect(panel.displayMode == .card)
        #expect(!panel.isClickThrough)
        #expect(panel.state.strokes.count == 1)
        #expect(MacCanvasDisplayMode.load(from: defaults) == .card)

        // Click-through is ignored in card mode
        panel.setClickThrough(true)
        #expect(!panel.isClickThrough)

        // Switch back to transparentOverlay and verify Esc exits cleanly
        panel.setDisplayMode(.transparentOverlay, persist: false)
        #expect(panel.handleEscapeKey())
        #expect(!panel.isVisible)
        #expect(panel.state.strokes.isEmpty)
        #expect(!panel.isClickThrough)
        // Test-isolation guarantee: 0 real NSPanels & 0 Esc monitors!
        #expect(!panel.hasVisiblePanels)
        #expect(!panel.isEscapeMonitorInstalled)

        // New panel reading same isolated defaults restores last persisted preference (.card)
        let restored = DesktopCanvasPanel(defaults: defaults)
        #expect(restored.displayMode == .card)
    }

    @Test @MainActor
    func conversationalCanvasModeConfigPersistsAcrossControllerRealtimeAndPreservesKVPrefix() async throws {
        let standard = UserDefaults.standard
        let hostCanvasBefore = standard.object(forKey: MacCanvasDisplayMode.preferenceKey) as? String

        // 1. Offline parser accepts natural Chinese commands & suppresses negations
        let toOverlay = ConversationalConfigParser.parse("以后画板默认用全局透明模式")
        #expect(toOverlay?.action == .setCanvasMode)
        #expect(toOverlay?.canvasMode == MacCanvasDisplayMode.transparentOverlay.rawValue)

        let toCard = ConversationalConfigParser.parse("切回卡片画板")
        #expect(toCard?.action == .setCanvasMode)
        #expect(toCard?.canvasMode == MacCanvasDisplayMode.card.rawValue)

        for suppressed in ["先别改画板模式", "不要切回卡片画板", "如果以后画板默认用全局透明模式"] {
            #expect(ConversationalConfigParser.parse(suppressed) == nil, "Must suppress: \(suppressed)")
        }

        // 2. Controller fast path + Settings conversational config + summary output
        let sandbox = try makeTempDir("canvas-config")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: sandbox.appendingPathComponent("audit.jsonl"))
        )
        #expect(controller.canvasDefaultMode == .card)
        #expect(controller.desktopCanvas.displayMode == .card)

        let switchFB = await controller.handle(.text("以后画板默认用全局透明模式"), auditSource: .mac)
        #expect(switchFB.warning != true)
        #expect(controller.canvasDefaultMode == .transparentOverlay)
        #expect(controller.desktopCanvas.displayMode == .transparentOverlay)
        #expect(MacCanvasDisplayMode.load(from: controller.defaultsStore) == .transparentOverlay)

        let summaryText = await controller.buildConfigSummary().formattedSummary()
        #expect(summaryText.contains("全局透明叠加"))

        let settingsRes = await controller.applyConversationalConfig("切回卡片画板", source: .mac)
        #expect(settingsRes.ok)
        #expect(controller.canvasDefaultMode == .card)
        #expect(controller.desktopCanvas.displayMode == .card)
        #expect(MacCanvasDisplayMode.load(from: controller.defaultsStore) == .card)

        // 3. RealtimeHub assistant_config parity
        let rtTurnID = UUID()
        controller.beginRealtimeTurn(id: rtTurnID, request: "画板改全局透明")
        let rtJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-canvas-mode-1",
                name: CompatibleBrain.assistantConfigToolName,
                arguments: #"{"action":"set_canvas_mode","canvas_mode":"transparentOverlay"}"#
            ),
            turnID: rtTurnID
        )
        #expect(rtJSON.contains("\"ok\":true"))
        #expect(controller.canvasDefaultMode == .transparentOverlay)
        #expect(controller.desktopCanvas.displayMode == .transparentOverlay)

        // 4. Zero KV prefix regression in CompatibleBrain when unconfigured
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)
        let baseline = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"], richMedia: .none)
        let baselineStr = String(decoding: baseline, as: UTF8.self)
        #expect(!baselineStr.contains("set_canvas_mode"))

        let withCanvas = try brain.buildPrewarmRequestBody(
            fixtures: ["客厅灯"],
            richMedia: CompatibleBrain.RichMediaCapabilities(canUseMacCanvas: true)
        )
        #expect(String(decoding: withCanvas, as: UTF8.self).contains("set_canvas_mode"))

        // 5. Host UserDefaults.standard untouched
        #expect((standard.object(forKey: MacCanvasDisplayMode.preferenceKey) as? String) == hostCanvasBefore)
    }
}
