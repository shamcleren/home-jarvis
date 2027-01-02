import AppKit
import Foundation
import SwiftUI
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private typealias JSONObj = [String: Any]

private func makeMockToolReply(name: String, arguments: String) throws -> (Data, Int) {
    let payload: JSONObj = [
        "id": "chatcmpl-smart-ui",
        "object": "chat.completion",
        "choices": [[
            "index": 0,
            "finish_reason": "tool_calls",
            "message": [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_ui_1",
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

@Suite struct SmartUIConfigTests {

    // MARK: - 1. Mini Dock Visual State, Geometry & Edge Snapping

    @Test func miniDockVisualStateResolutionAndDimensions() {
        #expect((32...38).contains(MiniDockVisualState.iconDiameter))
        #expect(MiniDockVisualState.panelSize.width >= MiniDockVisualState.iconDiameter + 8)
        #expect(MiniDockVisualState.panelSize.height >= MiniDockVisualState.iconDiameter + 8)

        let ready = MiniDockVisualState.resolve(
            isListening: false,
            isThinking: false,
            isSpeaking: false,
            hasPendingConfirmation: false,
            hasServiceIssue: false,
            isOnline: true
        )
        #expect(ready == .ready)
        #expect(!ready.showsAnimatedMotion)
        #expect(ready.tooltip.contains("点击展开"))
        #expect(!ready.tooltip.contains("Jar..."))

        let listening = MiniDockVisualState.resolve(
            isListening: true,
            isThinking: true,
            isSpeaking: false,
            hasPendingConfirmation: false,
            hasServiceIssue: false,
            isOnline: true
        )
        #expect(listening == .listening)
        #expect(listening.showsAnimatedMotion)

        let thinking = MiniDockVisualState.resolve(
            isListening: false,
            isThinking: true,
            isSpeaking: false,
            hasPendingConfirmation: false,
            hasServiceIssue: false,
            isOnline: true
        )
        #expect(thinking == .thinking)
        #expect(thinking.showsAnimatedMotion)

        let speaking = MiniDockVisualState.resolve(
            isListening: false,
            isThinking: true,
            isSpeaking: true,
            hasPendingConfirmation: false,
            hasServiceIssue: false,
            isOnline: true
        )
        #expect(speaking == .speaking)
        #expect(speaking.showsAnimatedMotion)

        let pending = MiniDockVisualState.resolve(
            isListening: true,
            isThinking: true,
            isSpeaking: true,
            hasPendingConfirmation: true,
            hasServiceIssue: false,
            isOnline: true
        )
        #expect(pending == .attention(.pendingConfirmation))

        let issue = MiniDockVisualState.resolve(
            isListening: false,
            isThinking: false,
            isSpeaking: false,
            hasPendingConfirmation: false,
            hasServiceIssue: true,
            isOnline: true
        )
        #expect(issue == .attention(.offlineOrIssue))
    }

    @Test func miniDockEdgeSnappingAndOriginPersistence() throws {
        let suiteName = "jarvis.test.minidock.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let size = MiniDockVisualState.panelSize

        let rightSnap = PalettePlacement.snapToEdge(origin: CGPoint(x: 1120, y: 600), size: size, in: visible, inset: 12)
        #expect(rightSnap.x == visible.maxX - size.width - 12)
        #expect(rightSnap.y == 600)

        let leftSnap = PalettePlacement.snapToEdge(origin: CGPoint(x: 180, y: 950), size: size, in: visible, inset: 12)
        #expect(leftSnap.x == visible.minX + 12)
        #expect(leftSnap.y == visible.maxY - size.height - 12)

        #expect(PalettePlacement.savedMiniDockOrigin(in: defaults) == nil)
        PalettePlacement.saveMiniDockOrigin(rightSnap, to: defaults)
        #expect(PalettePlacement.savedMiniDockOrigin(in: defaults) == rightSnap)
        PalettePlacement.saveMiniDockOrigin(nil, to: defaults)
        #expect(PalettePlacement.savedMiniDockOrigin(in: defaults) == nil)
    }

    @Test @MainActor func offscreenMiniDockOrbRendersCleanly() throws {
        let controller = Controller(hub: nil)
        let vm = QuickPaletteModel(controller)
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
            unpin: {}
        )
        let host = NSHostingView(rootView: orb)
        PalettePanel.configureTransparentHostingView(host)
        host.frame = NSRect(origin: .zero, size: MiniDockVisualState.panelSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.frame.size == MiniDockVisualState.panelSize)

        // Render into a Retina bitmap and verify zero clipping/dark square edge along all 4 outer borders.
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let w = bitmap.pixelsWide
        let h = bitmap.pixelsHigh
        #expect(w >= Int(MiniDockVisualState.panelSize.width))
        #expect(h >= Int(MiniDockVisualState.panelSize.height))

        // Center of the circular orb must be visibly rendered.
        let centerAlpha = bitmap.colorAt(x: w / 2, y: h / 2)?.alphaComponent ?? 0
        #expect(centerAlpha > 0.85)

        // Every outer border pixel must be 100% transparent (alpha == 0) — proving zero rectangular shadow/box clipping.
        for x in 0..<w {
            let topAlpha = bitmap.colorAt(x: x, y: 0)?.alphaComponent ?? 1
            let bottomAlpha = bitmap.colorAt(x: x, y: h - 1)?.alphaComponent ?? 1
            #expect(topAlpha < 0.01)
            #expect(bottomAlpha < 0.01)
        }
        for y in 0..<h {
            let leftAlpha = bitmap.colorAt(x: 0, y: y)?.alphaComponent ?? 1
            let rightAlpha = bitmap.colorAt(x: w - 1, y: y)?.alphaComponent ?? 1
            #expect(leftAlpha < 0.01)
            #expect(rightAlpha < 0.01)
        }
    }

    @Test @MainActor func miniDockWindowChromeAndTransparentHaloSizing() {
        // Generous halo margin prevents circular glow/shadow from ever clipping at panel bounds.
        #expect(MiniDockVisualState.haloPadding >= 12)
        #expect(MiniDockVisualState.panelSize.width >= MiniDockVisualState.iconDiameter + 24)
        #expect(MiniDockVisualState.panelSize.height >= MiniDockVisualState.iconDiameter + 24)

        let orbPanel = PalettePanel(
            contentRect: NSRect(origin: .zero, size: MiniDockVisualState.panelSize),
            ignoresMouse: false,
            role: .miniDockOrb
        )
        #expect(orbPanel.isOpaque == false)
        #expect(orbPanel.backgroundColor == .clear)
        #expect(orbPanel.hasShadow == false)
        #expect(orbPanel.styleMask.contains(.borderless))
        #expect(orbPanel.styleMask.contains(.nonactivatingPanel))
        #expect(orbPanel.titlebarAppearsTransparent)
        #expect(orbPanel.titleVisibility == .hidden)
        #expect(orbPanel.isMovableByWindowBackground == false)

        let host = NSView(frame: NSRect(origin: .zero, size: MiniDockVisualState.panelSize))
        PalettePanel.configureTransparentHostingView(host)
        #expect(host.wantsLayer)
        #expect(host.layer?.isOpaque == false)
        #expect(host.layer?.backgroundColor == NSColor.clear.cgColor)
        #expect(host.layer?.borderWidth == 0)
        #expect(host.layer?.shadowOpacity == 0)

        let expandedPanel = PalettePanel(
            contentRect: NSRect(x: 0, y: 0, width: 524, height: 64),
            ignoresMouse: false,
            role: .expandedCommandBar
        )
        #expect(expandedPanel.isOpaque == false)
        #expect(expandedPanel.backgroundColor == .clear)
        #expect(expandedPanel.hasShadow == false)

        expandedPanel.applyChrome(for: .expandedCommandBar, expandedShadow: true)
        #expect(expandedPanel.isOpaque == false)
        #expect(expandedPanel.backgroundColor == .clear)
        #expect(expandedPanel.hasShadow == true)

        expandedPanel.applyChrome(for: .expandedCommandBar, expandedShadow: false)
        #expect(expandedPanel.hasShadow == false)

        // Switching orb role always guarantees shadow stays off.
        orbPanel.hasShadow = true
        orbPanel.applyChrome(for: .miniDockOrb)
        #expect(orbPanel.hasShadow == false)
    }

    @Test func miniDockVisualStatesAndLowPowerMotionPolicy() {
        let acting = MiniDockVisualState.resolve(
            isListening: false,
            isThinking: true,
            isSpeaking: false,
            hasPendingConfirmation: false,
            hasServiceIssue: false,
            isOnline: true,
            isExecutingTool: true
        )
        #expect(acting == .acting)
        #expect(acting.showsAnimatedMotion)
        #expect(!acting.showsAmbientIdleMotion)
        #expect(acting.statusTitle.contains("工具执行"))

        // Every state has a distinct color temperature for clear peripheral recognition.
        let allStates: [MiniDockVisualState] = [
            .ready, .listening, .thinking, .acting, .speaking,
            .attention(.pendingConfirmation), .attention(.offlineOrIssue)
        ]
        let uniqueColors = Set(allStates.map { "\($0.accentRGB.red)-\($0.accentRGB.green)-\($0.accentRGB.blue)" })
        #expect(uniqueColors.count == allStates.count)

        // Standby runs ultra-low-power CA ambient motion only, never the high-cadence TimelineView.
        let idleVisible = MiniDockMotionPolicy.resolve(state: .ready, isOrbVisible: true, reduceMotion: false)
        #expect(idleVisible.runAmbientIdleAnimations == true)
        #expect(idleVisible.runActiveTimeline == false)

        // Working states run the active reactive timeline and pause idle standby CA loop.
        for activeState in [MiniDockVisualState.listening, .thinking, .acting, .speaking] {
            let policy = MiniDockMotionPolicy.resolve(state: activeState, isOrbVisible: true, reduceMotion: false)
            #expect(policy.runAmbientIdleAnimations == false)
            #expect(policy.runActiveTimeline == true)
        }

        // Reduce Motion disables all animation cleanly across every state.
        for state in allStates {
            let reduced = MiniDockMotionPolicy.resolve(state: state, isOrbVisible: true, reduceMotion: true)
            #expect(reduced.runAmbientIdleAnimations == false)
            #expect(reduced.runActiveTimeline == false)

            // Hidden / expanded orb never spins background animations.
            let hidden = MiniDockMotionPolicy.resolve(state: state, isOrbVisible: false, reduceMotion: false)
            #expect(hidden.runAmbientIdleAnimations == false)
            #expect(hidden.runActiveTimeline == false)
        }
    }

    @Test func anchoredExpandedLayoutAlignsTopTrailingAndTopLeadingSafely() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let expandedSize = CGSize(width: 524, height: 64)
        let dockSize = MiniDockVisualState.panelSize
        let halo = MiniDockVisualState.haloPadding

        // 1. Default top-right docked orb anchors expanded panel at topTrailing.
        let rightOrbOrigin = PalettePlacement.topRightOrigin(size: dockSize, in: visible, inset: 4)
        let rightOrbFrame = CGRect(origin: rightOrbOrigin, size: dockSize)
        let rightLayout = PalettePlacement.anchoredExpandedLayout(
            expandedSize: expandedSize,
            orbFrame: rightOrbFrame,
            in: visible
        )
        #expect(rightLayout.anchor == .topTrailing)
        #expect(rightLayout.frame.minX >= visible.minX)
        #expect(rightLayout.frame.maxX <= visible.maxX)
        #expect(rightLayout.frame.maxY <= visible.maxY)
        // Visual card right edge aligns with visual orb right edge.
        #expect(abs((rightLayout.frame.maxX - 8) - (rightOrbFrame.maxX - halo)) < 0.5)
        #expect(abs((rightLayout.frame.maxY - 8) - (rightOrbFrame.maxY - halo)) < 0.5)

        // 2. Left-edge dragged orb anchors expanded panel at topLeading without clipping off-screen.
        let leftOrbFrame = CGRect(origin: CGPoint(x: 4, y: 760), size: dockSize)
        let leftLayout = PalettePlacement.anchoredExpandedLayout(
            expandedSize: expandedSize,
            orbFrame: leftOrbFrame,
            in: visible
        )
        #expect(leftLayout.anchor == .topLeading)
        #expect(leftLayout.frame.minX >= visible.minX)
        #expect(leftLayout.frame.maxX <= visible.maxX)
        #expect(abs((leftLayout.frame.minX + 8) - (leftOrbFrame.minX + halo)) < 0.5)

        // 3. Unpinned (no orb) falls back to top-center Spotlight placement.
        let unpinned = PalettePlacement.anchoredExpandedLayout(
            expandedSize: expandedSize,
            orbFrame: nil,
            in: visible
        )
        #expect(unpinned.anchor == .top)
        #expect(unpinned.frame.origin == PalettePlacement.topCenterOrigin(size: expandedSize, in: visible))
    }

    @Test func miniDockTransitionStateMachinePreventsRapidClickRaces() {
        var sm = MiniDockTransitionState()
        #expect(sm.phase == .collapsed)
        #expect(!sm.isExpanded)
        #expect(!sm.expandedPanelHasShadow)
        #expect(!sm.orbPanelHasShadow)

        // Rapid expand -> collapse -> re-expand before timers complete
        let t1 = sm.beginExpand(reduceMotion: false)
        #expect(sm.phase == .expanding)
        #expect(sm.isExpanded)
        #expect(!sm.expandedPanelIgnoresMouse)

        let t2 = sm.beginCollapse(reduceMotion: false)
        #expect(sm.phase == .collapsing)
        #expect(!sm.isExpanded)
        #expect(sm.expandedPanelIgnoresMouse)
        #expect(!sm.expandedPanelHasShadow)
        #expect(!sm.orbPanelHasShadow)

        // Stale expand completion from t1 MUST be ignored.
        #expect(sm.completeExpand(for: t1) == false)
        #expect(sm.phase == .collapsing)

        // Rapid re-expand before collapse finishes
        let t3 = sm.beginExpand(reduceMotion: false)
        #expect(sm.phase == .expanding)
        #expect(!sm.expandedPanelIgnoresMouse)

        // Stale collapse completion from t2 MUST be ignored.
        #expect(sm.completeCollapse(for: t2) == false)
        #expect(sm.phase == .expanding)

        // Valid expand completion transitions cleanly to .expanded with panel shadow enabled.
        #expect(sm.completeExpand(for: t3) == true)
        #expect(sm.phase == .expanded)
        #expect(sm.expandedPanelHasShadow == true)
        #expect(sm.orbPanelHasShadow == false)

        // Collapse clears expanded shadow immediately and settles to .collapsed.
        let t4 = sm.beginCollapse(reduceMotion: false)
        #expect(sm.expandedPanelHasShadow == false)
        #expect(sm.completeCollapse(for: t4) == true)
        #expect(sm.phase == .collapsed)

        // Reduce Motion completes synchronously without lingering intermediate phases.
        _ = sm.beginExpand(reduceMotion: true)
        #expect(sm.phase == .expanded)
        #expect(sm.expandedPanelHasShadow == true)
        _ = sm.beginCollapse(reduceMotion: true)
        #expect(sm.phase == .collapsed)
        #expect(sm.expandedPanelHasShadow == false)
    }

    @Test @MainActor func companionRapidExpandCollapsePreservesChromeResponsivenessAndDraggedOrigin() async throws {
        let suiteName = "jarvis.test.companion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = Controller(hub: nil)
        let companion = Companion(
            controller,
            defaults: defaults,
            installHotkeys: false,
            startObservation: false,
            activateAppOnExpand: false
        )
        defer { companion.stop() }
        companion.reduceMotionOverride = false
        companion.transitionTimingOverride = (expand: .milliseconds(35), collapse: .milliseconds(35))

        companion.setPinned(true)
        let pill = try #require(companion.pillPanel)
        let input = try #require(companion.inputPanel)
        #expect(pill.isOpaque == false)
        #expect(pill.backgroundColor == .clear)
        #expect(pill.hasShadow == false)
        #expect(companion.vm.isOrbVisible == true)

        // Simulate user dragging the orb to a custom position and releasing to snap.
        companion.moveDock(to: CGPoint(x: 90, y: 420))
        companion.finishDockDrag()
        let savedOrigin = try #require(PalettePlacement.savedMiniDockOrigin(in: defaults))
        #expect(pill.hasShadow == false)

        // Rapid alternating expand/collapse clicks simulating frantic toggling.
        for _ in 0..<3 {
            companion.expandInput()
            try await Task.sleep(for: .milliseconds(10))
            companion.collapseInput()
            try await Task.sleep(for: .milliseconds(10))
        }

        // Wait for final collapse settle and verify zero stuck opacity, shadow, or lost drag origin.
        try await Task.sleep(for: .milliseconds(80))
        #expect(companion.transitionState.phase == .collapsed)
        #expect(companion.vm.isExpanded == false)
        #expect(companion.vm.panelPresentationVisible == false)
        #expect(companion.vm.isOrbVisible == true)
        #expect(companion.vm.orbPresentationVisible == true)
        #expect(pill.hasShadow == false)
        #expect(pill.isOpaque == false)
        #expect(pill.backgroundColor == .clear)
        #expect(pill.alphaValue == 1.0)
        #expect(pill.ignoresMouseEvents == false)
        #expect(input.hasShadow == false)
        #expect(input.isVisible == false)
        #expect(PalettePlacement.savedMiniDockOrigin(in: defaults) == savedOrigin)

        // Expand cleanly and verify expanded shadow, responsiveness, and paused orb animation.
        companion.expandInput()
        try await Task.sleep(for: .milliseconds(80))
        #expect(companion.transitionState.phase == .expanded)
        #expect(companion.vm.isExpanded == true)
        #expect(companion.vm.panelPresentationVisible == true)
        #expect(companion.vm.isOrbVisible == false)
        #expect(input.isOpaque == false)
        #expect(input.backgroundColor == .clear)
        #expect(input.hasShadow == true)
        #expect(input.alphaValue == 1.0)
        #expect(input.ignoresMouseEvents == false)
        #expect(pill.hasShadow == false)
        #expect(PalettePlacement.savedMiniDockOrigin(in: defaults) == savedOrigin)
    }

    // MARK: - 2. Conversational Config Parser & Redaction Guardrails

    @Test func conversationalConfigParserHandlesCommonIntentsAndBlocksNegations() {
        #expect(ConversationalConfigParser.parse("查看当前配置")?.action == .getSummary)
        #expect(ConversationalConfigParser.parse("现在是什么模式")?.action == .getSummary)

        let local = ConversationalConfigParser.parse("切到纯本地模式")
        #expect(local?.action == .setPolicy)
        #expect(local?.dataPolicy == DataPolicy.local.rawValue)

        let hybrid = ConversationalConfigParser.parse("切到混合模式")
        #expect(hybrid?.action == .setPolicy)
        #expect(hybrid?.dataPolicy == DataPolicy.hybrid.rawValue)

        let butler = ConversationalConfigParser.parse("换成温柔管家")
        #expect(butler?.action == .setPersona)
        #expect(AssistantConfigPayload.parsePersonaStyle(butler?.style) == .butler)

        let title = ConversationalConfigParser.parse("以后叫我主人")
        #expect(title?.action == .setPersona)
        #expect(title?.userTitle == "主人")

        let muteWake = ConversationalConfigParser.parse("静音唤醒词")
        #expect(muteWake?.action == .setPolicy)
        #expect(muteWake?.wakeWordEnabled == false)

        let voice = ConversationalConfigParser.parse("换成云希男声")
        #expect(voice?.action == .setVoice)
        #expect(voice?.voicePreset == LocalTTSPreset.kokoroYunxi.id)

        let strict = ConversationalConfigParser.parse("开启严格确认")
        #expect(strict?.action == .setPolicy)
        #expect(strict?.confirmationMode == ExecutionConfirmationMode.strict.rawValue)

        let alias = ConversationalConfigParser.parse("把书房壁灯归到卧室灯")
        #expect(alias?.action == .bindRoomAlias)
        #expect(alias?.room == "卧室灯")
        #expect(alias?.deviceName == "书房壁灯")

        // Negation / hypothetical / reported speech must NOT mutate settings
        #expect(ConversationalConfigParser.parse("先别改模式") == nil)
        #expect(ConversationalConfigParser.parse("如果切到混合模式会怎样") == nil)
        #expect(ConversationalConfigParser.parse("不要切到混合模式") == nil)
    }

    @Test func summaryRedactsSecretPatternsCompletely() {
        let raw = "模型 key=sk-proj-abc1234567890xyz token: AIzaSyDemoSecretKey1234567890 Bearer eyJhbGciOiJIUzI1NiJ9"
        let clean = AssistantConfigSummary.redactSensitive(raw)
        #expect(!clean.contains("sk-proj"))
        #expect(!clean.contains("AIzaSy"))
        #expect(!clean.contains("eyJhbGci"))
        #expect(clean.contains("[已隐藏]"))
    }

    // MARK: - 3. Conversational Settings Execution, Sync & Security Guardrails

    @Test @MainActor func conversationalSettingsExecutesSyncsAndEnforcesRoleAndRelaxationGuardrails() async throws {
        let suiteName = "jarvis.test.conv-settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-smartui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        let sceneStore = FamilySceneStore(fileURL: tempDir.appendingPathComponent("scenes.json"))
        let memberStore = FamilyMemberStore(fileURL: tempDir.appendingPathComponent("members.json"))

        let noKeychainCompatible = CompatibleSettings.CredentialStore(
            load: { _ in nil },
            save: { _, _ in Issue.record("不得触发兼容钥匙串写入") },
            delete: { _ in }
        )
        let noKeychainSpeech = LocalSpeechSettings.CredentialStore(
            load: { _ in nil },
            save: { _, _ in Issue.record("不得触发语音钥匙串写入") },
            delete: { _ in }
        )

        let controller = Controller(
            hub: nil,
            familySceneStore: sceneStore,
            familyMemberStore: memberStore,
            auditLogStore: auditStore
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatible,
            speechStore: noKeychainSpeech,
            cloudKeyLoader: { _ in nil }
        )
        controller.activeMemberRole = .owner

        let initialRevision = controller.configRevision

        // 1. Query summary (read-only, sanitized)
        let summaryResult = await controller.applyConversationalConfig("查看当前配置", speechStore: noKeychainSpeech)
        #expect(summaryResult.ok)
        #expect(summaryResult.reply.contains("运行模式"))
        #expect(summaryResult.reply.contains("人设"))
        #expect(!summaryResult.reply.contains("sk-"))

        // 2. Persona update drives immediate sync via configRevision & UserDefaults
        let personaResult = await controller.applyConversationalConfig("换成温柔管家", speechStore: noKeychainSpeech)
        #expect(personaResult.ok)
        #expect(controller.persona.style == .butler)
        #expect(AssistantPersona.load(from: defaults).style == .butler)
        #expect(controller.configRevision > initialRevision)

        // 3. Voice preset update without Keychain access
        let voiceResult = await controller.applyConversationalConfig("换成云希男声", speechStore: noKeychainSpeech)
        #expect(voiceResult.ok)
        #expect(LocalSpeechSettings.savedTTS(in: defaults).voice == LocalTTSPreset.kokoroYunxi.voice)

        // 4. Switch to Apple system voice & mute wake word
        let sysVoice = await controller.applyConversationalConfig("换成系统语音", speechStore: noKeychainSpeech)
        #expect(sysVoice.ok)
        #expect(LocalSpeechSettings.savedTTS(in: defaults).mode == .appleSystem)

        let wakeOff = await controller.applyConversationalConfig("静音唤醒词", speechStore: noKeychainSpeech)
        #expect(wakeOff.ok)
        #expect(controller.wakeWordConfig.enabled == false)

        // 5. Confirmation strictness tightened then tested for relaxation guardrail
        let strictRes = await controller.applyConversationalConfig("开启严格确认", speechStore: noKeychainSpeech)
        #expect(strictRes.ok)
        #expect(controller.confirmationMode == .strict)

        // Hedging / ambiguous relaxation attempt MUST be blocked even for owner
        do {
            _ = try await controller.performAssistantConfig(
                AssistantConfigPayload(action: .setPolicy, dataPolicy: DataPolicy.hybrid.rawValue),
                entry: .compatible,
                sentence: "可以切到混合模式吗？",
                speechStore: noKeychainSpeech
            )
            Issue.record("含糊试探语句不应允许放宽隐私出网策略")
        } catch {
            #expect(controller.dataPolicy == .local)
        }

        // Explicit owner relaxation succeeds and records relaxed tag in audit log
        let hybridRes = await controller.applyConversationalConfig("切到混合模式", speechStore: noKeychainSpeech)
        #expect(hybridRes.ok)
        #expect(controller.dataPolicy == .hybrid)
        #expect(BrainSettings.savedDataPolicy(defaults) == .hybrid)

        // 6. Non-owner MUST NOT change privacy policy or confirmation strictness
        controller.activeMemberRole = .member
        let deniedMember = await controller.applyConversationalConfig("切到纯本地模式", speechStore: noKeychainSpeech)
        #expect(!deniedMember.ok)
        #expect(controller.dataPolicy == .hybrid)

        controller.activeMemberRole = .child
        let deniedChild = await controller.applyConversationalConfig("换成简洁干练", speechStore: noKeychainSpeech)
        #expect(!deniedChild.ok)
        #expect(controller.persona.style == .butler)

        // Child CAN still read sanitized summary without mutating anything
        let childSummary = await controller.applyConversationalConfig("查看当前配置", speechStore: noKeychainSpeech)
        #expect(childSummary.ok)
        #expect(childSummary.reply.contains("混合模式"))

        // 7. Settings bar LLM fallback executes valid `assistant_config` and strictly blocks non-config actions (e.g. media_control)
        controller.activeMemberRole = .owner
        let validFallbackBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { _ in
            try makeMockToolReply(name: CompatibleBrain.assistantConfigToolName, arguments: #"{"action":"set_persona","user_title":"老板"}"#)
        }
        controller.configureCompatible(validFallbackBrain)
        let llmFallbackOk = await controller.applyConversationalConfig("用更正式一点的称呼招呼我吧", speechStore: noKeychainSpeech)
        #expect(llmFallbackOk.ok)
        #expect(controller.persona.userTitle == "老板")

        let rogueBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b"
        ) { _ in
            try makeMockToolReply(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
        }
        controller.configureCompatible(rogueBrain)
        let blockedMedia = await controller.applyConversationalConfig("顺手帮我把背景音乐停一下吧", speechStore: noKeychainSpeech)
        #expect(!blockedMedia.ok)
        #expect(blockedMedia.reply.contains("主对话窗口"))

        // Audit log must contain recorded relaxed policy + denied attempts
        let audits = await auditStore.list(limit: 30)
        #expect(audits.contains { $0.actionsExecuted.contains(where: { $0.contains("set_policy(relaxed)") }) })
        #expect(audits.filter { !$0.verified }.count >= 3)
    }

    // MARK: - 4. RealtimeHub & Cloud Tool Integration

    @Test @MainActor func realtimeHubExposesAndExecutesAssistantConfigWithRoleGuardrails() async throws {
        let suiteName = "jarvis.test.rt-config.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-rtcfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in }),
            speechStore: LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in }),
            cloudKeyLoader: { _ in nil }
        )
        controller.activeMemberRole = .owner

        let tools = controller.realtimeHub.buildTools()
        #expect(tools.contains { $0.name == CompatibleBrain.assistantConfigToolName })

        let turnID = UUID()
        let summaryOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "c1", name: CompatibleBrain.assistantConfigToolName, arguments: #"{"action":"get_summary"}"#),
            turnID: turnID
        )
        #expect(summaryOut.contains(#""ok":true"#))
        #expect(summaryOut.contains("运行模式"))

        let personaOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "c2", name: CompatibleBrain.assistantConfigToolName, arguments: #"{"action":"set_persona","user_title":"阿明","style":"concise"}"#),
            turnID: turnID
        )
        #expect(personaOut.contains(#""ok":true"#))
        #expect(controller.persona.userTitle == "阿明")
        #expect(controller.persona.style == .concise)

        controller.activeMemberRole = .child
        let deniedOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "c3", name: CompatibleBrain.assistantConfigToolName, arguments: #"{"action":"set_policy","data_policy":"hybrid"}"#),
            turnID: turnID
        )
        #expect(deniedOut.contains(#""ok":false"#))
        #expect(controller.dataPolicy == .local)
    }

    @Test func cloudToolCallAllowsAssistantConfigWithoutScopeField() throws {
        let encoded = try AssistantConfigPayload(action: .setPersona, userTitle: "主人", style: "butler").encodedText()
        let step = ToolCall(.assistantConfig, value: 0, text: encoded, scope: nil)
        let plan = try Plan(reply: "好的，已切换到礼貌管家。", steps: [step]).checked(mediaOnly: false, desktop: false)
        #expect(plan.steps.count == 1)
        #expect(plan.steps[0].action == .assistantConfig)
    }
}
