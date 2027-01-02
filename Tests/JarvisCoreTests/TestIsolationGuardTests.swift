import AppKit
import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore

@Suite struct TestIsolationGuardTests {
    @Test func liveGUIGuardDetectsTestProcessesAndHonorsExplicitOptIn() {
        #expect(JarvisStorage.isRunningUnitTests)
        #expect(!JarvisStorage.allowsLiveGUISideEffects())

        // Production HomeJarvis.app allows live GUI side effects.
        #expect(JarvisStorage.allowsLiveGUISideEffects(
            environment: [:],
            processName: "HomeJarvis",
            bundlePath: "/Applications/HomeJarvis.app",
            arguments: ["/Applications/HomeJarvis.app/Contents/MacOS/HomeJarvis"]
        ))

        // Automated test processes are blocked by default.
        for name in ["xctest", "swiftpm-testing-helper", "HomeJarvisPackageTests"] {
            #expect(!JarvisStorage.allowsLiveGUISideEffects(
                environment: [:],
                processName: name,
                bundlePath: "/tmp/test",
                arguments: []
            ))
        }
        #expect(!JarvisStorage.allowsLiveGUISideEffects(
            environment: ["XCTestConfigurationFilePath": "/tmp/foo.xctestconfiguration"],
            processName: "HomeJarvis",
            bundlePath: "/Applications/HomeJarvis.app",
            arguments: []
        ))
        #expect(!JarvisStorage.allowsLiveGUISideEffects(
            environment: [:],
            processName: "runner",
            bundlePath: "/tmp/JarvisCoreTests.xctest",
            arguments: []
        ))

        // Explicit opt-in via JARVIS_ALLOW_LIVE_GUI_TESTS=1 unlocks live GUI side effects.
        #expect(JarvisStorage.allowsLiveGUISideEffects(
            environment: [JarvisStorage.allowLiveGUITestsEnvironmentKey: "1"],
            processName: "swiftpm-testing-helper",
            bundlePath: "/tmp/JarvisCoreTests.xctest",
            arguments: []
        ))
    }

    @Test @MainActor func unmockedMacControlAndDesktopOpenAreBlockedInTestsWithoutLaunchingCalculator() async throws {
        // 1. Unmocked MacControlService().openWhitelistedApp("计算器") must throw before NSWorkspace.openApplication.
        do {
            _ = try await MacControlService().openWhitelistedApp("计算器")
            Issue.record("未 mock 的 MacControlService().openWhitelistedApp(\"计算器\") 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
            #expect(error.localizedDescription.contains(JarvisStorage.allowLiveGUITestsEnvironmentKey))
        }

        // 2. Desktop.open("计算器") must throw before NSWorkspace.openApplication.
        do {
            _ = try await Desktop.open("计算器")
            Issue.record("Desktop.open(\"计算器\") 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }

        // 3. Desktop.open for a non-existent app still fails in Desktop.find first (preserves preflight expectations).
        do {
            _ = try await Desktop.open("不存在的测试程序314159")
            Issue.record("不存在的应用应由 Desktop.find 先报错")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("找不到这个应用"))
        }

        // 4. Desktop.activate is also guarded in tests.
        do {
            try await Desktop.activate(NSRunningApplication.current)
            Issue.record("Desktop.activate 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }
    }

    @Test @MainActor func hostInputAudioAndCaptureEntryPointsAreGuardedInTests() async throws {
        // 1. Unmocked Media.perform is blocked before CGEvent / player activation.
        do {
            _ = try await Media.perform(.init(.pause), target: nil)
            Issue.record("未 mock 的 Media.perform 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }

        // 2. Mutating SystemAudio actions are blocked, while read-only systemStatus still works.
        for writeCall in [
            ToolCall(.systemVolume, value: 40),
            ToolCall(.adjustSystemVolume, value: 10),
            ToolCall(.muteSystem),
            ToolCall(.unmuteSystem)
        ] {
            do {
                _ = try SystemAudio.perform(writeCall)
                Issue.record("SystemAudio 写操作 \(writeCall.action.rawValue) 必须在单测环境下被拦截")
            } catch let error as Problem {
                #expect(error.localizedDescription.contains("测试环境已拦截"))
            }
        }
        let readOnlyAudio = try SystemAudio.perform(.init(.systemStatus))
        #expect(readOnlyAudio.contains("系统音量"))

        // 3. ScreenCaptureKit / AX / CGEvent native observers & executors are blocked before TCC or input injection.
        do {
            _ = try await NativeDesktopObserver.capture()
            Issue.record("NativeDesktopObserver.capture 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }

        let dummyObs = DesktopScreenObservation(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            logicalWidth: 1280,
            logicalHeight: 800,
            frontmostAppName: "Finder",
            frontmostBundleID: "com.apple.finder"
        )
        do {
            try await NativeDesktopActionExecutor.execute(.click(x: 100, y: 100, elementIndex: nil), observation: dummyObs)
            Issue.record("NativeDesktopActionExecutor.execute(.click) 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }

        do {
            _ = try await VisionRouter.captureMainDisplayJPEG()
            Issue.record("VisionRouter.captureMainDisplayJPEG 必须在单测环境下被拦截")
        } catch let error as Problem {
            #expect(error.localizedDescription.contains("测试环境已拦截"))
        }
    }

    @Test @MainActor func controllerAndFloatingUIKeepHostUserDefaultsAndWindowsIsolatedInTests() {
        let standard = UserDefaults.standard
        let memberBefore = standard.object(forKey: "jarvis.memberName") as? String
        let wakeBefore = WakeWordConfig.load(from: standard)
        let personaBefore = AssistantPersona.load(from: standard)

        let controller = Controller()
        // Must never inherit host Home Assistant hub or read host UserDefaults.standard.
        #expect(controller.hub == nil)
        #expect(controller.defaultsStore !== standard)
        #expect(controller.bindings.isEmpty)

        // Mutating preferences through Controller must write only to its isolated suite, never UserDefaults.standard.
        controller.setActiveMember(FamilyMember(name: "测试隔离成员_\(UUID().uuidString)", role: .owner))
        controller.updateWakeWordConfig(WakeWordConfig(enabled: true, wakeWords: ["测试唤醒词"], playbackCooldownMs: 200))
        controller.updatePersona(AssistantPersona(style: .concise, assistantName: "隔离测试助手", userTitle: "测试者"))

        #expect((standard.object(forKey: "jarvis.memberName") as? String) == memberBefore)
        #expect(WakeWordConfig.load(from: standard) == wakeBefore)
        #expect(AssistantPersona.load(from: standard) == personaBefore)

        // QuickPaletteModel & Companion default to controller's isolated defaults and never order real panels front.
        let palette = QuickPaletteModel(controller)
        #expect(!palette.ttsEnabled)
        #expect(!palette.captionsEnabled)

        let companion = Companion(
            controller,
            installHotkeys: true,
            startObservation: false,
            activateAppOnExpand: true
        )
        defer { companion.stop() }
        companion.setPinned(true)
        companion.expandInput()
        #expect(companion.pillPanel?.isVisible == false)
        #expect(companion.inputPanel?.isVisible == false)

        // ScreenOverlay, DesktopCanvasPanel, and unmocked MacSpeech stay silent/headless in unit tests.
        let overlay = ScreenOverlay()
        overlay.showCaption("测试字幕不应弹窗")
        overlay.showClickRipple(at: CGPoint(x: 100, y: 100))
        overlay.hideAll()

        let speech = MacSpeech()
        speech.speak("测试播报不应出声")
        #expect(!speech.isSpeaking)
    }
}
