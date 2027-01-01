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

    @Test @MainActor func offscreenMiniDockOrbRendersCleanly() {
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
        host.frame = NSRect(origin: .zero, size: MiniDockVisualState.panelSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.frame.size == MiniDockVisualState.panelSize)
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
