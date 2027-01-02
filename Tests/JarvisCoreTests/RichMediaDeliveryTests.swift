import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

@Suite(.serialized)
struct RichMediaDeliveryTests {

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { self.value = initial }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults(_ tag: String) -> UserDefaults {
        let suite = "test.richmedia.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempDir(_ tag: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-richmedia-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeSyntheticJPEG(width: Int = 640, height: Int = 360) throws -> Data {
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
        ctx.setFillColor(CGColor(red: 0.12, green: 0.45, blue: 0.72, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.85, blue: 0.25, alpha: 1.0))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        guard let image = ctx.makeImage() else {
            throw Problem.message("无法生成测试图像")
        }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Problem.message("无法创建 JPEG 编码器")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("JPEG 编码失败")
        }
        return buffer as Data
    }

    private func makeSyntheticPCM24k(durationMs: Int = 150) -> Data {
        let samples = max(1, 24_000 * durationMs / 1000)
        var data = Data(capacity: samples * 2)
        for i in 0..<samples {
            let v = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 24_000.0) * 12_000.0)
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func chatToolResponse(name: String, argumentsJSON: String, reply: String = "") throws -> Data {
        let resp: [String: Any] = [
            "id": "chatcmpl-rm-\(UUID().uuidString)",
            "object": "chat.completion",
            "choices": [[
                "index": 0,
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": reply,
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

    // MARK: - 1. JarvisLink Downlink Rich-Media Protocol & Size Caps

    @MainActor @Test(.timeLimit(.minutes(1)))
    func downlinkMediaAttachmentRoundTripAndSizeCapsEnforced() async throws {
        let jpeg = try makeSyntheticJPEG(width: 800, height: 450)
        let pdfBytes = Data("%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n".utf8)

        let imgAtt = try MediaAttachment.validated(
            kind: .image,
            filename: "../../evil/客厅摄像头.jpg",
            mimeType: "image/jpeg",
            data: jpeg,
            caption: "客厅摄像头 · 800×450"
        )
        // Filename must be strictly sanitized against traversal.
        #expect(imgAtt.filename == "客厅摄像头.jpg")
        #expect(!imgAtt.filename.contains(".."))
        #expect(!imgAtt.filename.contains("/"))
        #expect(imgAtt.byteCount == jpeg.count)

        let fileAtt = try MediaAttachment.validated(
            kind: .file,
            filename: "家庭体检报告.pdf",
            mimeType: "application/pdf",
            data: pdfBytes,
            caption: "文档/家庭体检报告.pdf"
        )

        // Hard size caps: image > 4 MB rejected; file > 12 MB rejected; empty rejected.
        #expect(throws: MediaAttachmentError.emptyData) {
            _ = try MediaAttachment.validated(kind: .image, filename: "empty.jpg", mimeType: "image/jpeg", data: Data())
        }
        let oversizedImage = Data(repeating: 0xAB, count: MediaAttachment.maxImageBytes + 1)
        #expect(throws: MediaAttachmentError.exceedsImageLimit(actual: oversizedImage.count, limit: MediaAttachment.maxImageBytes)) {
            _ = try MediaAttachment.validated(kind: .image, filename: "huge.jpg", mimeType: "image/jpeg", data: oversizedImage)
        }
        let oversizedFile = Data(repeating: 0xCD, count: MediaAttachment.maxFileBytes + 1)
        #expect(throws: MediaAttachmentError.exceedsFileLimit(actual: oversizedFile.count, limit: MediaAttachment.maxFileBytes)) {
            _ = try MediaAttachment.validated(kind: .file, filename: "huge.pdf", mimeType: "application/pdf", data: oversizedFile)
        }

        // Unvalidated oversized attachment cannot be sent via StreamFrame.mediaDown either.
        let unvalidatedOversized = MediaAttachment(kind: .image, filename: "bad.jpg", mimeType: "image/jpeg", data: oversizedImage)
        #expect(throws: Error.self) {
            _ = try StreamFrame.mediaDown(turnID: UUID(), attachment: unvalidatedOversized)
        }

        // Live loopback TLS-PSK delivery over PersistentClient.
        let server = Remote()
        defer { server.stop() }
        let turnID = UUID()
        let rejectedOversizedSend = Box(false)

        server.realtimeSession = { link in
            link.send(.ready(model: "test-model", realtimeEnabled: false, localVoiceEnabled: true))
            for await frame in link.incoming {
                if frame.kind == .control, case .textTurn(let id, _, _) = frame.decodeControl() {
                    let badSent = link.sendAttachment(turnID: id, attachment: unvalidatedOversized)
                    rejectedOversizedSend.set(!badSent)
                    #expect(link.sendAttachment(turnID: id, attachment: imgAtt))
                    #expect(link.sendAttachment(turnID: id, attachment: fileAtt))
                    link.send(.turnDone(turnID: id, feedback: Feedback("已发送图片和文件。", answer: "已发送图片和文件。")))
                }
            }
        }

        var pairing: Pairing?
        try server.start(host: "127.0.0.1") { pairing = $0 } handle: { _ in Feedback("ok") }
        for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(40)) }
        let pair = try #require(pairing)

        let client = PersistentClient()
        client.enableSystemPathMonitor = false
        defer { client.disconnect() }

        var receivedAttachments = [MediaAttachment]()
        var finished = false
        client.onEvent = { event in
            switch event {
            case .mediaAttachment(let id, let att) where id == turnID:
                receivedAttachments.append(att)
            case .turnDone(let id, _) where id == turnID:
                finished = true
            default:
                break
            }
        }
        client.connect(to: pair)
        for _ in 0..<60 where client.state != .connected { try await Task.sleep(for: .milliseconds(30)) }
        #expect(client.state == .connected)

        client.sendControl(.textTurn(turnID: turnID, text: "发图和文件"))
        for _ in 0..<100 where !finished { try await Task.sleep(for: .milliseconds(30)) }

        #expect(finished)
        #expect(rejectedOversizedSend.get())
        #expect(receivedAttachments == [imgAtt, fileAtt])

        // Timeline attachment deduplication & retention.
        var timeline = Timeline()
        timeline.beginTurn(id: turnID, request: "发图和文件")
        timeline.appendAttachment(id: turnID, attachment: imgAtt)
        timeline.appendAttachment(id: turnID, attachment: imgAtt) // duplicate ignored
        timeline.appendAttachment(id: turnID, attachment: fileAtt)
        #expect(timeline.turns.first?.attachments.count == 2)
    }

    // MARK: - 2. Tailscale Wi-Fi -> 5G/Cellular Proactive Reconnect & Debounce

    @MainActor @Test(.timeLimit(.minutes(1)))
    func persistentClientProactivelyRebuildsAndSkipsLANProbeOnCellularSwitch() async throws {
        let key = Remote.newKey()
        let server = Remote()
        defer { server.stop() }
        var sessionCount = 0
        server.realtimeSession = { link in
            sessionCount += 1
            link.send(.ready(model: "local-voice", realtimeEnabled: false, localVoiceEnabled: true))
            for await _ in link.incoming {}
        }

        var pairing: Pairing?
        try server.start(host: "127.0.0.1", port: 0, key: key) { pairing = $0 } handle: { _, _ in Feedback("ok") }
        for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(40)) }
        let basePair = try #require(pairing)
        // Use loopback as remoteHost too so the reconnect succeeds immediately in test sandbox while exercising `.remote` route.
        let dualPair = Pairing(host: basePair.host, port: basePair.port, key: basePair.key, remoteHost: "127.0.0.1")

        let client = PersistentClient()
        client.enableSystemPathMonitor = false
        client.pathChangeDebounceDelay = .milliseconds(80)
        client.heartbeatInterval = .seconds(60)
        client.staleTimeout = .seconds(120)
        defer { client.disconnect() }

        var routeHistory = [PersistentClient.Route]()
        client.onRouteChange = { routeHistory.append($0) }
        client.connect(to: dualPair)
        for _ in 0..<60 where client.state != .connected { try await Task.sleep(for: .milliseconds(30)) }
        #expect(client.state == .connected)
        #expect(client.activeRoute == .lan)
        #expect(sessionCount == 1)

        // Baseline Wi-Fi snapshot should not cause unnecessary teardown.
        let wifiPath = PersistentClient.NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFiOrWired: true,
            usesCellular: false,
            signature: "up|lan|nocell|en0:wifi"
        )
        client.handleNetworkPathUpdate(wifiPath)
        try await Task.sleep(for: .milliseconds(120))
        #expect(sessionCount == 1)

        // Rapid flap -> cellular-only (5G/Tailscale): debounced once, skips 1.5s LAN probe, switches straight to `.remote` well under 2s!
        let flapPath = PersistentClient.NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFiOrWired: false,
            usesCellular: true,
            signature: "up|nolan|cell|pdp_ip0:cellular-flap"
        )
        let cellularPath = PersistentClient.NetworkPathSnapshot(
            isSatisfied: true,
            usesWiFiOrWired: false,
            usesCellular: true,
            signature: "up|nolan|cell|pdp_ip0:cellular,utun4:other"
        )
        client.handleNetworkPathUpdate(flapPath)
        try await Task.sleep(for: .milliseconds(25))
        client.handleNetworkPathUpdate(cellularPath)

        for _ in 0..<60 where !(client.state == .connected && client.activeRoute == .remote && sessionCount >= 2) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(client.state == .connected)
        #expect(client.activeRoute == .remote)
        #expect(sessionCount == 2) // Debounced: flap did NOT spawn an extra socket!
        #expect(routeHistory.contains(.remote))

        // Return home to Wi-Fi: automatically switches back to `.lan`.
        client.handleNetworkPathUpdate(wifiPath)
        for _ in 0..<60 where !(client.state == .connected && client.activeRoute == .lan && sessionCount >= 3) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(client.state == .connected)
        #expect(client.activeRoute == .lan)
        #expect(sessionCount == 3)
    }

    // MARK: - 3. Camera Photo Downlink, Privacy Switch & Role Guardrails

    @Test @MainActor
    func cameraPhotoDeliveryEnforcesPrivacySwitchRoleAndNegationGates() async throws {
        let defaults = makeIsolatedDefaults("camera-photo")
        let tempDir = try makeTempDir("cam-audit")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))

        let raw4K = try makeSyntheticJPEG(width: 2560, height: 1440)
        let captureCount = Box(0)
        let privacySwitchState = Box("on") // privacySwitchMeansCameraOn == true -> "on" = open, "off" = masked

        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "ha-token-secret") { req in
            if req.url?.path.hasSuffix("/states/switch.living_cam_power") == true {
                let st = privacySwitchState.get()
                return (Data(#"{"entity_id":"switch.living_cam_power","state":"\#(st)"}"#.utf8), 200)
            }
            return (Data("[]".utf8), 200)
        }
        let camClient = CameraGatewayClient(transport: { _ in
            captureCount.modify { $0 += 1 }
            return (raw4K, 200)
        })
        let visionRouter = VisionRouter(transport: { _ in
            let body: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "客厅里光线柔和，沙发上没有人。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: body), 200)
        })

        let controller = Controller(
            hub: hub,
            auditLogStore: auditStore,
            visionRouter: visionRouter,
            visionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b"),
            cameraGatewayClient: camClient
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.cameraCredentialLoader = { _ in "" }
        controller.updateCameraGatewayAddress("http://127.0.0.1:1984", defaults: defaults)
        controller.updateCameraBindings([
            CameraBinding(
                alias: "客厅摄像头",
                streamName: "living_cam",
                room: "客厅",
                privacyZone: true,
                allowRestrictedLook: false,
                canLook: true,
                privacySwitchEntityID: "switch.living_cam_power",
                privacySwitchMeansCameraOn: true
            )
        ], defaults: defaults)

        // (a) Privacy switch OFF (masked/sleeping) -> strictly refuses capture & sends NO photo!
        privacySwitchState.set("off")
        let maskedFB = await controller.handle(.text("拍张客厅照片发我"), auditSource: .iphone)
        #expect(maskedFB.warning == true)
        #expect(maskedFB.attachments == nil)
        #expect(captureCount.get() == 0)

        // (b) Restricted role (child) on privacy zone -> strictly denied & 0 captures!
        privacySwitchState.set("on")
        controller.activeMemberRole = .child
        let childFB = await controller.handle(.text("拍张客厅照片发我"), auditSource: .iphone)
        #expect(childFB.warning == true)
        #expect(childFB.attachments == nil)
        #expect(captureCount.get() == 0)

        // (c) Negated utterance -> strictly denied & 0 captures!
        controller.activeMemberRole = .owner
        let negatedFB = await controller.handle(.text("先别拍客厅照片发我"), auditSource: .iphone)
        #expect(negatedFB.attachments == nil)
        #expect(captureCount.get() == 0)

        // (d) Owner + privacy open -> captures ONCE in memory (<= 1024px), returns both text & image attachment!
        let okFB = await controller.handle(.text("拍张客厅照片发我"), auditSource: .iphone)
        #expect(okFB.warning != true)
        #expect(captureCount.get() == 1)
        let att = try #require(okFB.attachments?.first)
        #expect(att.kind == .image)
        #expect(att.mimeType == "image/jpeg")
        #expect(att.byteCount <= MediaAttachment.maxImageBytes)
        #expect(att.filename.contains("客厅摄像头"))

        // Audit log must contain 0 base64 / raw image payloads.
        let auditRaw = (try? String(contentsOf: tempDir.appendingPathComponent("audit.jsonl"), encoding: .utf8)) ?? ""
        #expect(!auditRaw.contains("data:image/"))
        #expect(!auditRaw.contains("/9j/4AAQ"))
    }

    // MARK: - 4. Mac Screenshot Downlink (`send_mac_screen`) Role & Negation Gates

    @Test @MainActor
    func sendMacScreenEnforcesOwnerMemberRoleAndDownsamplesInMemory() async throws {
        let tempDir = try makeTempDir("macscreen")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let auditStore = AuditLogStore(fileURL: tempDir.appendingPathComponent("audit.jsonl"))
        let bigScreen = try makeSyntheticJPEG(width: 2400, height: 1500)
        let captureCalls = Box(0)

        let controller = Controller(
            hub: nil,
            auditLogStore: auditStore,
            macScreenCaptureOverride: {
                captureCalls.modify { $0 += 1 }
                return bigScreen
            }
        )

        // child & guest strictly blocked BEFORE capturing!
        for role in [FamilyRole.child, FamilyRole.guest] {
            controller.activeMemberRole = role
            let denied = await controller.handle(.text("把电脑屏幕截图发我"), auditSource: .iphone)
            #expect(denied.warning == true)
            #expect(denied.attachments == nil)
        }
        #expect(captureCalls.get() == 0)

        // Negation blocked BEFORE capturing!
        controller.activeMemberRole = .owner
        let neg = await controller.handle(.text("先别把电脑屏幕截图发我"), auditSource: .iphone)
        #expect(neg.attachments == nil)
        #expect(captureCalls.get() == 0)

        // owner & member succeed and downsample to <= 1600px JPEG.
        for role in [FamilyRole.owner, FamilyRole.member] {
            controller.activeMemberRole = role
            let fb = await controller.handle(.text("把电脑屏幕截图发到手机"), auditSource: .iphone)
            #expect(fb.warning != true)
            let att = try #require(fb.attachments?.first)
            #expect(att.kind == .image)
            #expect(att.mimeType == "image/jpeg")
            #expect(att.byteCount <= MediaAttachment.maxImageBytes)
            #expect((att.caption ?? "").contains("1600×1000"))
        }
        #expect(captureCalls.get() == 2)
    }

    // MARK: - 5. Whitelisted NAS / Library File Delivery (`send_library_file`) Security Gates

    @Test @MainActor
    func sendLibraryFileEnforcesWhitelistTraversalSymlinkSecretsSizeAndRole() async throws {
        let sandbox = try makeTempDir("lib-sandbox")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let rootDir = sandbox.appendingPathComponent("FamilyDocs", isDirectory: true)
        let outsideDir = sandbox.appendingPathComponent("OutsideSecret", isDirectory: true)
        let sshDir = rootDir.appendingPathComponent(".ssh", isDirectory: true)
        let gitDir = rootDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let normalPDF = rootDir.appendingPathComponent("家庭体检报告.pdf")
        try Data("%PDF-1.4\nfamily-report\n%%EOF\n".utf8).write(to: normalPDF)

        let outsideFile = outsideDir.appendingPathComponent("private.txt")
        try Data("outside-secret-data".utf8).write(to: outsideFile)
        let escapeSymlink = rootDir.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideFile)

        try Data("Host secret\n".utf8).write(to: sshDir.appendingPathComponent("config"))
        try Data("ref: refs/heads/main\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
        try Data("API_KEY=sk-secret-1234567890".utf8).write(to: rootDir.appendingPathComponent("prod.pem"))
        try Data("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END PRIVATE KEY-----\n".utf8)
            .write(to: rootDir.appendingPathComponent("disguised-notes.txt"))

        // Oversized 12 MB + 4 KB file
        let hugeFile = rootDir.appendingPathComponent("huge-archive.bin")
        try Data(repeating: 0x41, count: MediaAttachment.maxFileBytes + 4096).write(to: hugeFile)

        let auditStore = AuditLogStore(fileURL: sandbox.appendingPathComponent("audit.jsonl"))
        let controller = Controller(
            hub: nil,
            librarySearchRoots: [rootDir.path],
            auditLogStore: auditStore
        )

        // (a) child & guest strictly blocked
        for role in [FamilyRole.child, FamilyRole.guest] {
            controller.activeMemberRole = role
            let r = await controller.performSendLibraryFile(
                queryOrPath: "家庭体检报告.pdf",
                utterance: "把家庭体检报告.pdf 发我",
                source: .iphone
            )
            #expect(r.warning)
            #expect(r.attachment == nil)
        }

        controller.activeMemberRole = .owner

        // (b) Traversal, absolute path, symlink escape, .ssh, .git, .pem, disguised PEM header, oversized >12MB, negation
        let blockedCases: [(query: String, utterance: String)] = [
            ("../OutsideSecret/private.txt", "把 ../OutsideSecret/private.txt 发我"),
            ("/etc/passwd", "把 /etc/passwd 发我"),
            ("escape.txt", "把 escape.txt 发我"),
            (".ssh/config", "把 .ssh/config 发我"),
            (".git/HEAD", "把 .git/HEAD 发我"),
            ("prod.pem", "把 prod.pem 发我"),
            ("disguised-notes.txt", "把 disguised-notes.txt 发我"),
            ("huge-archive.bin", "把 huge-archive.bin 发我"),
            ("家庭体检报告.pdf", "先别把家庭体检报告.pdf 发我"),
            ("家庭体检报告.pdf", "他说「把家庭体检报告.pdf 发我」")
        ]
        for testCase in blockedCases {
            let res = await controller.performSendLibraryFile(
                queryOrPath: testCase.query,
                utterance: testCase.utterance,
                source: .iphone
            )
            #expect(res.warning, "Must block \(testCase.query) / \(testCase.utterance)")
            #expect(res.attachment == nil, "Must never attach blocked file \(testCase.query)")
        }

        // (c) Valid whitelisted PDF succeeds as `.file` attachment!
        let ok = await controller.handle(.text("把家庭体检报告.pdf 发到手机"), auditSource: .iphone)
        #expect(ok.warning != true)
        let att = try #require(ok.attachments?.first)
        #expect(att.kind == .file)
        #expect(att.filename == "家庭体检报告.pdf")
        #expect(att.mimeType == "application/pdf")
        #expect(att.byteCount == Data("%PDF-1.4\nfamily-report\n%%EOF\n".utf8).count)
    }

    // MARK: - 6. AI Image Generation (`generate_image`) DataPolicy.local Hard Gate, Mock Cloud/Local & Audit Redaction

    @Test @MainActor
    func imageGeneratorEnforcesDataPolicyLocalZeroCloudAndRedactsAudit() async throws {
        let tempDir = try makeTempDir("imggen")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let auditFile = tempDir.appendingPathComponent("audit.jsonl")
        let auditStore = AuditLogStore(fileURL: auditFile)
        let sampleJPEG = try makeSyntheticJPEG(width: 512, height: 512)
        let b64 = sampleJPEG.base64EncodedString()

        let requests = Box<[URLRequest]>([])
        let generator = ImageGenerator(transport: { req in
            requests.modify { $0.append(req) }
            let resp: [String: Any] = ["data": [["b64_json": b64]]]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        })

        let approved: ImageGenerationRequest
        switch ExecutionPolicy.evaluateGenerateImage(prompt: "一只在窗台晒太阳的橘猫", utterance: "帮我画一只在窗台晒太阳的橘猫") {
        case .allow(let req): approved = req
        case .deny(let msg): Issue.record("Unexpected deny: \(msg)"); return
        }

        // (a) DataPolicy.local + unconfigured local endpoint -> 0 network calls EVEN WITH OpenAI API key!
        let localUnconf = try await generator.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare", localAddress: "", localModel: ""),
            policy: .local,
            allowLAN: false,
            openAIKey: "sk-proj-super-secret-key-99999",
            auditSource: .iphone,
            auditStore: auditStore
        )
        #expect(localUnconf.warning)
        #expect(localUnconf.attachment == nil)
        #expect(requests.get().isEmpty)

        // (b) DataPolicy.local + public localAddress -> throws DataPolicy error with 0 network calls!
        await #expect(throws: Error.self) {
            _ = try await generator.generate(
                approved,
                settings: ImageGenerationSettings(localAddress: "https://public.example.com/v1", localModel: "flux"),
                policy: .local,
                allowLAN: false,
                openAIKey: "sk-proj-super-secret-key-99999",
                auditStore: auditStore
            )
        }
        #expect(requests.get().isEmpty)

        // (c) DataPolicy.local + loopback OpenAI-compatible local endpoint -> succeeds locally (outbound == .none)!
        let localOK = try await generator.generate(
            approved,
            settings: ImageGenerationSettings(localAddress: "http://127.0.0.1:8188/v1", localModel: "flux-schnell"),
            policy: .local,
            allowLAN: false,
            openAIKey: "sk-proj-super-secret-key-99999",
            auditSource: .mac,
            auditStore: auditStore
        )
        #expect(!localOK.warning)
        #expect(localOK.outbound == .none)
        #expect(localOK.attachment?.kind == .image)
        #expect(requests.get().count == 1)
        #expect(requests.get().last?.url?.absoluteString == "http://127.0.0.1:8188/v1/images/generations")

        // (d) DataPolicy.hybrid + OpenAI cloud -> calls /v1/images/generations with gpt-image-2.6-flare + quality=medium (no response_format)!
        let cloudOK = try await generator.generate(
            approved,
            settings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare"),
            policy: .hybrid,
            allowLAN: false,
            openAIKey: "sk-proj-super-secret-key-99999",
            auditSource: .iphone,
            auditStore: auditStore
        )
        #expect(!cloudOK.warning)
        #expect(cloudOK.outbound == .cloud)
        #expect(cloudOK.attachment?.kind == .image)
        #expect(cloudOK.attachment?.byteCount ?? 0 <= MediaAttachment.maxImageBytes)
        #expect(requests.get().count == 2)
        #expect(requests.get().last?.url?.absoluteString == "https://api.openai.com/v1/images/generations")
        #expect(requests.get().last?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-proj-super-secret-key-99999")
        let cloudBody = try #require(requests.get().last?.httpBody)
        let cloudJSON = try #require(try JSONSerialization.jsonObject(with: cloudBody) as? [String: Any])
        #expect(cloudJSON["model"] as? String == "gpt-image-2.6-flare")
        #expect(cloudJSON["quality"] as? String == "medium")
        #expect(cloudJSON["response_format"] == nil)

        // Audit file MUST contain 0 base64 image payload and 0 API key!
        let auditRaw = try String(contentsOf: auditFile, encoding: .utf8)
        #expect(!auditRaw.contains(b64.prefix(32)))
        #expect(!auditRaw.contains("sk-proj-super-secret-key-99999"))
        #expect(!auditRaw.contains("data:image/"))
    }

    // MARK: - 7. KV Prefix Zero-Regression & Sanitized AssistantConfigSummary

    @Test func kvPrefixIsByteIdenticalWhenUnconfiguredAndConfigSummaryIsSanitized() throws {
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)
        let fixtures = ["客厅灯", "卧室灯"]

        let baseline = try brain.buildPrewarmRequestBody(fixtures: fixtures, persona: .default, memoryContext: "")
        let explicitNone = try brain.buildPrewarmRequestBody(
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            cameraAliases: [],
            speakerAliases: [],
            defaultSpeakerAlias: nil,
            richMedia: .none
        )
        #expect(baseline == explicitNone)

        let baselineText = String(decoding: baseline, as: UTF8.self)
        #expect(!baselineText.contains(CompatibleBrain.sendMacScreenToolName))
        #expect(!baselineText.contains(CompatibleBrain.sendLibraryFileToolName))
        #expect(!baselineText.contains(CompatibleBrain.generateImageToolName))

        let enabledCaps = CompatibleBrain.RichMediaCapabilities(
            canSendMacScreen: true,
            canSendLibraryFile: true,
            canGenerateImage: true
        )
        let withRichMedia = try brain.buildPrewarmRequestBody(
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            richMedia: enabledCaps
        )
        let withText = String(decoding: withRichMedia, as: UTF8.self)
        #expect(withText.contains(CompatibleBrain.sendMacScreenToolName))
        #expect(withText.contains(CompatibleBrain.sendLibraryFileToolName))
        #expect(withText.contains(CompatibleBrain.generateImageToolName))

        // AssistantConfigSummary redacts secrets/URLs and reports sanitized image generation state.
        let summary = AssistantConfigSummary(
            dataPolicy: .hybrid,
            allowLAN: false,
            activeBrainLabel: "GPT-6 Luna",
            voiceSummary: "本地语音",
            persona: .default,
            confirmationMode: .highRiskOnly,
            wakeWordEnabled: false,
            wakeWords: [],
            roomAliasCount: 0,
            routineCount: 0,
            memberLabel: "家长",
            imageGenerationLabel: "云端 gpt-image-2.6-flare（画质 medium） sk-secret123456789 http://192.168.1.9:8188"
        )
        let formatted = summary.formattedSummary()
        #expect(formatted.contains("图像生成："))
        #expect(formatted.contains("gpt-image-2.6-flare"))
        #expect(!formatted.contains("sk-secret123456789"))
        #expect(!formatted.contains("192.168.1.9"))
    }

    // MARK: - 8. Three-Entry Parity (CompatiblePlanning / Controller / RealtimeHub)

    @Test @MainActor
    func threeEntryParityForAllFourRichMediaTools() async throws {
        let defaults = makeIsolatedDefaults("three-entry")
        let sandbox = try makeTempDir("three-entry")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let rootDir = sandbox.appendingPathComponent("NAS", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let reportURL = rootDir.appendingPathComponent("装修清单.md")
        try Data("# 装修清单\n- 客厅吸顶灯\n".utf8).write(to: reportURL)

        let sampleJPEG = try makeSyntheticJPEG(width: 1280, height: 720)
        let b64 = sampleJPEG.base64EncodedString()

        let camClient = CameraGatewayClient(transport: { _ in (sampleJPEG, 200) })
        let visionRouter = VisionRouter(transport: { _ in
            let body: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "客厅干净整洁。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: body), 200)
        })
        let imgGen = ImageGenerator(transport: { _ in
            let resp: [String: Any] = ["data": [["b64_json": b64]]]
            return (try JSONSerialization.data(withJSONObject: resp), 200)
        })

        let controller = Controller(
            hub: nil,
            librarySearchRoots: [rootDir.path],
            auditLogStore: AuditLogStore(fileURL: sandbox.appendingPathComponent("audit.jsonl")),
            visionRouter: visionRouter,
            visionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b"),
            cameraGatewayClient: camClient,
            imageGenerator: imgGen,
            imageGenerationSettings: ImageGenerationSettings(cloudModel: "gpt-image-2.6-flare", localAddress: "http://127.0.0.1:8188/v1", localModel: "flux"),
            macScreenCaptureOverride: { sampleJPEG }
        )
        controller.applyDataPolicy(.local, allowLAN: false)
        controller.cameraCredentialLoader = { _ in "" }
        controller.updateCameraGatewayAddress("http://127.0.0.1:1984", defaults: defaults)
        controller.updateCameraBindings([
            CameraBinding(alias: "客厅摄像头", streamName: "living", room: "客厅", canLook: true)
        ], defaults: defaults)

        // Entry 1: CompatibleBrain tool parsing + Controller execution
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let nextTool = Box<(String, String)>(("send_mac_screen", "{}"))
        let compatBrain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { _ in
            let (name, args) = nextTool.get()
            return (try self.chatToolResponse(name: name, argumentsJSON: args), 200)
        }
        controller.configureCompatible(compatBrain)

        nextTool.set((CompatibleBrain.sendMacScreenToolName, "{}"))
        let c1 = await controller.handle(.text("同步一下电脑上的画面给这边"))
        #expect(c1.warning != true)
        #expect(c1.attachments?.first?.kind == .image)

        nextTool.set((CompatibleBrain.sendLibraryFileToolName, #"{"query":"装修清单.md"}"#))
        let c2 = await controller.handle(.text("发一份装修清单"))
        #expect(c2.warning != true)
        #expect(c2.attachments?.first?.kind == .file)
        #expect(c2.attachments?.first?.filename == "装修清单.md")

        nextTool.set((CompatibleBrain.generateImageToolName, #"{"prompt":"水彩风格的海边日落"}"#))
        let c3 = await controller.handle(.text("来一张水彩日落"))
        #expect(c3.warning != true)
        #expect(c3.attachments?.first?.kind == .image)

        nextTool.set((CompatibleBrain.cameraLookToolName, #"{"camera":"客厅摄像头","question":"客厅怎么样","send_photo":true}"#))
        let c4 = await controller.handle(.text("瞧瞧家里现在啥样"))
        #expect(c4.warning != true)
        #expect(c4.attachments?.first?.kind == .image)

        // Entry 2: RealtimeHub parity (all 4 tools + Timeline attachment recording)
        let rtHub = controller.realtimeHub
        let rtTurnID = UUID()
        controller.beginRealtimeTurn(id: rtTurnID, request: "Realtime 富媒体测试")

        let r1 = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-1", name: CompatibleBrain.cameraLookToolName, arguments: #"{"camera":"客厅摄像头","question":"看看客厅","send_photo":true}"#),
            turnID: rtTurnID
        )
        #expect(r1.contains("\"photo_sent\":true"))

        let r2 = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-2", name: CompatibleBrain.sendMacScreenToolName, arguments: "{}"),
            turnID: rtTurnID
        )
        #expect(r2.contains("\"photo_sent\":true"))

        let r3 = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-3", name: CompatibleBrain.sendLibraryFileToolName, arguments: #"{"query":"装修清单.md"}"#),
            turnID: rtTurnID
        )
        #expect(r3.contains("\"file_sent\":true"))

        let r4 = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-4", name: CompatibleBrain.generateImageToolName, arguments: #"{"prompt":"小猫看星星"}"#),
            turnID: rtTurnID
        )
        #expect(r4.contains("\"photo_sent\":true"))

        let rtTurn = try #require(controller.history.turns.first(where: { $0.id == rtTurnID }))
        #expect(rtTurn.attachments.count == 4)

        // Restricted role in RealtimeHub must deny send_mac_screen & send_library_file!
        controller.activeMemberRole = .child
        let deniedScreen = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-deny-1", name: CompatibleBrain.sendMacScreenToolName, arguments: "{}"),
            turnID: rtTurnID
        )
        #expect(deniedScreen.contains("\"ok\":false"))
        let deniedFile = await rtHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-deny-2", name: CompatibleBrain.sendLibraryFileToolName, arguments: #"{"query":"装修清单.md"}"#),
            turnID: rtTurnID
        )
        #expect(deniedFile.contains("\"ok\":false"))
    }

    // MARK: - 9. HomePod Blocking play_media Fix: Delivery-Tracked Fast Success, Zero Timeout Retry & Honest 500 Failure

    @Test(.timeLimit(.minutes(1)))
    func homePodBlockingPlayMediaReturnsFastOnAudioDeliveryAndNeverRetriesTimeout() async throws {
        let speaker = HomeBinding(name: "家庭影院", entity: "media_player.living_room_cinema")
        let approved: SpeakerResolvedAnnouncement
        switch ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "家庭影院",
            utterance: "在家庭影院播报开饭啦",
            bindings: [speaker],
            quietHours: QuietHours(enabled: false)
        ) {
        case .allow(_, let token): approved = token
        default: Issue.record("Expected allow"); return
        }

        let wavData = try AnnouncementAudioProcessor.prepareAnnouncementWAV(pcm: makeSyntheticPCM24k(durationMs: 120))

        // Case A: HA pyatv blocks for 4 seconds until playback finishes, while HomePod pulls WAV in ~80ms ->
        // announce returns verified=true, backgroundInFlight=true in < 1.5s with strictly 1 HTTP call!
        let broadcaster = LANAudioBroadcaster()
        defer { broadcaster.stopAll() }
        let clip = try await broadcaster.publish(wavData: wavData, advertisedHost: "127.0.0.1", ttlSeconds: 15)

        let haCallCount = Box(0)
        let backgroundSettled = Box(false)
        let blockingHub = try HomeHub(address: "http://127.0.0.1:8123", key: "ha-token") { request in
            haCallCount.modify { $0 += 1 }
            // Simulate HomePod/pyatv pulling the hosted WAV over LAN while play_media blocks for playback duration.
            let body = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let mediaURLString = try #require(obj["media_content_id"] as? String)
            let mediaURL = try #require(URL(string: mediaURLString))
            let (fetched, resp) = try await URLSession.shared.data(from: mediaURL)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            #expect(fetched == wavData)
            // Keep HTTP response open for 2.5s to simulate pyatv blocking until playback finishes.
            try await Task.sleep(for: .milliseconds(2500))
            return (Data("[]".utf8), 200)
        }

        let start = ContinuousClock.now
        let fastResult = try await blockingHub.announce(
            approved,
            mediaURL: clip.url,
            timeoutSeconds: 30.0,
            deliveryWaiter: { await clip.waitForAudioDelivery() },
            postDeliveryGraceMs: 150,
            onBackgroundSettled: {
                backgroundSettled.set(true)
                clip.invalidate()
            }
        )
        let elapsed = start.duration(to: .now)

        #expect(fastResult.verified)
        #expect(fastResult.backgroundInFlight)
        #expect(haCallCount.get() == 1)
        #expect(elapsed < .milliseconds(1500), "Should return shortly after WAV delivery, not wait for pyatv playback end")
        #expect(clip.isActive, "Clip must remain alive while background play_media finishes")

        // Case B: HA immediately returns HTTP 500 and client NEVER fetches WAV -> honest failure!
        let failClip = try await broadcaster.publish(wavData: wavData, advertisedHost: "127.0.0.1", ttlSeconds: 15)
        let failCalls = Box(0)
        let failingHub = try HomeHub(address: "http://127.0.0.1:8123", key: "ha-token") { _ in
            failCalls.modify { $0 += 1 }
            return (Data(#"{"message":"internal error"}"#.utf8), 500)
        }
        await #expect(throws: Error.self) {
            _ = try await failingHub.announce(
                approved,
                mediaURL: failClip.url,
                timeoutSeconds: 30.0,
                deliveryWaiter: { await failClip.waitForAudioDelivery() },
                postDeliveryGraceMs: 150
            )
        }
        #expect(!failClip.hasDeliveredAudio)
        #expect(failCalls.get() == 2) // Primary with announce=true + 1 fallback without announce on HTTP 500
        failClip.invalidate()

        // Case C: HA times out (URLError.timedOut) and client NEVER fetches WAV -> ZERO retry (strictly 1 call)!
        let timeoutCalls = Box(0)
        let timeoutHub = try HomeHub(address: "http://127.0.0.1:8123", key: "ha-token") { _ in
            timeoutCalls.modify { $0 += 1 }
            throw URLError(.timedOut)
        }
        await #expect(throws: Error.self) {
            _ = try await timeoutHub.announce(approved, mediaURL: URL(string: "http://127.0.0.1:9999/clip/test.wav")!)
        }
        #expect(timeoutCalls.get() == 1, "Must NEVER retry play_media on URLError.timedOut")
    }
}
