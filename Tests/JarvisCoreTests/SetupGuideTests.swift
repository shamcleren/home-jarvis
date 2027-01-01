import Testing
@testable import JarvisCore

@Suite("SetupGuide first-run readiness tests")
struct SetupGuideTests {
    @Test("Empty default snapshot reports needsSetup and points to textBrain")
    func emptyDefaultSnapshot() {
        let report = SetupGuide.evaluate(.init())

        #expect(report.checks.count == 6)
        #expect(report.overallStatus == .needsSetup)
        #expect(report.coreReadyCount == 1) // dataBoundary only
        #expect(report.coreTotalCount == 3)
        #expect(report.check(.dataBoundary)?.status == .ready)
        #expect(report.check(.textBrain)?.status == .attention)
        #expect(report.check(.voiceLoop)?.status == .attention)
        #expect(report.check(.homeConnection)?.status == .optional)
        #expect(report.check(.familyCustomization)?.status == .optional)
        #expect(report.check(.optionalExtensions)?.status == .optional)
        #expect(report.nextStepTitle.contains("文本大脑"))
    }

    @Test("Pure local fully configured snapshot reports all 6 checks ready")
    func pureLocalFullyReady() {
        let snapshot = SetupGuide.Snapshot(
            dataPolicy: .local,
            allowLAN: true,
            compatibleEnabled: true,
            compatibleAddress: "http://127.0.0.1:11434/v1",
            compatibleModel: "qwen2.5:7b",
            localLLMReachable: true,
            localASREnabled: true,
            localASRAddress: "http://127.0.0.1:8080/inference",
            localTTSEnabled: true,
            localTTSAddress: "http://127.0.0.1:8880/v1/audio/speech",
            localASRReachable: true,
            localTTSReachable: true,
            homeAssistantAddress: "http://homeassistant.local:8123",
            homeDeviceCount: 18,
            assistantName: "贾维斯",
            memberCount: 3,
            activeMemberRole: .owner,
            libraryRootCount: 1,
            localVisionEnabled: true,
            wakeWordEnabled: true
        )

        let report = SetupGuide.evaluate(snapshot)
        #expect(report.overallStatus == .ready)
        #expect(report.readyCount == 6)
        #expect(report.coreReadyCount == 3)
        #expect(report.nextStepTitle.contains("全部 6 项均已就绪"))
    }

    @Test("Missing voice service or unreachable local TTS surfaces clear attention hint")
    func missingVoiceService() {
        let halfVoice = SetupGuide.Snapshot(
            dataPolicy: .local,
            compatibleEnabled: true,
            compatibleAddress: "http://127.0.0.1:11434/v1",
            compatibleModel: "qwen2.5:7b",
            localASREnabled: true,
            localASRAddress: "http://127.0.0.1:8080/inference",
            localTTSEnabled: false
        )
        let halfReport = SetupGuide.evaluate(halfVoice)
        #expect(halfReport.overallStatus == .partiallyReady)
        #expect(halfReport.check(.textBrain)?.status == .ready)
        #expect(halfReport.check(.voiceLoop)?.status == .attention)
        #expect(halfReport.check(.voiceLoop)?.summary.contains("本地 TTS") == true)
        #expect(halfReport.nextStepTitle.contains("语音闭环"))

        let downTTS = SetupGuide.Snapshot(
            dataPolicy: .local,
            compatibleEnabled: true,
            compatibleAddress: "http://127.0.0.1:11434/v1",
            compatibleModel: "qwen2.5:7b",
            localASREnabled: true,
            localASRAddress: "http://127.0.0.1:8080/inference",
            localTTSEnabled: true,
            localTTSAddress: "http://127.0.0.1:8880/v1/audio/speech",
            localASRReachable: true,
            localTTSReachable: false
        )
        let downReport = SetupGuide.evaluate(downTTS)
        #expect(downReport.check(.voiceLoop)?.status == .attention)
        #expect(downReport.check(.voiceLoop)?.summary.contains("本地 TTS") == true)
    }

    @Test("Hybrid mode with cloud text model and local voice loop is ready")
    func hybridModeReady() {
        let snapshot = SetupGuide.Snapshot(
            dataPolicy: .hybrid,
            compatibleEnabled: false,
            cloudModelLabel: "GPT-5 Mini",
            localASREnabled: true,
            localASRAddress: "http://127.0.0.1:8080/inference",
            localTTSEnabled: true,
            localTTSAddress: "http://127.0.0.1:8880/v1/audio/speech",
            homeAssistantAddress: "http://homeassistant.local:8123",
            homeDeviceCount: 12
        )

        let report = SetupGuide.evaluate(snapshot)
        #expect(report.overallStatus == .ready)
        #expect(report.check(.textBrain)?.status == .ready)
        #expect(report.check(.textBrain)?.summary.contains("GPT-5 Mini") == true)
        #expect(report.check(.voiceLoop)?.status == .ready)
        #expect(report.check(.homeConnection)?.status == .ready)
    }

    @Test("Child mode surfaces clear safety guardrail guidance")
    func childModeGuidance() {
        let snapshot = SetupGuide.Snapshot(
            dataPolicy: .local,
            compatibleEnabled: true,
            compatibleAddress: "http://127.0.0.1:11434/v1",
            compatibleModel: "qwen2.5:7b",
            localASREnabled: true,
            localASRAddress: "http://127.0.0.1:8080/inference",
            localTTSEnabled: true,
            localTTSAddress: "http://127.0.0.1:8880/v1/audio/speech",
            homeAssistantAddress: "http://homeassistant.local:8123",
            homeDeviceCount: 5,
            memberCount: 2,
            activeMemberRole: .child
        )

        let report = SetupGuide.evaluate(snapshot)
        #expect(report.overallStatus == .ready)
        #expect(report.check(.familyCustomization)?.summary.contains("儿童模式") == true)
        #expect(report.nextStepTitle.contains("儿童安全模式"))
    }
}
