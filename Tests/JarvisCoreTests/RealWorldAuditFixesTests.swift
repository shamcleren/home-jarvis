import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

@Suite(.serialized)
struct RealWorldAuditFixesTests {
    // MARK: - Pure In-Memory Helpers (Zero GUI, Zero Keychain, Zero Public Network)

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "local.homejarvis.tests.auditfixes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempAuditURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-audit-fixes-\(tag)-\(UUID().uuidString).jsonl")
    }

    private func makeTinyPNG(width: Int = 32, height: Int = 24) throws -> Data {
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
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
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

    // MARK: - 1. GPT Image HTTP 400 Redaction, Fallback Chain, URL Download, Audit Closure & Config

    @Test @MainActor func gptImage400ErrorRedactsSecretsFallsBackCleanlyAndAuditsBothSuccessAndFailure() async throws {
        let pngBytes = try makeTinyPNG()
        let b64 = pngBytes.base64EncodedString()
        let auditFile = makeTempAuditURL("image-fallback")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let auditStore = AuditLogStore(fileURL: auditFile)

        // (a) Verify per-model payload rules: gpt-image-2* NEVER sends response_format; sends quality for low/medium/high and omits for auto
        let gptPayload = try ImageGenerator.buildRequestPayload(model: "gpt-image-2.6-flare", prompt: "cat", size: "1536x1024", quality: "medium")
        let gptJSON = try #require(try JSONSerialization.jsonObject(with: gptPayload) as? [String: Any])
        #expect(gptJSON["response_format"] == nil)
        #expect(gptJSON["size"] as? String == "1536x1024")
        #expect(gptJSON["quality"] as? String == "medium")

        let autoQualityPayload = try ImageGenerator.buildRequestPayload(model: "gpt-image-2.6-sunburst", prompt: "cat", size: "1536x1024", quality: "auto")
        let autoQualityJSON = try #require(try JSONSerialization.jsonObject(with: autoQualityPayload) as? [String: Any])
        #expect(autoQualityJSON["response_format"] == nil)
        #expect(autoQualityJSON["quality"] == nil)
        #expect(autoQualityJSON["size"] as? String == "1536x1024")

        // (b) Fallback chain: gpt-image-2.6-flare (403 org unverified) -> gpt-image-2.6-sunburst (404 model_not_found) -> gpt-image-2 (200 OK!)
        let triedModels = LockedBox([String]())
        let fallbackGen = ImageGenerator(transport: { req in
            let body = try #require(req.httpBody)
            let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            let model = obj["model"] as? String ?? ""
            triedModels.modify { $0.append(model) }
            #expect(obj["response_format"] == nil)
            #expect(obj["quality"] as? String == "medium")
            if model == "gpt-image-2.6-flare" {
                let err: [String: Any] = ["error": [
                    "code": "organization_unverified",
                    "param": "model",
                    "message": "Your organization must be verified to use the model gpt-image-2.6-flare. Authorization: Bearer sk-secret-leak-9999"
                ]]
                return (try JSONSerialization.data(withJSONObject: err), 403)
            }
            if model == "gpt-image-2.6-sunburst" {
                let err: [String: Any] = ["error": [
                    "code": "model_not_found",
                    "param": "model",
                    "message": "The model gpt-image-2.6-sunburst does not exist"
                ]]
                return (try JSONSerialization.data(withJSONObject: err), 404)
            }
            #expect(model == "gpt-image-2")
            return (try JSONSerialization.data(withJSONObject: ["data": [["b64_json": b64]]]), 200)
        })

        let approved: ImageGenerationRequest
        switch ExecutionPolicy.evaluateGenerateImage(prompt: "窗台上的橘猫", size: "1536x1024", utterance: "帮我画一只窗台上的橘猫") {
        case .allow(let req): approved = req
        case .deny(let msg): Issue.record("Unexpected deny: \(msg)"); return
        }

        let okResult = try await fallbackGen.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare"),
            policy: .hybrid,
            openAIKey: "sk-proj-test-key-12345678",
            auditSource: .iphone,
            auditStore: auditStore
        )
        #expect(!okResult.warning)
        #expect(okResult.actualModel == "gpt-image-2")
        #expect(triedModels.get() == ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"])
        #expect(okResult.answer.contains("gpt-image-2"))

        // (c) Total failure: exposes sanitized error code + param + tried models (NOT blind HTTP 400), strips secrets, AND audits failure!
        let failGen = ImageGenerator(transport: { _ in
            let err: [String: Any] = ["error": [
                "code": "invalid_value",
                "param": "size",
                "message": "Unsupported size parameter; Cookie: session=secretval sk-proj-badsecret999"
            ]]
            return (try JSONSerialization.data(withJSONObject: err), 400)
        })
        do {
            _ = try await failGen.generate(
                approved,
                settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare"),
                policy: .hybrid,
                openAIKey: "sk-proj-test-key-12345678",
                auditSource: .iphone,
                auditStore: auditStore
            )
            Issue.record("Expected failure on non-model 400")
        } catch {
            let msg = error.localizedDescription
            #expect(msg.contains("invalid_value"))
            #expect(msg.contains("param=size"))
            #expect(!msg.contains("sk-proj-badsecret999"))
            #expect(!msg.contains("session=secretval"))
        }

        // Verify failure audit entry was persisted with redacted error details and zero secrets
        let auditRaw = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(auditRaw.contains("gpt-image-2"))
        #expect(auditRaw.contains("AI 绘图失败"))
        #expect(auditRaw.contains("invalid_value"))
        #expect(!auditRaw.contains("sk-proj-badsecret999"))
        #expect(!auditRaw.contains("sk-proj-test-key-12345678"))
        #expect(!auditRaw.contains("session=secretval"))

        // (d) Response with `url` (instead of b64_json) downloads cleanly over HTTPS in hybrid mode
        let urlCalls = LockedBox([String]())
        let urlGen = ImageGenerator(transport: { req in
            let u = req.url?.absoluteString ?? ""
            urlCalls.modify { $0.append(u) }
            if req.httpMethod == "POST" {
                return (try JSONSerialization.data(withJSONObject: ["data": [["url": "https://cdn.example.com/art.png"]]]), 200)
            }
            return (pngBytes, 200)
        })
        let urlRes = try await urlGen.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare"),
            policy: .hybrid,
            openAIKey: "sk-proj-test-key-12345678"
        )
        #expect(urlRes.attachment?.kind == .image)
        #expect(urlCalls.get().count == 2)

        // (e) Conversational assistant_config updates `jarvis.image.model`, `jarvis.image.defaultQuality`, and `jarvis.image.defaultSize`
        let defaults = makeIsolatedDefaults()
        let noKeychainCompatible = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noKeychainSpeech = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let controller = Controller(auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("img-cfg")))
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatible,
            speechStore: noKeychainSpeech,
            cloudKeyLoader: { _ in nil }
        )
        let cfgRes = await controller.applyConversationalConfig("把生图模型改成 gpt-image-2.6-sunburst，画质改成 high，生图尺寸改成 1536x1024", speechStore: noKeychainSpeech)
        #expect(cfgRes.ok)
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2.6-sunburst")
        #expect(controller.imageGenerationSettings.defaultQuality == "high")
        #expect(controller.imageGenerationSettings.defaultSize == "1536x1024")
        #expect(defaults.string(forKey: ImageGenerationSettings.modelPreferenceKey) == "gpt-image-2.6-sunburst")
        #expect(defaults.string(forKey: ImageGenerationSettings.defaultQualityKey) == "high")
        #expect(ImageGenerationSettings.load(from: defaults).cloudModel == "gpt-image-2.6-sunburst")
        #expect(ImageGenerationSettings.load(from: defaults).defaultQuality == "high")
    }

    // MARK: - 2. Mac Interactive Canvas Drawing, Lossy Shapes Decode & iPhone Edge Coordinate Mapping

    @Test @MainActor func macCanvasInteractiveDrawingUndoClearCompositeAndLossyShapesDecode() async throws {
        let pngBytes = try makeTinyPNG(width: 240, height: 180)

        // (a) Mac interactive canvas: draw strokes, undo, composite in-memory, clear strokes & clear all
        let panel = DesktopCanvasPanel()
        panel.show(imageData: pngBytes, title: "家庭客厅草图")
        #expect(panel.isVisible)
        #expect(panel.state.strokes.isEmpty)

        panel.state.appendStroke(MacCanvasStroke(
            points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.9, y: 0.8)],
            colorHex: MacCanvasColorPreset.presets[0].hex,
            lineWidth: 6.0
        ))
        panel.state.appendStroke(MacCanvasStroke(
            points: [CGPoint(x: 0.2, y: 0.8), CGPoint(x: 0.8, y: 0.2)],
            colorHex: MacCanvasColorPreset.presets[1].hex,
            lineWidth: 4.0
        ))
        #expect(panel.state.strokes.count == 2)
        let compositedWithBase = try #require(panel.state.compositeImageData())
        #expect(!compositedWithBase.isEmpty)

        #expect(panel.state.undoLastStroke())
        #expect(panel.state.strokes.count == 1)
        panel.state.clearStrokes()
        #expect(panel.state.strokes.isEmpty)
        #expect(panel.state.imageData != nil) // Clearing strokes preserves base image

        // Blank sketchpad pure-memory PNG composite
        panel.openBlankSketchpad()
        panel.state.appendStroke(MacCanvasStroke(
            points: [CGPoint(x: 0.15, y: 0.2), CGPoint(x: 0.85, y: 0.75)],
            colorHex: MacCanvasColorPreset.presets[2].hex,
            lineWidth: 8.0
        ))
        let blankPNG = try #require(panel.state.compositeImageData())
        #expect(blankPNG.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        panel.clear()
        #expect(!panel.state.canExport)

        // (b) Lossy shapes decode: 2 valid shapes (with aliases `type`/`cx`/`cy`/`r`) + 1 invalid shape -> preserves 2 valid!
        let mixedShapes: [[String: Any]] = [
            ["type": "star", "cx": 0.5, "cy": 0.45, "r": 0.2, "color": "gold", "fill": true],
            ["kind": "unknown_bogus_shape", "x": 0.2, "y": 0.2],
            ["kind": "circle", "x": 0.3, "y": 0.7, "radius": 0.12, "color": "cyan"]
        ]
        let lossy = CanvasSketch.Shape.decodeLossy(from: mixedShapes)
        #expect(lossy.shapes.count == 2)
        #expect(lossy.droppedCount == 1)

        // End-to-end RealtimeHub `mac_canvas` with mixed shapes reports rendered count cleanly
        let auditFile = makeTempAuditURL("lossy-canvas")
        defer { try? FileManager.default.removeItem(at: auditFile) }
        let controller = Controller(auditLogStore: AuditLogStore(fileURL: auditFile))
        let rtArgs: [String: Any] = [
            "action": "draw",
            "title": "客厅示意图",
            "shapes": mixedShapes
        ]
        let argsStr = String(decoding: try JSONSerialization.data(withJSONObject: rtArgs), as: UTF8.self)
        let rtOut = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "canvas-lossy-1", name: CompatibleBrain.macCanvasToolName, arguments: argsStr),
            turnID: UUID()
        )
        #expect(rtOut.contains(#""ok":true"#))
        #expect(rtOut.contains(#""shapes_rendered":2"#))
        #expect(rtOut.contains(#""shapes_dropped":1"#))
        let auditRaw = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(auditRaw.contains("2 图形"))

        // (c) iPhone coordinate mapper prevents edge-stroke cropping
        let layout = CanvasSketch.SketchCoordinateMapper.compositeLayout(
            baseImageSize: CGSize(width: 1200, height: 800),
            canvasSize: CGSize(width: 360, height: 480),
            strokeBounds: CGRect(x: 0, y: 20, width: 360, height: 440)
        )
        #expect(layout.sourceRect.minX <= 0.001)
        #expect(layout.sourceRect.maxX >= 359.999)
        #expect(layout.sourceRect.minY <= 16.001)
        #expect(layout.sourceRect.maxY >= 463.999)
        #expect(max(layout.outputSize.width, layout.outputSize.height) <= 1440)

        // (d) KV prefix stays 100% byte-identical when generate_image & desktop_agent are disabled
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)
        let bodyA = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"], richMedia: .none, desktopControlEnabled: false)
        let bodyB = try brain.buildPrewarmRequestBody(fixtures: ["客厅灯"])
        #expect(bodyA == bodyB)
        let bodyText = String(decoding: bodyA, as: UTF8.self)
        #expect(!bodyText.contains("set_image_config"))
        #expect(!bodyText.contains("desktop_agent"))
    }

    // MARK: - 3. Auto-Fullscreen on Video Playback, Targeted Youku Pause & -999 Cancellation

    @Test @MainActor func autonomousPlaybackAutoFullScreensAndYoukuPauseNeverMisfiresToQuickTime() async throws {
        // (a) Autonomous video playback triggers auto-fullscreen when movieFullScreen == true
        let png = try makeTinyPNG()
        let expandedApps = LockedBox([String]())
        let mockAgent = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(
                    jpegData: png,
                    logicalWidth: 1440,
                    logicalHeight: 900,
                    frontmostAppName: "优酷",
                    frontmostBundleID: "com.youku.mac"
                )
            },
            planner: { _, _ in
                DesktopAgentPlanResult(
                    decision: DesktopAgentStepDecision(action: .done(summary: "已在优酷开始播放《我们生活在南京》。")),
                    route: .cloud, outbound: .cloud, provider: "mock"
                )
            },
            executor: { _, _ in },
            postActionDelayMs: 0
        )

        let controller = Controller(
            auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("auto-fs")),
            macDesktopAgent: mockAgent
        )
        controller.desktopEnabled = true
        controller.automatic = true
        controller.movieFullScreen = true
        controller.videoFullScreenExpander = { appName, _ in
            expandedApps.modify { $0.append(appName ?? "front") }
            return "已进入全屏 优酷"
        }

        let summary = try await controller.runSlowDesktopTask(
            task: "autonomous",
            argument: "在优酷里搜《我们生活在南京》重播",
            app: "优酷"
        ) { _, _, _, _ in }
        #expect(summary.contains("全屏"))
        #expect(expandedApps.get() == ["优酷"])

        // When user explicitly says "不要全屏", auto-fullscreen MUST NOT fire
        let noFS = try await controller.runSlowDesktopTask(
            task: "autonomous",
            argument: "在优酷播放《我们生活在南京》，不要全屏",
            app: "优酷"
        ) { _, _, _, _ in }
        #expect(!noFS.contains("自动切到全屏"))
        #expect(expandedApps.get().count == 1)

        // (b) Targeted video player selection prioritizes Youku & NEVER misfires to hidden background QuickTime!
        let hiddenQT = Media.RunningAppInfo(bundleID: Media.quickTimeBundleID, localizedName: "QuickTime Player", isActive: false, isHidden: true)
        let visibleYouku = Media.RunningAppInfo(bundleID: "com.youku.mac", localizedName: "优酷", isActive: false, isHidden: false)
        let finder = Media.RunningAppInfo(bundleID: "com.apple.finder", localizedName: "Finder", isActive: true, isHidden: false)

        let picked = Media.selectTargetVideoPlayer(
            frontmost: finder,
            recentTarget: visibleYouku,
            runningApps: [hiddenQT, visibleYouku, finder]
        )
        #expect(picked?.bundleID == "com.youku.mac")

        let pickedNoRecent = Media.selectTargetVideoPlayer(
            frontmost: finder,
            recentTarget: nil,
            runningApps: [hiddenQT, visibleYouku, finder]
        )
        #expect(pickedNoRecent?.bundleID == "com.youku.mac")

        // When ONLY hidden background QuickTime exists, return nil (never hijack QuickTime silently!)
        let pickedOnlyHiddenQT = Media.selectTargetVideoPlayer(
            frontmost: finder,
            recentTarget: nil,
            runningApps: [hiddenQT, finder]
        )
        #expect(pickedOnlyHiddenQT == nil)

        // RealtimeHub executeMediaTool reports verified=false when no active video window was hit (forbids fake "已暂停"!)
        let unverifiedController = Controller(media: { _, _ in
            "未检测到活跃的视频播放窗口，已尝试发送系统全局媒体键（播放 / 暂停），若未生效请确认播放器窗口可见。"
        })
        let rtMediaJSON = await unverifiedController.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "media-unv", name: "media_control", arguments: #"{"action":"pause"}"#),
            turnID: UUID()
        )
        #expect(rtMediaJSON.contains(#""verified":false"#))
        #expect(rtMediaJSON.contains("切勿声称已暂停"))

        // (c) URLError(.cancelled) / -999 is classified as CancellationError (NOT "连接失败或超时")!
        let cancelledCloud = CloudBrain(model: .astra, visualModel: .terra, key: "sk-test-cancel") { _ in
            throw URLError(.cancelled)
        }
        do {
            _ = try await cancelledCloud.decideDesktopStep(prompt: "test", jpeg: png)
            Issue.record("Expected CancellationError for URLError.cancelled")
        } catch is CancellationError {
            // Expected!
        } catch {
            Issue.record("Expected CancellationError, got \(error.localizedDescription)")
        }

        let cancelAuditURL = makeTempAuditURL("cancel-999")
        defer { try? FileManager.default.removeItem(at: cancelAuditURL) }
        let cancelAudit = AuditLogStore(fileURL: cancelAuditURL)
        let agent999 = MacDesktopAgent(
            observer: {
                DesktopScreenObservation(jpegData: png, logicalWidth: 1280, logicalHeight: 800, frontmostAppName: "优酷", frontmostBundleID: "com.youku.mac")
            },
            planner: { _, _ in
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            },
            postActionDelayMs: 0
        )
        let outcome999 = await agent999.run(config: DesktopAgentRunConfig(
            goal: "查看优酷观看历史",
            desktopEnabled: true,
            policy: .hybrid,
            localVisionSettings: LocalVisionSettings(),
            cloudVisionEnabled: true,
            auditStore: cancelAudit
        ))
        #expect(outcome999.status == .cancelled)
        #expect(!outcome999.summary.contains("超时"))
        let entries = await cancelAudit.list(limit: 5)
        #expect(entries.first?.canceled == true)
    }

    // MARK: - 4. Concurrent Multi-Clause Local TTS, Non-Contradictory Camera Prompt & ASR Hotwords

    @Test @MainActor func concurrentAnnouncementTTSSpeedsUpAndCameraPromptPlusASRHotwordsWork() async throws {
        // (a) Multi-clause concurrent TTS stitching preserves exact order & runs clauses in parallel
        let longText = "客厅现在温度二十四度。茶几上有两杯水和一个遥控器。空调目前已经关着。"
        let clauses = LocalVoicePipeline.splitAnnouncementClauses(longText)
        #expect(clauses.count == 3)

        let concurrency = LockedBox<(current: Int, peak: Int)>((0, 0))
        let ttsEndpoint = try SpeechServiceEndpoint("http://127.0.0.1:8880/v1")
        let mockTTS = try OpenAICompatibleTTS(
            endpoint: ttsEndpoint,
            model: "kokoro",
            voice: "zf_xiaoxiao",
            responseFormat: .pcm
        ) { req in
            let body = req.httpBody ?? Data()
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let input = obj["input"] as? String ?? ""
            let markerByte: UInt8 = input.contains("温度") ? 0x11 : (input.contains("茶几") ? 0x22 : 0x33)

            let stream = AsyncThrowingStream<Data, Error> { continuation in
                Task.detached {
                    concurrency.modify { state in
                        state.current += 1
                        if state.current > state.peak { state.peak = state.current }
                    }
                    try? await Task.sleep(for: .milliseconds(90))
                    concurrency.modify { state in
                        state.current = max(0, state.current - 1)
                    }
                    continuation.yield(Data(repeating: markerByte, count: 400))
                    continuation.finish()
                }
            }
            return (stream, 200)
        }

        let controller = Controller()
        controller.applyDataPolicy(.local)
        controller.realtimeHub.localVoicePipeline.autoBackgroundPrewarmEnabled = false
        controller.realtimeHub.localVoicePipeline.configure(
            asrMode: .appleOnDevice,
            externalASR: nil,
            ttsMode: .externalOpenAICompatible,
            externalTTS: mockTTS,
            ttsEndpoint: ttsEndpoint
        )

        let pcm = try await controller.realtimeHub.localVoicePipeline.synthesizeAnnouncementPCM24k(
            longText,
            controller: controller
        )
        #expect(concurrency.get().peak >= 2, "Expected concurrent clause synthesis, got maxConcurrency=\(concurrency.get().peak)")
        // Verify exact ordered stitching: 0x11 chunk (400B) -> 2400B silence -> 0x22 chunk (400B) -> 2400B silence -> 0x33 chunk (400B)
        let expectedTotalBytes = 6_000
        #expect(pcm.count == expectedTotalBytes)
        #expect(pcm[0] == 0x11)
        #expect(pcm[2_800] == 0x22)
        #expect(pcm[5_600] == 0x33)

        // (b) Camera look vision prompt explicitly forbids "无法拍照/无法发送图片" AND records capture+vision latency in audit
        let framedPrompt = VisionRouter.buildCameraVisionPrompt(question: "拍张客厅照片发我", sendPhoto: true)
        #expect(framedPrompt.contains("原图发送给用户"))
        #expect(framedPrompt.contains("严禁回复"))

        let camAuditFile = makeTempAuditURL("cam-latency")
        defer { try? FileManager.default.removeItem(at: camAuditFile) }
        let camAudit = AuditLogStore(fileURL: camAuditFile)
        let capturedVisionQuestion = LockedBox("")
        let visionRouter = VisionRouter(cloudVisionOverride: { q, _ in
            capturedVisionQuestion.set(q)
            return "客厅里灯光柔和，沙发上没有人，茶几上放着一个水杯。"
        })
        let binding = CameraBinding(alias: "客厅摄像头", streamName: "living_cam", room: "客厅")
        let lookDecision = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "拍张客厅照片发我",
            utterance: "拍张客厅照片发我",
            bindings: [binding],
            sendPhoto: true
        )
        guard case .allow(let approvedLook) = lookDecision else {
            Issue.record("Expected camera look allow")
            return
        }
        let tinyPNG = try makeTinyPNG()
        let camRes = try await visionRouter.inspectCamera(
            approvedLook,
            policy: .hybrid,
            localSettings: LocalVisionSettings(enabled: false),
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: camAudit,
            snapshotCapture: { _ in
                CameraSnapshotResult(jpegData: tinyPNG, width: 1024, height: 576, sourceLabel: "go2rtc", latencyMs: 520)
            }
        )
        #expect(capturedVisionQuestion.get().contains("原图发送给用户"))
        #expect(camRes.captureLatencyMs == 520)
        #expect(camRes.latencyMs >= 520)
        let camAuditRaw = try String(contentsOf: camAuditFile, encoding: .utf8)
        #expect(camAuditRaw.contains("抓帧 520ms"))
        #expect(camAuditRaw.contains("识图"))

        // (c) ASR prompt hint covers all new + legacy hotwords within 200 chars
        let asrHint = LocalVoicePipeline.buildASRPromptHint(controller: controller)
        #expect(asrHint.count <= 200, "ASR hint exceeded 200 chars: \(asrHint.count)")
        for term in ["生图", "画图", "涂鸦", "画板", "优酷", "腾讯视频", "全屏", "暂停播放", "客厅摄像头", "家庭影院"] {
            #expect(asrHint.contains(term), "Missing ASR hotword: \(term)")
        }
    }
}
