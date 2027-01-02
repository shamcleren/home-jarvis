import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

@Suite(.serialized)
struct CanvasAndSketchTests {

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { self.value = initial }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults(_ tag: String) -> UserDefaults {
        let suite = "test.canvas.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempDir(_ tag: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-canvas-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeSyntheticJPEG(width: Int = 640, height: Int = 480) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Problem.message("无法创建测试画布")
        }
        ctx.setFillColor(CGColor(red: 0.10, green: 0.22, blue: 0.36, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.98, green: 0.35, blue: 0.35, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: 160, y: 120, width: 220, height: 220))
        guard let img = ctx.makeImage() else {
            throw Problem.message("无法生成图像")
        }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Problem.message("无法初始化编码器")
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("编码失败")
        }
        return buffer as Data
    }

    private func chatToolResponse(name: String, argumentsJSON: String) throws -> Data {
        let resp: [String: Any] = [
            "id": "chatcmpl-canvas-\(UUID().uuidString)",
            "object": "chat.completion",
            "choices": [[
                "index": 0,
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": "",
                    "tool_calls": [[
                        "id": "call_\(UUID().uuidString)",
                        "type": "function",
                        "function": [
                            "name": name,
                            "arguments": argumentsJSON
                        ]
                    ]]
                ]
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: resp)
    }

    // MARK: - 1. CoreGraphics Vector & Chinese Big-Text Rendering + Image Decoding & Size Ceiling

    @Test func coreGraphicsRendererProducesValidBoundedImagesForAllPrimitivesAndChineseText() throws {
        let richSpec = CanvasSketch.Spec(
            title: "家庭日程提醒",
            body: "下午三点开会，记得带上耳机和充电器。",
            theme: .midnight,
            width: 1024,
            height: 768,
            shapes: [
                .init(kind: .star, x: 0.20, y: 0.45, radius: 0.12, color: "gold", fill: true),
                .init(kind: .heart, x: 0.42, y: 0.46, radius: 0.10, color: "red", fill: true),
                .init(kind: .circle, x: 0.64, y: 0.45, radius: 0.09, color: "cyan", fill: false, lineWidth: 6),
                .init(kind: .rect, x: 0.82, y: 0.45, width: 0.16, height: 0.14, color: "#50FA7B", fill: false, lineWidth: 5),
                .init(kind: .arrow, x: 0.15, y: 0.66, toX: 0.85, toY: 0.66, color: "coral", lineWidth: 5),
                .init(kind: .polyline, points: [
                    .init(x: 0.2, y: 0.72),
                    .init(x: 0.5, y: 0.76),
                    .init(x: 0.8, y: 0.72)
                ], color: "white", fill: false, lineWidth: 4),
                .init(kind: .text, x: 0.5, y: 0.30, width: 0.6, height: 0.12, text: "全屋准时出发", color: "gold", fontSize: 28)
            ]
        )

        let rendered = try CanvasSketchRenderer.render(richSpec)
        #expect(!rendered.data.isEmpty)
        #expect(rendered.data.count <= CanvasSketchRenderer.maxOutputBytes)
        #expect(rendered.attachment.kind == .image)
        #expect(rendered.attachment.byteCount == rendered.data.count)
        #expect(rendered.width == 1024)
        #expect(rendered.height == 768)

        // Verify ImageIO decodes exact dimensions cleanly.
        let src = try #require(CGImageSourceCreateWithData(rendered.data as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(cgImage.width == 1024)
        #expect(cgImage.height == 768)

        // Pure Chinese big-text reminder card (no shapes) also renders cleanly.
        let reminderSpec = CanvasSketch.Spec(
            title: "家庭提醒",
            body: "下午三点开会",
            theme: .cream,
            shapes: []
        )
        let reminderResult = try CanvasSketchRenderer.render(reminderSpec)
        #expect(reminderResult.data.count <= CanvasSketchRenderer.maxOutputBytes)
        #expect(CGImageSourceCreateWithData(reminderResult.data as CFData, nil) != nil)
    }

    // MARK: - 2. Schema Validation: Reject Empty Canvas & Illegal Coordinates

    @Test func canvasSpecValidationRejectsEmptyCanvasAndOutOfBoundsCoordinates() {
        // Empty canvas rejected
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(title: nil, body: nil, shapes: []).validated()
        }
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(title: "   ", body: "", shapes: []).validated()
        }

        // Out-of-range coordinates rejected
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .star, x: 1.5, y: 0.5, radius: 0.1)
            ]).validated()
        }
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .circle, x: -0.1, y: 0.5, radius: 0.1)
            ]).validated()
        }
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .star, x: .nan, y: 0.5, radius: 0.1)
            ]).validated()
        }
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .circle, x: 0.5, y: 0.5, radius: 0.9)
            ]).validated()
        }

        // Polyline with < 2 points rejected
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .polyline, points: [.init(x: 0.2, y: 0.2)])
            ]).validated()
        }

        // Empty text shape rejected
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .text, x: 0.5, y: 0.5, text: "   ")
            ]).validated()
        }

        // Arrow missing destination rejected
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: [
                .init(kind: .arrow, x: 0.2, y: 0.2)
            ]).validated()
        }

        // Too many shapes (> 40) rejected
        let tooMany = (0..<45).map { _ in CanvasSketch.Shape(kind: .star, x: 0.5, y: 0.5, radius: 0.05) }
        #expect(throws: Error.self) {
            _ = try CanvasSketch.Spec(shapes: tooMany).validated()
        }
    }

    // MARK: - 3. Offline Mandarin Intent Parsing & Negation Suppression

    @Test func canvasParserDetectsLocalDrawReminderCloseAndSuppressesNegations() {
        if case .drawLocal(let starSpec, _) = CanvasSketchParser.parse("在 Mac 上画一个小星星") {
            #expect(starSpec.shapes.contains(where: { $0.kind == .star }))
        } else {
            Issue.record("Expected local star draw intent")
        }

        if case .drawLocal(let remSpec, _) = CanvasSketchParser.parse("在屏幕上写大字提醒：下午三点开会") {
            #expect(remSpec.body == "下午三点开会")
            #expect(remSpec.title == "家庭提醒")
        } else {
            Issue.record("Expected local big-text reminder intent")
        }

        #expect(CanvasSketchParser.parse("把 Mac 画板关了") == .close)
        #expect(CanvasSketchParser.parse("关掉画板") == .close)
        #expect(CanvasSketchParser.parse("把画好的图显示在 Mac 屏幕上") == .showLastOnMac)

        // Negations & quotes MUST NEVER trigger!
        let suppressed = [
            "先别在 Mac 上画小星星",
            "不要关掉画板",
            "先别把画板关了",
            "他说「在屏幕上写大字提醒：开会」",
            "如果在 Mac 上画一个星星"
        ]
        for phrase in suppressed {
            #expect(CanvasSketchParser.parse(phrase) == nil, "Must suppress: \(phrase)")
        }
    }

    // MARK: - 4. ExecutionPolicy Guardrails, Audit Redaction (0 Base64) & Floating Canvas Lifecycle

    @Test @MainActor
    func macCanvasEnforcesRoleNegationAuditRedactionAndMemoryWipeOnClose() async throws {
        let sandbox = try makeTempDir("canvas-lifecycle")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let auditFile = sandbox.appendingPathComponent("audit.jsonl")
        let auditStore = AuditLogStore(fileURL: auditFile)

        let shownTitles = Box<[String]>([])
        let closeCount = Box(0)

        let controller = Controller(hub: nil, auditLogStore: auditStore)
        controller.canvasDisplayHandler = { _, title, _ in
            shownTitles.modify { $0.append(title) }
        }
        controller.canvasCloseHandler = {
            closeCount.modify { $0 += 1 }
        }

        // Default hidden & zero resident image bytes
        #expect(!controller.desktopCanvas.isVisible)
        #expect(controller.desktopCanvas.currentImageData == nil)

        // Restricted roles (`child`/`guest`) hard-blocked
        for role in [FamilyRole.child, FamilyRole.guest] {
            controller.activeMemberRole = role
            let denied = await controller.handle(.text("在 Mac 上画一个小星星"), auditSource: .iphone)
            #expect(denied.warning == true)
            #expect(denied.attachments == nil)
            #expect(!controller.desktopCanvas.isVisible)
        }
        #expect(shownTitles.get().isEmpty)

        // Negation hard-blocked even if ExecutionPolicy is invoked directly
        controller.activeMemberRole = .owner
        let negDecision = ExecutionPolicy.evaluateMacCanvas(
            action: .draw,
            spec: CanvasSketch.Spec(title: "测试", shapes: []),
            utterance: "先别在 Mac 画板上画画",
            memberRole: .owner
        )
        if case .allow = negDecision {
            Issue.record("Negated canvas request must be denied")
        }

        // Owner draws star offline -> pops floating canvas AND sends image bubble to iPhone!
        let starFB = await controller.handle(.text("在 Mac 上画一个小星星"), auditSource: .iphone)
        #expect(starFB.warning != true)
        #expect(controller.desktopCanvas.isVisible)
        #expect(controller.desktopCanvas.currentImageData != nil)
        #expect(starFB.attachments?.first?.kind == .image)
        #expect(shownTitles.get().count == 1)

        // Owner writes big-text reminder card
        let textFB = await controller.handle(.text("在屏幕上写大字提醒：下午三点开会"), auditSource: .mac)
        #expect(textFB.warning != true)
        #expect(textFB.attachments?.first?.kind == .image)
        #expect(shownTitles.get().count == 2)

        // Owner closes floating canvas -> hidden and RAM wiped!
        let closeFB = await controller.handle(.text("把 Mac 画板关了"), auditSource: .iphone)
        #expect(closeFB.warning != true)
        #expect(!controller.desktopCanvas.isVisible)
        #expect(controller.desktopCanvas.currentImageData == nil)
        #expect(closeCount.get() == 1)

        // Audit log must contain ZERO base64 / raw image payloads!
        let rawAudit = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(!rawAudit.isEmpty)
        #expect(!rawAudit.contains("data:image/"))
        #expect(!rawAudit.contains("iVBORw0KGgo"))
        #expect(!rawAudit.contains("/9j/4AAQ"))
    }

    // MARK: - 5. Dual-Engine Display: AI Artwork on Mac + iPhone PencilKit Sketch Projection

    @Test @MainActor
    func aiDrawOnMacAndIPhonePencilKitSketchDisplayWorkWithoutDiskCache() async throws {
        let defaults = makeIsolatedDefaults("dual-engine")
        let sandbox = try makeTempDir("dual-engine")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let auditFile = sandbox.appendingPathComponent("audit.jsonl")
        let auditStore = AuditLogStore(fileURL: auditFile)

        let artJPEG = try makeSyntheticJPEG(width: 800, height: 600)
        let sketchJPEG = try makeSyntheticJPEG(width: 640, height: 480)
        let b64 = artJPEG.base64EncodedString()

        let imgGen = ImageGenerator(transport: { _ in
            let resp: [String: Any] = ["data": [["b64_json": b64]]]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        })
        let visionCalls = Box(0)
        let visionRouter = VisionRouter(transport: { _ in
            visionCalls.modify { $0 += 1 }
            let resp: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "红圈里画的是一个红色圆球。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        })

        let controller = Controller(
            hub: nil,
            auditLogStore: auditStore,
            visionRouter: visionRouter,
            visionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b"),
            imageGenerator: imgGen,
            imageGenerationSettings: ImageGenerationSettings(localAddress: "http://127.0.0.1:8188/v1", localModel: "flux")
        )
        controller.applyDataPolicy(.local, allowLAN: false)

        // (a) AI artwork with explicit Mac display intent -> pops on Mac floating canvas AND attaches image!
        let aiFB = await controller.handle(.text("帮我画一张赛博朋克橘猫显示在 Mac 屏幕上"), auditSource: .iphone)
        #expect(aiFB.warning != true)
        #expect(aiFB.attachments?.first?.kind == .image)
        #expect(controller.desktopCanvas.isVisible)
        #expect(controller.desktopCanvas.currentImageData == artJPEG)

        controller.closeDesktopCanvas()
        #expect(!controller.desktopCanvas.isVisible)

        // (b) iPhone PencilKit sketch projected directly to Mac screen -> 0 vision calls, displays in RAM!
        let sketchOnly = await controller.handle(
            .imageQuestion(question: "把这张涂鸦投到 Mac 屏幕", jpeg: sketchJPEG),
            auditSource: .iphone
        )
        #expect(sketchOnly.warning != true)
        #expect(controller.desktopCanvas.isVisible)
        #expect(controller.desktopCanvas.currentImageData == sketchJPEG)
        #expect(visionCalls.get() == 0)

        // (c) iPhone PencilKit annotated photo projected to Mac AND visually analyzed!
        let sketchAndAnalyze = await controller.handle(
            .imageQuestion(question: "投到 Mac 屏幕并帮我看看红圈里是什么", jpeg: sketchJPEG),
            auditSource: .iphone
        )
        #expect(sketchAndAnalyze.warning != true)
        #expect((sketchAndAnalyze.answer ?? sketchAndAnalyze.message).contains("红色圆球"))
        #expect(visionCalls.get() == 1)

        // (d) Restricted role cannot project iPhone sketch to Mac screen!
        controller.closeDesktopCanvas()
        controller.activeMemberRole = .guest
        let guestDenied = await controller.handle(
            .imageQuestion(question: "把这张涂鸦投到 Mac 屏幕", jpeg: sketchJPEG),
            auditSource: .iphone
        )
        #expect(guestDenied.warning == true)
        #expect(!controller.desktopCanvas.isVisible)

        // Verify 0 base64 in audit file
        let auditRaw = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(!auditRaw.contains(b64.prefix(24)))
        #expect(!auditRaw.contains("data:image/"))
        _ = defaults
    }

    // MARK: - 6. Three-Entry Parity (Controller / CompatiblePlanning / RealtimeHub) & Zero KV Regression

    @Test @MainActor
    func macCanvasThreeEntryParityAndZeroKVPrefixRegressionWhenUnconfigured() async throws {
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)
        let fixtures = ["客厅灯", "卧室灯"]

        // Zero KV regression when unconfigured (`richMedia: .none`)
        let baseline = try brain.buildPrewarmRequestBody(fixtures: fixtures, persona: .default, memoryContext: "")
        let baselineText = String(decoding: baseline, as: UTF8.self)
        #expect(!baselineText.contains(CompatibleBrain.macCanvasToolName))

        // Enabled exposes `mac_canvas` deterministically
        let withCanvas = try brain.buildPrewarmRequestBody(
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            richMedia: CompatibleBrain.RichMediaCapabilities(canUseMacCanvas: true)
        )
        #expect(String(decoding: withCanvas, as: UTF8.self).contains(CompatibleBrain.macCanvasToolName))

        // CompatiblePlanning tool execution parity
        let nextArgs = Box(#"{"action":"draw","title":"晚安卡片","body":"记得锁门","theme":"midnight","shapes":[{"kind":"star","x":0.5,"y":0.5,"radius":0.18,"color":"gold","fill":true}]}"#)
        let mockCompat = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { _ in
            return (try self.chatToolResponse(name: CompatibleBrain.macCanvasToolName, argumentsJSON: nextArgs.get()), 200)
        }
        let sandbox = try makeTempDir("canvas-parity")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let controller = Controller(
            hub: nil,
            auditLogStore: AuditLogStore(fileURL: sandbox.appendingPathComponent("audit.jsonl"))
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.configureCompatible(mockCompat)

        let compatDraw = await controller.handle(.text("帮我做一张晚安提示卡"))
        #expect(compatDraw.warning != true)
        #expect(compatDraw.attachments?.first?.kind == .image)
        #expect(controller.desktopCanvas.isVisible)

        nextArgs.set(#"{"action":"close"}"#)
        let compatClose = await controller.handle(.text("收起来吧"))
        #expect(compatClose.warning != true)
        #expect(!controller.desktopCanvas.isVisible)

        // RealtimeHub tool registration + execution parity
        let rtTools = controller.realtimeHub.buildTools()
        #expect(rtTools.contains(where: { $0.name == CompatibleBrain.macCanvasToolName }))

        let rtTurnID = UUID()
        controller.beginRealtimeTurn(id: rtTurnID, request: "Realtime 画板测试")
        let rtDrawJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-canvas-1",
                name: CompatibleBrain.macCanvasToolName,
                arguments: #"{"action":"draw","title":"喝水提醒","body":"已经工作一小时啦","theme":"cream","shapes":[{"kind":"heart","x":0.5,"y":0.52,"radius":0.18,"color":"coral","fill":true}]}"#
            ),
            turnID: rtTurnID
        )
        #expect(rtDrawJSON.contains("\"ok\":true"))
        #expect(rtDrawJSON.contains("\"photo_sent\":true"))
        #expect(controller.desktopCanvas.isVisible)
        #expect(controller.history.turns.first(where: { $0.id == rtTurnID })?.attachments.count == 1)

        let rtCloseJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-canvas-2", name: CompatibleBrain.macCanvasToolName, arguments: #"{"action":"close"}"#),
            turnID: rtTurnID
        )
        #expect(rtCloseJSON.contains("\"ok\":true"))
        #expect(!controller.desktopCanvas.isVisible)

        // Restricted role in RealtimeHub cannot draw on Mac canvas
        controller.activeMemberRole = .child
        let rtChildTools = controller.realtimeHub.buildTools()
        #expect(!rtChildTools.contains(where: { $0.name == CompatibleBrain.macCanvasToolName }))
        let rtChildDeny = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-canvas-3", name: CompatibleBrain.macCanvasToolName, arguments: #"{"action":"draw","title":"测试"}"#),
            turnID: rtTurnID
        )
        #expect(rtChildDeny.contains("\"ok\":false"))
        #expect(!controller.desktopCanvas.isVisible)
    }
}
