import CoreGraphics
import Foundation
import ImageIO
import JarvisLink
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore

struct ImageGeneratorTests {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults(_ tag: String) -> UserDefaults {
        let suite = "jarvis.imggen.tests.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempAuditURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-imggen-\(tag)-\(UUID().uuidString).jsonl")
    }

    private func makeTinyPNG(width: Int = 64, height: Int = 64) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Problem.message("failed to create cgcontext")
        }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else {
            throw Problem.message("failed to create cgimage")
        }
        let buf = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buf as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw Problem.message("failed to create png destination")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("failed to finalize png")
        }
        return buf as Data
    }

    private func chatToolResponse(name: String, argumentsJSON: String) throws -> Data {
        let body: [String: Any] = [
            "choices": [[
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [[
                        "id": "call_\(UUID().uuidString.prefix(8))",
                        "type": "function",
                        "function": [
                            "name": name,
                            "arguments": argumentsJSON
                        ]
                    ]]
                ]
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - 1. Defaults, Supported Lists & Legacy UserDefaults Auto-Migration

    @Test func defaultsAndRetiredModelAutoMigration() {
        #expect(ImageGenerationSettings.defaultCloudModel == "gpt-image-2.6-flare")
        #expect(ImageGenerationSettings.defaultQualityValue == "medium")
        #expect(ImageGenerationSettings.supportedCloudModels == [
            "gpt-image-2.6-flare",
            "gpt-image-2.6-sunburst",
            "gpt-image-2",
            "gpt-image-2.5-flare",
            "gpt-image-2.5-sunburst"
        ])
        #expect(ImageGenerationSettings.supportedQualities == ["auto", "low", "medium", "high"])

        let freshDefaults = makeIsolatedDefaults("fresh")
        let fresh = ImageGenerationSettings.load(from: freshDefaults)
        #expect(fresh.cloudModel == "gpt-image-2.6-flare")
        #expect(fresh.defaultQuality == "medium")
        #expect(fresh.defaultSize == "1024x1024")

        // Retired legacy models (case-insensitive) auto-migrate to gpt-image-2.6-flare on load
        for retired in ["gpt-image-1", "GPT-IMAGE-1", "gpt-image-1-mini", "gpt-image-1.5", "dall-e-3", "DALL-E-3", "dall-e-2"] {
            let d = makeIsolatedDefaults("retired-\(retired)")
            d.set(retired, forKey: ImageGenerationSettings.modelPreferenceKey)
            let loaded = ImageGenerationSettings.load(from: d)
            #expect(loaded.cloudModel == "gpt-image-2.6-flare")
            #expect(d.string(forKey: ImageGenerationSettings.modelPreferenceKey) == "gpt-image-2.6-flare")
        }

        // Legacy cloudModelKey fallback also auto-migrates
        let legacyKeyDefaults = makeIsolatedDefaults("legacy-key")
        legacyKeyDefaults.set("gpt-image-1-mini", forKey: ImageGenerationSettings.cloudModelKey)
        let migratedLegacy = ImageGenerationSettings.load(from: legacyKeyDefaults)
        #expect(migratedLegacy.cloudModel == "gpt-image-2.6-flare")
        #expect(legacyKeyDefaults.string(forKey: ImageGenerationSettings.cloudModelKey) == "gpt-image-2.6-flare")

        // Active GPT Image 2.x models and custom third-party models are preserved untouched
        let activeDefaults = makeIsolatedDefaults("active")
        ImageGenerationSettings(cloudModel: "gpt-image-2.6-sunburst", defaultSize: "1536x1024", defaultQuality: "high").save(to: activeDefaults)
        let loadedActive = ImageGenerationSettings.load(from: activeDefaults)
        #expect(loadedActive.cloudModel == "gpt-image-2.6-sunburst")
        #expect(loadedActive.defaultSize == "1536x1024")
        #expect(loadedActive.defaultQuality == "high")

        let customDefaults = makeIsolatedDefaults("custom")
        customDefaults.set("my-custom-flux-model", forKey: ImageGenerationSettings.modelPreferenceKey)
        #expect(ImageGenerationSettings.load(from: customDefaults).cloudModel == "my-custom-flux-model")

        // Sanitized summary includes model and quality without leaking URLs or secrets
        let summary = loadedActive.sanitizedSummary(policy: .hybrid, hasOpenAIKey: true)
        #expect(summary?.contains("gpt-image-2.6-sunburst") == true)
        #expect(summary?.contains("high") == true)
        #expect(summary?.contains("1536x1024") == true)
    }

    // MARK: - 2. Ordered Deduplicated Fallback Chain

    @Test func fallbackChainOrderAndRetiredExclusion() {
        #expect(
            ImageGenerationSettings.fallbackChain(startingWith: "gpt-image-2.6-flare")
                == ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"]
        )
        #expect(
            ImageGenerationSettings.fallbackChain(startingWith: "gpt-image-2.6-sunburst")
                == ["gpt-image-2.6-sunburst", "gpt-image-2.6-flare", "gpt-image-2"]
        )
        #expect(
            ImageGenerationSettings.fallbackChain(startingWith: "gpt-image-2")
                == ["gpt-image-2", "gpt-image-2.6-flare", "gpt-image-2.6-sunburst"]
        )
        #expect(
            ImageGenerationSettings.fallbackChain(startingWith: "gpt-image-2.5-flare")
                == ["gpt-image-2.5-flare", "gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"]
        )
        // Retired models never appear in the cloud fallback chain
        for retired in ["gpt-image-1", "gpt-image-1-mini", "dall-e-3"] {
            let chain = ImageGenerationSettings.fallbackChain(startingWith: retired)
            #expect(chain == ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"])
            #expect(!chain.contains("gpt-image-1"))
            #expect(!chain.contains("gpt-image-1-mini"))
            #expect(!chain.contains("dall-e-3"))
        }
    }

    // MARK: - 3. Cloud Payload Quality Rules & Local Compatible Endpoint Isolation

    @Test func cloudPayloadSendsQualityWithoutResponseFormatAndLocalEndpointOmitsQuality() async throws {
        let png = try makeTinyPNG()
        let b64 = png.base64EncodedString()

        // Explicit payload assertions for low / medium / high / auto
        for quality in ["low", "medium", "high"] {
            let data = try ImageGenerator.buildRequestPayload(model: "gpt-image-2.6-flare", prompt: "sunset", size: "1024x1024", quality: quality)
            let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(obj["model"] as? String == "gpt-image-2.6-flare")
            #expect(obj["quality"] as? String == quality)
            #expect(obj["response_format"] == nil)
        }
        let autoData = try ImageGenerator.buildRequestPayload(model: "gpt-image-2.6-flare", prompt: "sunset", size: "1024x1024", quality: "auto")
        let autoObj = try #require(try JSONSerialization.jsonObject(with: autoData) as? [String: Any])
        #expect(autoObj["quality"] == nil)
        #expect(autoObj["response_format"] == nil)

        // End-to-end: OpenAI cloud receives quality="high" and no response_format; local compatible receives neither quality nor response_format
        let capturedBodies = Box<[[String: Any]]>([])
        let gen = ImageGenerator(transport: { req in
            let body = try #require(req.httpBody)
            let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            capturedBodies.modify { $0.append(obj) }
            return (try JSONSerialization.data(withJSONObject: ["data": [["b64_json": b64]]]), 200)
        })

        let approved: ImageGenerationRequest
        switch ExecutionPolicy.evaluateGenerateImage(prompt: "雪山日出", size: "1536x1024", utterance: "帮我画一张雪山日出") {
        case .allow(let req): approved = req
        case .deny(let msg): Issue.record("Unexpected deny: \(msg)"); return
        }

        // OpenAI Cloud
        let cloudRes = try await gen.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-sunburst", defaultQuality: "high"),
            policy: .hybrid,
            openAIKey: "sk-proj-test-key-0001"
        )
        #expect(!cloudRes.warning)
        #expect(cloudRes.actualModel == "gpt-image-2.6-sunburst")
        let cloudReq = try #require(capturedBodies.get().last)
        #expect(cloudReq["model"] as? String == "gpt-image-2.6-sunburst")
        #expect(cloudReq["quality"] as? String == "high")
        #expect(cloudReq["response_format"] == nil)

        // OpenAI Cloud with defaultQuality == "auto" omits quality
        _ = try await gen.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare", defaultQuality: "auto"),
            policy: .hybrid,
            openAIKey: "sk-proj-test-key-0001"
        )
        let cloudAutoReq = try #require(capturedBodies.get().last)
        #expect(cloudAutoReq["model"] as? String == "gpt-image-2.6-flare")
        #expect(cloudAutoReq["quality"] == nil)
        #expect(cloudAutoReq["response_format"] == nil)

        // Local compatible endpoint MUST NOT receive OpenAI quality field even when defaultQuality == "high"
        let localRes = try await gen.generate(
            approved,
            settings: ImageGenerationSettings(
                cloudModel: "gpt-image-2.6-flare",
                defaultQuality: "high",
                localAddress: "http://127.0.0.1:8188/v1",
                localModel: "flux-schnell",
                preferLocal: true
            ),
            policy: .hybrid,
            openAIKey: "sk-proj-test-key-0001"
        )
        #expect(!localRes.warning)
        #expect(localRes.actualModel == "flux-schnell")
        let localReq = try #require(capturedBodies.get().last)
        #expect(localReq["model"] as? String == "flux-schnell")
        #expect(localReq["quality"] == nil)
        #expect(localReq["response_format"] == nil)
    }

    // MARK: - 4. Conversational assistant_config (Model + Quality + Retired Rejection)

    @Test @MainActor func conversationalAssistantConfigSwitchesModelAndQualityAndRejectsRetired() async throws {
        let defaults = makeIsolatedDefaults("cfg-switch")
        let noKeychainCompatible = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noKeychainSpeech = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let controller = Controller(auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("cfg-switch")))
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatible,
            speechStore: noKeychainSpeech,
            cloudKeyLoader: { _ in nil }
        )

        // Starts at gpt-image-2.6-flare + medium
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2.6-flare")
        #expect(controller.imageGenerationSettings.defaultQuality == "medium")

        // Switch to sunburst + high via natural Chinese
        let r1 = await controller.applyConversationalConfig("把生图模型切到 sunburst，画质调成精细", speechStore: noKeychainSpeech)
        #expect(r1.ok)
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2.6-sunburst")
        #expect(controller.imageGenerationSettings.defaultQuality == "high")
        #expect(ImageGenerationSettings.load(from: defaults).cloudModel == "gpt-image-2.6-sunburst")
        #expect(ImageGenerationSettings.load(from: defaults).defaultQuality == "high")

        // Switch quality to auto without clobbering size
        let r2 = await controller.applyConversationalConfig("把生图画质改成 auto", speechStore: noKeychainSpeech)
        #expect(r2.ok)
        #expect(controller.imageGenerationSettings.defaultQuality == "auto")
        #expect(controller.imageGenerationSettings.defaultSize == "1024x1024")

        // Switch to gpt-image-2 and low quality
        let r3 = await controller.applyConversationalConfig("把生图模型改成 gpt-image-2，画质改成 low", speechStore: noKeychainSpeech)
        #expect(r3.ok)
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2")
        #expect(controller.imageGenerationSettings.defaultQuality == "low")

        // Retired model is rejected cleanly and does NOT overwrite active config
        let r4 = await controller.applyConversationalConfig("把生图模型改成 gpt-image-1", speechStore: noKeychainSpeech)
        #expect(!r4.ok)
        #expect(r4.reply.contains("已下线"))
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2")
    }

    // MARK: - 5. Three-Entry Parity for generate_image Optional quality & model Overrides

    @Test @MainActor func threeEntryParityForPerRequestQualityAndModelOverrides() async throws {
        let png = try makeTinyPNG()
        let b64 = png.base64EncodedString()
        let captured = Box<[[String: Any]]>([])

        let imgGen = ImageGenerator(transport: { req in
            let body = try #require(req.httpBody)
            let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            captured.modify { $0.append(obj) }
            return (try JSONSerialization.data(withJSONObject: ["data": [["b64_json": b64]]]), 200)
        })

        let defaults = makeIsolatedDefaults("three-override")
        let noKeychainCompatible = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noKeychainSpeech = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let controller = Controller(
            auditLogStore: AuditLogStore(fileURL: makeTempAuditURL("three-override")),
            imageGenerator: imgGen,
            imageGenerationSettings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare", defaultQuality: "medium")
        )
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatible,
            speechStore: noKeychainSpeech,
            cloudKeyLoader: { _ in "sk-proj-override-key-1234" }
        )
        controller.applyDataPolicy(.hybrid, allowLAN: false)

        // Entry 1: Controller direct utterance inference ("画精细一点" + "sunburst")
        let direct = try await controller.performGenerateImage(
            prompt: "星空下的海边木屋",
            utterance: "用 sunburst 帮我画一张星空下的海边木屋，画精细一点",
            source: .mac
        )
        #expect(!direct.warning)
        let req1 = try #require(captured.get().last)
        #expect(req1["model"] as? String == "gpt-image-2.6-sunburst")
        #expect(req1["quality"] as? String == "high")
        #expect(req1["response_format"] == nil)

        // Entry 2: CompatiblePlanning generate_image with explicit quality + model + size
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let compatBrain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .hybrid) { _ in
            return (try self.chatToolResponse(
                name: CompatibleBrain.generateImageToolName,
                argumentsJSON: #"{"prompt":"水彩风格的小狐狸","size":"1536x1024","quality":"high","model":"gpt-image-2.6-sunburst"}"#
            ), 200)
        }
        controller.configureCompatible(compatBrain)
        let compatFeedback = await controller.handle(.text("来一张精致的水彩小狐狸"))
        #expect(compatFeedback.warning != true)
        #expect(compatFeedback.attachments?.first?.kind == .image)
        let req2 = try #require(captured.get().last)
        #expect(req2["model"] as? String == "gpt-image-2.6-sunburst")
        #expect(req2["quality"] as? String == "high")
        #expect(req2["size"] as? String == "1536x1024")
        #expect(req2["response_format"] == nil)

        // Entry 3: RealtimeHub generate_image with explicit model + quality AND assistant_config with image_quality
        let rtHub = controller.realtimeHub
        let rtTurnID = UUID()
        controller.beginRealtimeTurn(id: rtTurnID, request: "Realtime 生图覆写测试")

        let rtGen = await rtHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-img-override",
                name: CompatibleBrain.generateImageToolName,
                arguments: #"{"prompt":"简笔画小狗","quality":"low","model":"gpt-image-2"}"#
            ),
            turnID: rtTurnID
        )
        #expect(rtGen.contains("\"photo_sent\":true"))
        let req3 = try #require(captured.get().last)
        #expect(req3["model"] as? String == "gpt-image-2")
        #expect(req3["quality"] as? String == "low")
        #expect(req3["response_format"] == nil)

        let rtCfg = await rtHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-cfg-quality",
                name: CompatibleBrain.assistantConfigToolName,
                arguments: #"{"action":"set_image_config","image_model":"gpt-image-2.6-sunburst","image_quality":"high"}"#
            ),
            turnID: rtTurnID
        )
        #expect(rtCfg.contains("\"ok\":true"))
        #expect(controller.imageGenerationSettings.cloudModel == "gpt-image-2.6-sunburst")
        #expect(controller.imageGenerationSettings.defaultQuality == "high")
    }
}
