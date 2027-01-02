import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

@Suite(.serialized)
struct CameraAndAnnounceTests {
    // MARK: - Helpers (Pure In-Memory, Zero Keychain, Zero Public Network)

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "local.homejarvis.tests.cam.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempAuditURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-cam-audit-\(name)-\(UUID().uuidString).jsonl")
    }

    /// Generates a real in-memory JPEG of arbitrary resolution (e.g. 3840x2160 4K) with zero disk I/O.
    private func makeInMemoryJPEG(width: Int, height: Int, quality: Double = 0.85) throws -> Data {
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
            throw Problem.message("failed to create CGContext")
        }
        ctx.setFillColor(CGColor(red: 0.15, green: 0.35, blue: 0.65, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.85, blue: 0.25, alpha: 1.0))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        guard let image = ctx.makeImage() else {
            throw Problem.message("failed to create CGImage")
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutable as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw Problem.message("failed to create CGImageDestination")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("failed to finalize JPEG")
        }
        return mutable as Data
    }

    /// Generates synthetic 24 kHz mono Int16 sine PCM with controlled peak amplitude.
    private func makeSyntheticPCM24k(durationMs: Int = 200, amplitude: Double = 0.25) -> Data {
        let count = max(1, (LocalAudioCodec.ttsSampleRate * durationMs) / 1000)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / Double(LocalAudioCodec.ttsSampleRate)
            let sample = Int16((sin(phase) * amplitude * 32767.0).rounded())
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func makeDate(hour: Int, minute: Int = 0) -> Date {
        var comps = DateComponents()
        comps.year = 2027
        comps.month = 1
        comps.day = 2
        comps.hour = hour
        comps.minute = minute
        return Calendar.current.date(from: comps) ?? Date()
    }

    private func chatToolResponse(name: String, arguments: String) throws -> (Data, Int) {
        let payload: [String: Any] = [
            "id": "chatcmpl-cam-test",
            "choices": [[
                "index": 0,
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [[
                        "id": "call_cam_1",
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

    // MARK: - 1. CameraGatewayEndpoint Validation, Anti-Injection & DataPolicy

    @Test func cameraGatewayEndpointValidationAndDataPolicyGates() throws {
        let loopback = try CameraGatewayEndpoint("http://127.0.0.1:1984")
        #expect(loopback.isLoopback)
        #expect(loopback.isLAN)
        #expect(DataPolicy.local.allowsCameraGateway(loopback, allowLAN: false))

        let lanIP = try CameraGatewayEndpoint("http://192.168.1.50:1984")
        #expect(!lanIP.isLoopback)
        #expect(lanIP.isLAN)
        #expect(!DataPolicy.local.allowsCameraGateway(lanIP, allowLAN: false))
        #expect(DataPolicy.local.allowsCameraGateway(lanIP, allowLAN: true))

        let mdns = try CameraGatewayEndpoint("http://homeassistant.local:1984")
        #expect(mdns.isLAN)
        #expect(DataPolicy.local.allowsCameraGateway(mdns, allowLAN: true))

        let publicHTTPS = try CameraGatewayEndpoint("https://cam.example.com")
        #expect(!publicHTTPS.isLAN)
        #expect(!DataPolicy.local.allowsCameraGateway(publicHTTPS, allowLAN: true))
        #expect(DataPolicy.hybrid.allowsCameraGateway(publicHTTPS, allowLAN: false))

        // Reject plaintext public HTTP, embedded credentials, traversal, query, full API suffixes.
        #expect(throws: Error.self) { _ = try CameraGatewayEndpoint("http://8.8.8.8:1984") }
        #expect(throws: Error.self) { _ = try CameraGatewayEndpoint("http://admin:secret@192.168.1.50:1984") }
        #expect(throws: Error.self) { _ = try CameraGatewayEndpoint("http://192.168.1.50:1984/api/frame.jpeg") }
        #expect(throws: Error.self) { _ = try CameraGatewayEndpoint("http://192.168.1.50:1984/../etc") }
        #expect(throws: Error.self) { _ = try CameraGatewayEndpoint("http://192.168.1.50:1984?src=a") }

        // Stream name anti-injection checks.
        #expect(CameraGatewayEndpoint.isValidStreamName("living_room-4k.main"))
        #expect(!CameraGatewayEndpoint.isValidStreamName("exec:sh"))
        #expect(!CameraGatewayEndpoint.isValidStreamName("living&dst=hack"))
        #expect(!CameraGatewayEndpoint.isValidStreamName("../secret"))
        #expect(!CameraGatewayEndpoint.isValidStreamName("living room"))
        #expect(throws: Error.self) { _ = try lanIP.frameJPEGURL(stream: "ffmpeg:rtsp://evil") }
    }

    // MARK: - 2. 4K -> 1280px Pure In-Memory Downsampling, 15s Timeout, 8 MB Cap & Zero Disk Writes

    @Test func cameraCaptureDownsamples4KInMemoryWith15sTimeoutAndZeroDiskWrites() async throws {
        let raw4K = try makeInMemoryJPEG(width: 3840, height: 2160, quality: 0.85)
        let seenTimeout = LockedBox<TimeInterval>(0)
        let seenURL = LockedBox<String>("")

        let client = CameraGatewayClient(transport: { request in
            seenTimeout.set(request.timeoutInterval)
            seenURL.set(request.url?.absoluteString ?? "")
            return (raw4K, 200)
        })

        let binding = CameraBinding(alias: "客厅摄像头", streamName: "xiaomi_cam4", room: "客厅")
        let decision = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "看看客厅有没有人",
            utterance: "看看客厅摄像头",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let token) = decision else {
            Issue.record("Expected owner camera look to be allowed")
            return
        }

        let tmpBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let endpoint = try CameraGatewayEndpoint("http://192.168.1.50:1984")
        let snapshot = try await client.captureSnapshot(
            token,
            endpoint: endpoint,
            policy: .local,
            allowLAN: true
        )
        let tmpAfter = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let createdImageOrCameraFiles = tmpAfter.subtracting(tmpBefore).filter { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png")
                || lower.contains("camera") || lower.contains("snapshot") || lower.contains("frame")
        }

        #expect(seenTimeout.get() == CameraGatewayClient.snapshotTimeoutSeconds)
        #expect(CameraGatewayClient.snapshotTimeoutSeconds == 15.0)
        #expect(seenURL.get() == "http://192.168.1.50:1984/api/frame.jpeg?src=xiaomi_cam4")
        #expect(snapshot.width == 1024)
        #expect(snapshot.height == 576)
        #expect(snapshot.jpegData.count <= VisionRouter.maxImageBytes)
        #expect(snapshot.sourceLabel == "go2rtc")
        #expect(createdImageOrCameraFiles.isEmpty, "Camera snapshot & downsampling must leave 0 image/snapshot files on disk")
    }

    @Test func cameraCaptureEnforces8MBStreamingHardCap() async throws {
        let oversizedClient = CameraGatewayClient(streamTransport: { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                let chunk = Data(repeating: 0xAA, count: 1024 * 1024)
                for _ in 0..<10 {
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            return (stream, 200)
        })

        let binding = CameraBinding(alias: "客厅摄像头", streamName: "cam4")
        let decision = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "看看",
            utterance: "看看客厅摄像头",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let token) = decision else {
            Issue.record("Expected allow")
            return
        }

        let endpoint = try CameraGatewayEndpoint("http://127.0.0.1:1984")
        await #expect(throws: Problem.self) {
            _ = try await oversizedClient.captureSnapshot(token, endpoint: endpoint, policy: .local, allowLAN: false)
        }
    }

    // MARK: - 3. DataPolicy.local 0-Outbound Vision Matrix & HA Privacy Switch Dual Semantics

    @Test func cameraLookRespectsDataPolicyLocalZeroOutboundAndDualPrivacySwitchSemantics() async throws {
        let smallJPEG = try makeInMemoryJPEG(width: 640, height: 360)
        let auditURL = makeTempAuditURL("vision-matrix")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)

        let cloudCalls = LockedBox(0)
        let localVLMCalls = LockedBox(0)
        let snapshotCalls = LockedBox(0)

        let router = VisionRouter(
            transport: { _ in
                localVLMCalls.modify { $0 += 1 }
                let json = #"{"choices":[{"message":{"role":"assistant","content":"客厅灯关着，沙发上没有人。"}}]}"#
                return (Data(json.utf8), 200)
            },
            cloudVisionOverride: { _, _ in
                cloudCalls.modify { $0 += 1 }
                return "云端识别：客厅整洁。"
            }
        )

        // (a) DataPolicy.local with local vision DISABLED -> 0 snapshots, 0 cloud calls!
        let camXiaomi = CameraBinding(
            alias: "客厅摄像头",
            streamName: "cam4",
            privacySwitchEntityID: "switch.xiaomi_cam4_on_p_2_1",
            privacySwitchMeansCameraOn: true
        )
        guard case .allow(let token1) = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "看看客厅",
            utterance: "看看客厅摄像头",
            bindings: [camXiaomi],
            memberRole: .owner
        ) else { Issue.record("Expected allow"); return }

        let unconfiguredResult = try await router.inspectCamera(
            token1,
            policy: .local,
            allowLAN: true,
            localSettings: LocalVisionSettings(enabled: false),
            cloudVisionEnabled: true,
            auditStore: auditStore,
            privacyStateProvider: { _ in .open },
            snapshotCapture: { _ in
                snapshotCalls.modify { $0 += 1 }
                return CameraSnapshotResult(jpegData: smallJPEG, width: 640, height: 360, sourceLabel: "go2rtc", latencyMs: 10)
            }
        )
        #expect(unconfiguredResult.warning)
        #expect(snapshotCalls.get() == 0)
        #expect(cloudCalls.get() == 0)
        #expect(localVLMCalls.get() == 0)

        // (b) Xiaomi Camera 4 dual-semantics: privacySwitchMeansCameraOn == true -> "off" means sleeping/masked -> 0 snapshots!
        #expect(camXiaomi.privacyState(forHAState: "off") == .masked)
        #expect(camXiaomi.privacyState(forHAState: "on") == .open)
        #expect(camXiaomi.privacyState(forHAState: "unavailable") == .unavailable)

        let maskedResult = try await router.inspectCamera(
            token1,
            policy: .local,
            allowLAN: true,
            localSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b-instruct"),
            auditStore: auditStore,
            privacyStateProvider: { binding in binding.privacyState(forHAState: "off") },
            snapshotCapture: { _ in
                snapshotCalls.modify { $0 += 1 }
                return CameraSnapshotResult(jpegData: smallJPEG, width: 640, height: 360, sourceLabel: "go2rtc", latencyMs: 10)
            }
        )
        #expect(maskedResult.warning)
        #expect(maskedResult.answer.contains("物理隐私遮蔽"))
        #expect(snapshotCalls.get() == 0)

        // (c) Inverted privacy switch semantics: privacySwitchMeansCameraOn == false -> "on" means masked, "off" means open.
        let camMaskSwitch = CameraBinding(
            alias: "书房摄像头",
            streamName: "study_cam",
            privacySwitchEntityID: "switch.study_privacy_mask",
            privacySwitchMeansCameraOn: false
        )
        #expect(camMaskSwitch.privacyState(forHAState: "on") == .masked)
        #expect(camMaskSwitch.privacyState(forHAState: "off") == .open)

        // (d) DataPolicy.local + local vision enabled + camera open -> captures & uses loopback VLM, 0 cloud, audit outbound == .lanCamera.
        let okResult = try await router.inspectCamera(
            token1,
            policy: .local,
            allowLAN: true,
            localSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b-instruct"),
            cloudVisionEnabled: true,
            auditStore: auditStore,
            privacyStateProvider: { binding in binding.privacyState(forHAState: "on") },
            snapshotCapture: { _ in
                snapshotCalls.modify { $0 += 1 }
                return CameraSnapshotResult(jpegData: smallJPEG, width: 640, height: 360, sourceLabel: "go2rtc", latencyMs: 15)
            }
        )
        #expect(!okResult.warning)
        #expect(okResult.outbound == .lanCamera)
        #expect(snapshotCalls.get() == 1)
        #expect(localVLMCalls.get() == 1)
        #expect(cloudCalls.get() == 0)

        // Verify audit ledger contains zero base64 / raw image leaks and classifies .lanCamera under localOnly.
        let rawAudit = try String(contentsOf: auditURL, encoding: .utf8)
        #expect(!rawAudit.contains("data:image"))
        #expect(!rawAudit.contains("base64"))
        let localEntries = await auditStore.list(filter: .localOnly)
        #expect(localEntries.contains { $0.outbound == .lanCamera && $0.summary.contains("客厅摄像头") })
    }

    // MARK: - 4. AnnouncementAudioProcessor & LANAudioBroadcaster (HEAD / GET / Range 206 / Peer IP / Token / TTL)

    @Test func announcementAudioProcessorAddsLeadTailSilenceAndNormalizesWithoutClipping() throws {
        let pcm = makeSyntheticPCM24k(durationMs: 200, amplitude: 0.25) // ~4800 samples = 9600 bytes
        let wav = try AnnouncementAudioProcessor.prepareAnnouncementWAV(pcm: pcm)
        #expect(LocalAudioCodec.startsWithRIFF(wav))
        // 0.20s lead (4800) + 0.20s speech (4800) + 0.20s trail (4800) = 14400 samples = 28800 bytes + 44 header
        #expect(wav.count == 44 + 28_800)

        let payload = wav.dropFirst(44)
        let leadSamples = 4800
        // Verify leading silence is all zero.
        let leadAllZero = payload.prefix(leadSamples * 2).allSatisfy { $0 == 0 }
        #expect(leadAllZero)
        // Verify trailing silence is all zero.
        let trailAllZero = payload.suffix(leadSamples * 2).allSatisfy { $0 == 0 }
        #expect(trailAllZero)

        // Verify peak amplitude normalized near 88% (within 80%..95%) and never clipped at 32767.
        var maxAbs: Int32 = 0
        payload.withUnsafeBytes { raw in
            for i in 0..<(payload.count / 2) {
                let s = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                maxAbs = max(maxAbs, abs(Int32(s)))
            }
        }
        let ratio = Double(maxAbs) / 32767.0
        #expect(ratio > 0.80 && ratio <= 0.92)
    }

    @Test func lanAudioBroadcasterServesHEADGETRange206EnforcesBudgetTTLAndPrivatePeerIPs() async throws {
        // Peer IP gate: allows RFC1918 LAN & loopback (including direct LAN speaker pulls), blocks public IPs!
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("127.0.0.1"))
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("::1"))
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("192.168.1.88"))
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("::ffff:192.168.1.99"))
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("10.0.0.42"))
        #expect(LANAudioBroadcaster.isAllowedLANPeerIP("172.16.5.10"))
        #expect(!LANAudioBroadcaster.isAllowedLANPeerIP("8.8.8.8"))
        #expect(!LANAudioBroadcaster.isAllowedLANPeerIP("1.1.1.1"))
        #expect(!LANAudioBroadcaster.isAllowedLANPeerIP("100.64.0.1"))

        let broadcaster = LANAudioBroadcaster()
        defer { broadcaster.stopAll() }
        let wav = try AnnouncementAudioProcessor.prepareAnnouncementWAV(pcm: makeSyntheticPCM24k(durationMs: 100))

        let clip = try await broadcaster.publish(
            wavData: wav,
            allowedPeerIPs: nil,
            advertisedHost: "127.0.0.1",
            ttlSeconds: 10.0,
            maxRequests: 6
        )
        #expect(clip.token.count == 32) // 128-bit hex token
        #expect(clip.isActive)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. HEAD request (used by pyatv / HomePod probe)
        var headReq = URLRequest(url: clip.url)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headHTTP.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == String(wav.count))
        #expect(headData.isEmpty)

        // 2. Range GET (first 100 bytes -> 206 Partial Content)
        var rangeReq1 = URLRequest(url: clip.url)
        rangeReq1.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        let (r1Data, r1Resp) = try await session.data(for: rangeReq1)
        let r1HTTP = try #require(r1Resp as? HTTPURLResponse)
        #expect(r1HTTP.statusCode == 206)
        #expect(r1HTTP.value(forHTTPHeaderField: "Content-Range") == "bytes 0-99/\(wav.count)")
        #expect(r1Data == wav.prefix(100))

        // 3. Open-ended Range GET (from byte 100 to end -> 206)
        var rangeReq2 = URLRequest(url: clip.url)
        rangeReq2.setValue("bytes=100-", forHTTPHeaderField: "Range")
        let (r2Data, r2Resp) = try await session.data(for: rangeReq2)
        let r2HTTP = try #require(r2Resp as? HTTPURLResponse)
        #expect(r2HTTP.statusCode == 206)
        #expect(r2Data == wav.dropFirst(100))

        // 4. Full GET -> 200 OK with exact WAV payload
        let (fullData, fullResp) = try await session.data(from: clip.url)
        let fullHTTP = try #require(fullResp as? HTTPURLResponse)
        #expect(fullHTTP.statusCode == 200)
        #expect(fullData == wav)

        // 5. Wrong token -> 404 Not Found (does not burn valid budget)
        let badURL = URL(string: "http://127.0.0.1:\(clip.port)/clip/deadbeef.wav")!
        let (_, badResp) = try await session.data(from: badURL)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 404)

        // 6. Unsatisfiable range -> 416 (counts as request #5)
        var badRangeReq = URLRequest(url: clip.url)
        badRangeReq.setValue("bytes=\(wav.count + 10)-", forHTTPHeaderField: "Range")
        let (_, r416Resp) = try await session.data(for: badRangeReq)
        #expect((r416Resp as? HTTPURLResponse)?.statusCode == 416)

        // 7. Request #6 succeeds, then request #7 exceeds maxRequests=6 -> 410 Gone
        let (_, sixthResp) = try await session.data(from: clip.url)
        #expect((sixthResp as? HTTPURLResponse)?.statusCode == 200)
        let (_, seventhResp) = try await session.data(from: clip.url)
        #expect((seventhResp as? HTTPURLResponse)?.statusCode == 410)

        clip.invalidate()
        #expect(!clip.isActive)

        // 8. Hard TTL auto-expiry test
        let shortClip = try await broadcaster.publish(
            wavData: wav,
            allowedPeerIPs: nil,
            advertisedHost: "127.0.0.1",
            ttlSeconds: 0.12,
            maxRequests: 6
        )
        #expect(shortClip.isActive)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!shortClip.isActive)
        #expect(broadcaster.activeSessionCount == 0)
    }

    // MARK: - 5. Speaker Announce Policy, HomePod/Multi-Platform Support, Retry Fallback & Honest Failure

    @Test func speakerAnnouncePolicyGuardrailsAndQuietHoursEscalation() {
        let speakerA = HomeBinding(name: "客厅音箱", entity: "media_player.living_room_speaker")
        let speakerB = HomeBinding(name: "卧室音箱", entity: "media_player.bedroom_speaker")
        let speakers = [speakerA, speakerB]
        let daytime = makeDate(hour: 14)
        let nighttime = makeDate(hour: 23)

        // child / guest hard denied
        for role in [FamilyRole.child, FamilyRole.guest] {
            let decision = ExecutionPolicy.evaluateSpeakerAnnounce(
                message: "开饭啦",
                targetQuery: "客厅音箱",
                utterance: "在客厅音箱播报开饭啦",
                bindings: speakers,
                now: daytime,
                memberRole: role
            )
            guard case .deny(let msg) = decision else {
                Issue.record("Restricted role \(role) must be denied speaker_announce")
                return
            }
            #expect(msg == FamilyRole.restrictedActionPrompt)
        }

        // Negation & reported speech suppressed
        let negated = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "客厅音箱",
            utterance: "先别在客厅音箱播报开饭啦",
            bindings: speakers,
            now: daytime,
            memberRole: .owner
        )
        if case .deny = negated {} else { Issue.record("Negated utterance must be denied") }

        // > 80 char message hard denied
        let tooLong = String(repeating: "测", count: 81)
        let longDecision = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: tooLong,
            targetQuery: "客厅音箱",
            utterance: "播报一下",
            bindings: speakers,
            now: daytime,
            memberRole: .owner
        )
        if case .deny(let msg) = longDecision {
            #expect(msg.contains("80"))
        } else {
            Issue.record("Messages > 80 chars must be denied")
        }

        // Unknown/hallucinated speaker denied
        let hallucinated = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "不存在的音箱",
            utterance: "播报开饭啦",
            bindings: speakers,
            now: daytime,
            memberRole: .owner
        )
        if case .deny = hallucinated {} else { Issue.record("Unknown speaker must be denied") }

        // Daytime single speaker in autonomous mode -> direct allow
        let daySingle = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "晚饭做好了",
            targetQuery: "",
            utterance: "播报晚饭做好了",
            bindings: speakers,
            defaultSpeakerEntityID: speakerA.entity,
            confirmationMode: .autonomous,
            quietHours: .default,
            now: daytime,
            memberRole: .owner
        )
        guard case .allow(.standardWrite, let resolvedDay) = daySingle else {
            Issue.record("Expected daytime single speaker to allow directly")
            return
        }
        #expect(resolvedDay.targets == [speakerA])
        #expect(!resolvedDay.isQuietHours)
        #expect(!resolvedDay.isBroadcast)

        // Quiet hours (23:00) -> requireConfirmation even in .autonomous mode!
        let nightSingle = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "早点休息",
            targetQuery: "客厅音箱",
            utterance: "在客厅音箱播报早点休息",
            bindings: speakers,
            confirmationMode: .autonomous,
            quietHours: .default,
            now: nighttime,
            memberRole: .owner
        )
        guard case .requireConfirmation(.highRiskWrite, let nightPrompt, let resolvedNight) = nightSingle else {
            Issue.record("Expected quiet hours to escalate to requireConfirmation")
            return
        }
        #expect(nightPrompt.contains("夜间静默"))
        #expect(resolvedNight.isQuietHours)

        // Whole-home broadcast (2+ speakers) -> requireConfirmation even in daytime .autonomous mode!
        let broadcast = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "大家下楼吃饭",
            targetQuery: "全屋",
            utterance: "全屋广播大家下楼吃饭",
            bindings: speakers,
            confirmationMode: .autonomous,
            quietHours: .default,
            now: daytime,
            memberRole: .owner
        )
        guard case .requireConfirmation(.highRiskWrite, let bcPrompt, let resolvedBC) = broadcast else {
            Issue.record("Expected multi-speaker broadcast to requireConfirmation")
            return
        }
        #expect(bcPrompt.contains("2 台音箱"))
        #expect(resolvedBC.isBroadcast)
        #expect(resolvedBC.targets.count == 2)
    }

    @Test func homeHubAnnounceRetriesWithoutAnnounceFlagAndReportsRealFailureHonestly() async throws {
        let speaker = HomeBinding(name: "客厅音箱", entity: "media_player.living_room_speaker")
        guard case .allow(_, let token) = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "外卖到了",
            targetQuery: "客厅音箱",
            utterance: "播报外卖到了",
            bindings: [speaker],
            now: makeDate(hour: 12),
            memberRole: .owner
        ) else { Issue.record("Expected allow"); return }

        // Case A: First call with `announce: true` returns HTTP 400 -> automatic fallback retry without `announce` succeeds!
        let bodies = LockedBox<[[String: Any]]>([])
        let hubRetry = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token") { request in
            if let data = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                bodies.modify { $0.append(obj) }
            }
            if bodies.get().count == 1 {
                return (Data(#"{"message":"extra keys not allowed @ data['announce']"}"#.utf8), 400)
            }
            return (Data("[]".utf8), 200)
        }
        let mediaURL = URL(string: "http://127.0.0.1:54321/clip/0123456789abcdef0123456789abcdef.wav")!
        let result = try await hubRetry.announce(token, mediaURL: mediaURL)
        #expect(result.verified)
        #expect(!result.usedAnnounceFlag)
        #expect(bodies.get().count == 2)
        #expect(bodies.get()[0]["announce"] as? Bool == true)
        #expect(bodies.get()[1]["announce"] == nil)

        // Case B: Persistent HTTP 500 -> throws honest error (never claims success).
        let hubFail = try HomeHub(address: "http://127.0.0.1:8123", key: "test-token") { _ in
            (Data("internal error".utf8), 500)
        }
        await #expect(throws: Problem.self) {
            _ = try await hubFail.announce(token, mediaURL: mediaURL)
        }
    }

    // MARK: - 6. KV Prefix Byte-Invariance When Unconfigured

    @Test func compatibleKVPrefixIsByteIdenticalWhenNoCamerasOrSpeakersConfigured() throws {
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let brain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local)
        let fixtures = ["客厅灯", "卧室灯"]

        let baseline = try brain.buildPrewarmRequestBody(fixtures: fixtures, persona: .default, memoryContext: "")
        let explicitEmpty = try brain.buildPrewarmRequestBody(
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            cameraAliases: [],
            speakerAliases: []
        )
        #expect(baseline == explicitEmpty)

        let baselineText = String(decoding: baseline, as: UTF8.self)
        #expect(!baselineText.contains(CompatibleBrain.cameraLookToolName))
        #expect(!baselineText.contains(CompatibleBrain.speakerAnnounceToolName))

        let withBoth = try brain.buildPrewarmRequestBody(
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            cameraAliases: ["客厅摄像头"],
            speakerAliases: ["客厅音箱"]
        )
        let withBothText = String(decoding: withBoth, as: UTF8.self)
        #expect(withBothText.contains(CompatibleBrain.cameraLookToolName))
        #expect(withBothText.contains(CompatibleBrain.speakerAnnounceToolName))
    }

    // MARK: - 7. Audit Redaction & Three-Entry Parity (Compatible / Controller / RealtimeHub) + Cooldown + AssistantConfig

    @Test @MainActor func threeEntryParityCooldownAuditRedactionAndConversationalConfig() async throws {
        let defaults = makeIsolatedDefaults()
        let auditURL = makeTempAuditURL("e2e-parity")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)
        let jpeg = try makeInMemoryJPEG(width: 1920, height: 1080)
        let pcm = makeSyntheticPCM24k(durationMs: 120)

        let haCalls = LockedBox<[String]>([])
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "secret-ha-token") { request in
            let path = request.url?.path ?? ""
            haCalls.modify { $0.append(path) }
            if path.hasSuffix("/states/switch.cam4_on_p_2_1") {
                return (Data(#"{"entity_id":"switch.cam4_on_p_2_1","state":"on"}"#.utf8), 200)
            }
            if path.hasSuffix("/services/media_player/play_media") {
                return (Data("[]".utf8), 200)
            }
            return (Data("[]".utf8), 200)
        }

        let camClient = CameraGatewayClient(transport: { _ in (jpeg, 200) })
        let visionRouter = VisionRouter(transport: { _ in
            let json = #"{"choices":[{"message":{"role":"assistant","content":"客厅茶几上放着一个快递盒。"}}]}"#
            return (Data(json.utf8), 200)
        })
        let broadcaster = LANAudioBroadcaster()
        defer { broadcaster.stopAll() }
        let limiter = SpeakerAnnouncementLimiter(cooldownSeconds: 5.0)

        let controller = Controller(
            hub: hub,
            auditLogStore: auditStore,
            visionRouter: visionRouter,
            visionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b-instruct"),
            cameraGatewayClient: camClient,
            lanAudioBroadcaster: broadcaster,
            speakerAnnouncementLimiter: limiter
        )
        let noopCompatStore = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noopSpeechStore = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        try controller.switchDataPolicy(
            .local,
            allowLAN: true,
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        controller.cameraCredentialLoader = { _ in "" }
        let clockBox = LockedBox(makeDate(hour: 14))
        controller.announcementClock = { clockBox.get() }
        controller.announcementRouteResolver = { _, _ in "127.0.0.1" }
        controller.announcementTTSOverride = { _ in pcm }

        let speaker = HomeBinding(name: "客厅音箱", entity: "media_player.living_room_speaker")
        controller.bindings = [speaker]
        controller.updateCameraGatewayAddress("http://127.0.0.1:1984", defaults: defaults)
        controller.updateCameraBindings([
            CameraBinding(
                alias: "客厅摄像头",
                streamName: "living_cam",
                room: "客厅",
                privacyZone: false,
                privacySwitchEntityID: "switch.cam4_on_p_2_1",
                privacySwitchMeansCameraOn: true
            )
        ], defaults: defaults)
        controller.updateDefaultAnnouncementSpeaker(speaker.entity, defaults: defaults)

        // (a) Compatible mode E2E: camera_look + speaker_announce
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let llmCallCount = LockedBox(0)
        let compatBrain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { request in
            llmCallCount.set(llmCallCount.get() + 1)
            let bodyText = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            if bodyText.contains("播报") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.speakerAnnounceToolName,
                    arguments: #"{"message":"开饭啦","target":"客厅音箱"}"#
                )
            }
            return try self.chatToolResponse(
                name: CompatibleBrain.cameraLookToolName,
                arguments: #"{"camera":"客厅摄像头","question":"茶几上有什么"}"#
            )
        }
        controller.configureCompatible(compatBrain)

        // Explicit camera mention takes the pre-LLM deterministic route (0 LLM calls, 1 snapshot).
        let lookFeedback = await controller.handle(.text("看看客厅摄像头茶几上有什么"))
        #expect(lookFeedback.warning != true)
        #expect((lookFeedback.answer ?? lookFeedback.message).contains("快递盒"))
        #expect(llmCallCount.get() == 0)

        let announceFeedback = await controller.handle(.text("在客厅音箱播报开饭啦"))
        #expect(announceFeedback.warning != true)
        #expect((announceFeedback.answer ?? announceFeedback.message).contains("客厅音箱"))
        #expect(llmCallCount.get() == 1)

        // (b) 5-second cooldown blocks immediate duplicate broadcast on same speaker!
        await #expect(throws: Problem.self) {
            _ = try await controller.prepareOrPerformSpeakerAnnounce(
                message: "再次播报",
                targetQuery: "客厅音箱",
                utterance: "再播报一次",
                source: .mac
            )
        }

        // Advance clock past cooldown for RealtimeHub check
        clockBox.set(makeDate(hour: 14, minute: 1))

        // (c) RealtimeHub parity: child role denied on speaker_announce & privacy-zone camera_look
        controller.activeMemberRole = .child
        let rtDeniedAnnounce = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-ann-1", name: CompatibleBrain.speakerAnnounceToolName, arguments: #"{"message":"测试","target":"客厅音箱"}"#),
            turnID: UUID()
        )
        #expect(rtDeniedAnnounce.contains(#""denied":true"#))

        // Switch back to owner -> RealtimeHub camera_look & speaker_announce succeed!
        controller.activeMemberRole = .owner
        let rtLook = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-cam-1", name: CompatibleBrain.cameraLookToolName, arguments: #"{"camera":"客厅摄像头","question":"有没有快递"}"#),
            turnID: UUID()
        )
        #expect(rtLook.contains(#""ok":true"#))
        #expect(rtLook.contains("快递盒"))

        let rtAnnounceTurnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("在客厅音箱播报快递到了", turnID: rtAnnounceTurnID)
        let rtAnnounce = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(callID: "rt-ann-2", name: CompatibleBrain.speakerAnnounceToolName, arguments: #"{"message":"快递到了","target":"客厅音箱"}"#),
            turnID: rtAnnounceTurnID
        )
        #expect(rtAnnounce.contains(#""verified":true"#))

        // (d) Conversational assistant_config: sanitized summary (no URL/IP/token) & owner privacy toggle
        let summary = await controller.buildConfigSummary().formattedSummary()
        #expect(summary.contains("摄像头 1 台"))
        #expect(summary.contains("客厅音箱"))
        #expect(!summary.contains("127.0.0.1"))
        #expect(!summary.contains("1984"))

        // Non-owner cannot toggle camera privacy zone
        controller.activeMemberRole = .member
        let deniedConfig = await controller.applyConversationalConfig("把客厅摄像头设为隐私区")
        #expect(!deniedConfig.ok)

        controller.activeMemberRole = .owner
        let okConfig = await controller.applyConversationalConfig("把客厅摄像头设为隐私区")
        #expect(okConfig.ok)
        #expect(controller.cameraBindings.first?.privacyZone == true)

        // (e) Audit redactor strips rtsp://user:pass@ and base64 image URIs completely
        let hostile = "rtsp://admin:SuperSecret123@192.168.1.99/stream data:image/jpeg;base64,/9j/4AAQSkZJRgABAQ=="
        let redacted = AuditRedactor.redact(hostile)
        #expect(!redacted.contains("SuperSecret123"))
        #expect(!redacted.contains("base64"))
        #expect(redacted.contains("[REDACTED]"))
    }

    // MARK: - 10. Bug 1 Regression: Apple TV / HomePod Discovery (entity.name == nil) & Deterministic Default Speaker Routing

    @Test @MainActor
    func appleTVSpeakerDiscoveryAndDefaultSpeakerRoutingAcrossAllThreeEntries() async throws {
        // 1. Construct HA registries matching real Apple TV / HomePod (entity.name == null, name on device / friendly_name)
        //    alongside a xiaomi_home speaker (entity.name != null) and a standalone media_player (device_id == null).
        let devicesJSON = Data("""
        {"result":[
          {"id":"dev_xiaoai","name":"XiaoAi Speaker","name_by_user":"客厅小爱音箱","area_id":"area_living","model":"l15a"},
          {"id":"dev_homepod","name":"HomePod","name_by_user":"客厅影院","area_id":"area_living","model":"AudioAccessory1,1"}
        ]}
        """.utf8)
        let entitiesJSON = Data("""
        {"result":[
          {"entity_id":"media_player.mock_xiaoai_speaker","device_id":"dev_xiaoai","name":"客厅小爱音箱","original_name":"播放控制","disabled_by":null,"platform":"xiaomi_home"},
          {"entity_id":"media_player.living_room_cinema","device_id":"dev_homepod","name":null,"original_name":null,"disabled_by":null,"platform":"apple_tv"},
          {"entity_id":"media_player.study_airplay","device_id":null,"name":null,"original_name":null,"disabled_by":null,"platform":"apple_tv"}
        ]}
        """.utf8)
        let areasJSON = Data("""
        {"result":[
          {"area_id":"area_living","name":"客厅"}
        ]}
        """.utf8)
        let statesJSON = Data("""
        [
          {"entity_id":"media_player.mock_xiaoai_speaker","state":"idle","attributes":{"friendly_name":"客厅小爱音箱"}},
          {"entity_id":"media_player.living_room_cinema","state":"idle","attributes":{"friendly_name":"客厅影院"}},
          {"entity_id":"media_player.study_airplay","state":"idle","attributes":{"friendly_name":"书房音箱"}}
        ]
        """.utf8)

        let catalog = try HomeCatalog(
            devices: devicesJSON,
            entities: entitiesJSON,
            areas: areasJSON,
            states: statesJSON
        )
        let discoveredControls = catalog.devices.flatMap(\.controls).filter(\.isMediaPlayer)
        #expect(discoveredControls.contains(where: { $0.entity == "media_player.mock_xiaoai_speaker" && $0.name == "客厅小爱音箱" }))
        #expect(discoveredControls.contains(where: { $0.entity == "media_player.living_room_cinema" && $0.name == "客厅影院" }))
        #expect(discoveredControls.contains(where: { $0.entity == "media_player.study_airplay" && $0.name == "书房音箱" }))

        // Even BEFORE the apple_tv entity appears in discovered bindings, defaultAnnouncementEntityID MUST NOT drift to xiaoai!
        let preDiscoveryDecision = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "默认音响",
            utterance: "用默认音响博宝开饭了",
            bindings: [HomeBinding(name: "客厅小爱音箱", entity: "media_player.mock_xiaoai_speaker")],
            defaultSpeakerEntityID: "media_player.living_room_cinema",
            confirmationMode: .autonomous,
            quietHours: QuietHours(enabled: false),
            now: makeDate(hour: 12, minute: 0),
            memberRole: .owner
        )
        guard case .allow(_, let preResolved) = preDiscoveryDecision else {
            Issue.record("Expected configured default entity to resolve without drifting to xiaoai")
            return
        }
        #expect(preResolved.targets.map(\.entity) == ["media_player.living_room_cinema"])

        // 2. Wire Controller with both speakers discovered and defaultAnnouncementSpeakerEntityID -> apple_tv HomePod.
        let defaults = makeIsolatedDefaults()
        let auditURL = makeTempAuditURL("bug1-homepod")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)
        let broadcaster = LANAudioBroadcaster()
        defer { broadcaster.stopAll() }
        let limiter = SpeakerAnnouncementLimiter(cooldownSeconds: 5.0)
        let pcm = makeSyntheticPCM24k(durationMs: 120)

        let announcedEntities = LockedBox<[String]>([])
        let mockHA = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "test-token",
            transport: { request in
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eid = obj["entity_id"] as? String {
                    announcedEntities.modify { $0.append(eid) }
                }
                return (Data("[]".utf8), 200)
            }
        )

        let controller = Controller(
            hub: mockHA,
            auditLogStore: auditStore,
            lanAudioBroadcaster: broadcaster,
            speakerAnnouncementLimiter: limiter
        )
        let noopCompatStore = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noopSpeechStore = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        try controller.switchDataPolicy(
            .local,
            allowLAN: true,
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        controller.catalog = catalog
        controller.discoveredHomeBindings = discoveredControls
        controller.bindings = [
            HomeBinding(name: "客厅小爱音箱", entity: "media_player.mock_xiaoai_speaker"),
            HomeBinding(name: "客厅影院", entity: "media_player.living_room_cinema")
        ]
        controller.updateDefaultAnnouncementSpeaker("media_player.living_room_cinema", defaults: defaults)
        controller.confirmationMode = .autonomous
        controller.updateAnnouncementQuietHours(QuietHours(enabled: false), defaults: defaults)
        let clockBox = LockedBox(makeDate(hour: 12, minute: 0))
        controller.announcementClock = { clockBox.get() }
        controller.announcementRouteResolver = { _, _ in "127.0.0.1" }
        controller.announcementTTSOverride = { _ in pcm }
        controller.activeMemberRole = .owner

        let lastUserMessage: @Sendable (URLRequest) -> String = { request in
            guard let body = request.httpBody,
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let msgs = obj["messages"] as? [[String: Any]] else {
                return ""
            }
            for msg in msgs.reversed() where (msg["role"] as? String) == "user" {
                if let content = msg["content"] as? String {
                    let lines = content.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    return lines.last ?? content
                }
            }
            return ""
        }

        // Entry 1: CompatibleBrain — test all 4 real-world phrases (including ASR homophone & drifted LLM target).
        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let compatBrain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { request in
            let text = lastUserMessage(request)
            if text.contains("用客厅影院") {
                return try self.chatToolResponse(
                    name: CompatibleBrain.speakerAnnounceToolName,
                    arguments: #"{"message":"开饭啦","target":"客厅影院（默认播报音箱）"}"#
                )
            }
            if text.contains("默认音箱") {
                // Even if local LLM mistakenly passes another speaker name or "默认音响", utterance overrides to default!
                return try self.chatToolResponse(
                    name: CompatibleBrain.speakerAnnounceToolName,
                    arguments: #"{"message":"开饭了","target":"客厅小爱音箱"}"#
                )
            }
            return try self.chatToolResponse(
                name: CompatibleBrain.speakerAnnounceToolName,
                arguments: #"{"message":"开饭啦","target":""}"#
            )
        }
        controller.configureCompatible(compatBrain)

        // Verify prompt annotations in BOTH CompatiblePlanning and RealtimeHub explicitly tag "客厅影院（默认播报音箱）".
        let compatBody = try compatBrain.buildPrewarmRequestBody(
            fixtures: ["客厅小爱音箱", "客厅影院"],
            persona: .default,
            memoryContext: "",
            cameraAliases: [],
            speakerAliases: controller.effectiveAnnouncementSpeakerAliases,
            defaultSpeakerAlias: controller.resolvedDefaultAnnouncementSpeakerName
        )
        let compatPrompt = String(data: compatBody, encoding: .utf8) ?? ""
        #expect(compatPrompt.contains("客厅影院（默认播报音箱）"))
        #expect(compatPrompt.contains("「嘴巴」"))
        #expect(compatPrompt.contains("不要误广播"))

        let rtInstructions = controller.realtimeHub.buildInstructions()
        let rtTools = controller.realtimeHub.buildTools()
        let rtAnnounceTool = rtTools.first(where: { $0.name == CompatibleBrain.speakerAnnounceToolName })
        #expect(rtInstructions.contains("客厅影院（默认播报音箱）"))
        #expect(rtInstructions.contains("「嘴巴」"))
        #expect(rtInstructions.contains("不要误广播"))
        #expect(rtAnnounceTool?.description.contains("客厅影院（默认播报音箱）") == true)

        for (idx, phrase) in ["用默认音箱播报开饭啦", "用默认音响博宝开饭了", "播报开饭啦", "用客厅影院播报开饭啦"].enumerated() {
            clockBox.set(makeDate(hour: 12, minute: idx + 1))
            let fb = await controller.handle(.text(phrase))
            #expect(fb.warning != true, "Phrase '\(phrase)' should succeed: \(fb.message)")
            #expect(announcedEntities.get().last == "media_player.living_room_cinema", "Phrase '\(phrase)' must hit HomePod")
        }

        // Entry 2: RealtimeHub — empty target, "默认音箱", "默认音响", and explicit "客厅影院" all hit HomePod.
        for (idx, targetArg) in ["", "默认音箱", "默认音响", "客厅影院"].enumerated() {
            clockBox.set(makeDate(hour: 13, minute: idx + 1))
            let argsJSON = #"{"message":"开饭啦","target":"\#(targetArg)"}"#
            let turnID = UUID()
            controller.realtimeHub.setTurnUserTranscriptForTesting("用默认音箱播报开饭啦", turnID: turnID)
            let out = await controller.realtimeHub.runSingleTool(
                RealtimeFunctionCall(callID: "rt-def-\(idx)", name: CompatibleBrain.speakerAnnounceToolName, arguments: argsJSON),
                turnID: turnID
            )
            #expect(out.contains(#""verified":true"#))
            #expect(announcedEntities.get().last == "media_player.living_room_cinema")
        }

        // Entry 3: Standard direct policy/controller path (no compatibleBrain) hits HomePod deterministically.
        clockBox.set(makeDate(hour: 14, minute: 0))
        let stdOutcome = try await controller.prepareOrPerformSpeakerAnnounce(
            message: "开饭啦",
            targetQuery: "默认音箱",
            utterance: "用默认音响博宝开饭了",
            source: .mac
        )
        if case .executed = stdOutcome {
            #expect(announcedEntities.get().last == "media_player.living_room_cinema")
        } else {
            Issue.record("Expected standard path to execute on default HomePod speaker")
        }
        // Confirm xiaoai was NEVER hit across all 9 calls!
        #expect(announcedEntities.get().count == 9)
        #expect(announcedEntities.get().allSatisfy { $0 == "media_player.living_room_cinema" })
    }

    // MARK: - 11. Bug 2 Regression: Natural Visual Scene Routing, Anti-Hallucination & Negation Guardrail

    @Test @MainActor
    func cameraLookNaturalRoutingAntiHallucinationAndNegationZeroCapture() async throws {
        let camBinding = CameraBinding(alias: "客厅摄像头", streamName: "living_cam", room: "客厅")

        // 1. Unit checks on intent detection & Mac screen non-collision.
        #expect(!VisionRouter.isMacScreenInspectIntent("看看客厅摄像头画面"))
        let match1 = VisionRouter.detectCameraLookIntent("你帮我看一下客厅现在是怎么样都有谁在", bindings: [camBinding])
        #expect(match1?.cameraAlias == "客厅摄像头")
        #expect(match1?.isExplicitCameraMention == false)

        let match2 = VisionRouter.detectCameraLookIntent("你看一下查几上有什么", bindings: [camBinding])
        #expect(match2?.cameraAlias == "客厅摄像头")
        #expect(match2?.isExplicitCameraMention == false)
        #expect(match2?.question.contains("茶几上") == true)

        let match3 = VisionRouter.detectCameraLookIntent("看看客厅摄像头", bindings: [camBinding])
        #expect(match3?.cameraAlias == "客厅摄像头")
        #expect(match3?.isExplicitCameraMention == true)

        #expect(VisionRouter.detectCameraLookIntent("先别看客厅摄像头", bindings: [camBinding]) == nil)
        #expect(VisionRouter.detectCameraLookIntent("不要看客厅监控", bindings: [camBinding]) == nil)
        #expect(VisionRouter.detectCameraLookIntent("客厅灯开着吗", bindings: [camBinding]) == nil)

        // 2. End-to-end Controller + mock CompatibleBrain verification.
        let defaults = makeIsolatedDefaults()
        let auditURL = makeTempAuditURL("bug2-cam")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)

        let jpeg = try makeInMemoryJPEG(width: 640, height: 360)
        let captureCount = LockedBox(0)
        let lastVisionQuestion = LockedBox("")
        let haLightQueries = LockedBox(0)
        let llmCalls = LockedBox(0)

        let camClient = CameraGatewayClient(transport: { _ in
            captureCount.set(captureCount.get() + 1)
            return (jpeg, 200)
        })
        let visionRouter = VisionRouter(transport: { request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            lastVisionQuestion.set(body)
            let json = #"{"choices":[{"message":{"role":"assistant","content":"客厅目前没有人，茶几上放着一个水杯和遥控器。"}}]}"#
            return (Data(json.utf8), 200)
        })
        let mockHA = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "test-token",
            transport: { request in
                let path = request.url?.path ?? ""
                if path.contains("/states/light.") {
                    haLightQueries.set(haLightQueries.get() + 1)
                }
                return (Data(#"{"state":"on","attributes":{}}"#.utf8), 200)
            }
        )

        let controller = Controller(
            hub: mockHA,
            auditLogStore: auditStore,
            visionRouter: visionRouter,
            visionSettings: LocalVisionSettings(enabled: true, address: "http://127.0.0.1:11434/v1", model: "qwen3-vl:4b"),
            cameraGatewayClient: camClient
        )
        let noopCompatStore = CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        let noopSpeechStore = LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        try controller.switchDataPolicy(
            .local,
            allowLAN: true,
            defaults: defaults,
            compatibleStore: noopCompatStore,
            speechStore: noopSpeechStore,
            cloudKeyLoader: { _ in nil }
        )
        controller.cameraCredentialLoader = { _ in "" }
        controller.activeMemberRole = .owner
        controller.updateCameraGatewayAddress("http://127.0.0.1:1984", defaults: defaults)
        controller.updateCameraBindings([camBinding], defaults: defaults)
        controller.bindings = [HomeBinding(name: "客厅灯", entity: "light.living_main")]

        let textChatReply: @Sendable (String) -> (Data, Int) = { content in
            let payload: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": content]
                ]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            return (data, 200)
        }

        let lastUserMessage: @Sendable (URLRequest) -> String = { request in
            guard let body = request.httpBody,
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let msgs = obj["messages"] as? [[String: Any]] else {
                return ""
            }
            for msg in msgs.reversed() where (msg["role"] as? String) == "user" {
                if let content = msg["content"] as? String {
                    let lines = content.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    return lines.last ?? content
                }
            }
            return ""
        }

        let ep = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let compatBrain = try CompatibleBrain(endpoint: ep, model: "qwen3:8b", policy: .local) { request in
            llmCalls.set(llmCalls.get() + 1)
            let body = lastUserMessage(request)
            if body.contains("都有谁在") {
                // Simulate the real Mac mini failure: 0 tool calls + fabricated visual description!
                return textChatReply("客厅灯亮着，还有人在那儿呢。")
            }
            if body.contains("茶几上有什么") {
                // Simulate the real Mac mini failure: misrouted to home_status(客厅灯)!
                return try self.chatToolResponse(
                    name: CompatibleBrain.statusToolName,
                    arguments: #"{"names":["客厅灯"]}"#
                )
            }
            if body.contains("先别看") {
                // Even if the LLM erroneously calls camera_look on a negated sentence, ExecutionPolicy blocks it.
                return try self.chatToolResponse(
                    name: CompatibleBrain.cameraLookToolName,
                    arguments: #"{"camera":"客厅摄像头","question":"看看客厅"}"#
                )
            }
            return textChatReply("好的。")
        }
        controller.configureCompatible(compatBrain)

        // Verify natural-scene camera instructions are embedded in BOTH CompatiblePlanning and RealtimeHub prompts.
        let promptPayload = try compatBrain.buildPrewarmRequestBody(
            fixtures: ["客厅灯"],
            persona: .default,
            memoryContext: "",
            cameraAliases: controller.effectiveCameraPromptLabels,
            speakerAliases: []
        )
        let promptText = String(data: promptPayload, encoding: .utf8) ?? ""
        #expect(promptText.contains("你的「眼睛」"))
        #expect(promptText.contains("即使没说「摄像头」"))
        #expect(controller.realtimeHub.buildInstructions().contains("你的「眼睛」"))
        #expect(controller.realtimeHub.buildInstructions().contains("即使没说「摄像头」"))

        // Case A: Zero-tool hallucination intercepted -> auto-recovers via camera_look!
        let fbHallucination = await controller.handle(.text("你帮我看一下客厅现在是怎么样都有谁在"))
        #expect(fbHallucination.warning != true)
        #expect(captureCount.get() == 1)
        #expect((fbHallucination.answer ?? fbHallucination.message).contains("水杯和遥控器"))
        #expect(!(fbHallucination.answer ?? fbHallucination.message).contains("还有人在那儿呢"))

        // Case B: ASR homophone "查几" normalized & mistaken home_status(客厅灯) redirected to camera_look!
        let fbMisroute = await controller.handle(.text("你看一下查几上有什么"))
        #expect(fbMisroute.warning != true)
        #expect(captureCount.get() == 2)
        #expect(haLightQueries.get() == 0)
        #expect(lastVisionQuestion.get().contains("茶几上有什么"))

        // Case C: Explicit camera mention takes pre-LLM deterministic route (0 extra LLM calls, 1 capture).
        let llmBeforeExplicit = llmCalls.get()
        let fbExplicit = await controller.handle(.text("看看客厅摄像头"))
        #expect(fbExplicit.warning != true)
        #expect(llmCalls.get() == llmBeforeExplicit)
        #expect(captureCount.get() == 3)

        // Case D: Negated utterance ("先别看客厅摄像头") -> 0 snapshots captured!
        let fbNegated = await controller.handle(.text("先别看客厅摄像头"))
        #expect(fbNegated.warning == true)
        #expect(captureCount.get() == 3)
    }

    // MARK: - 12. ASR Prompt Hint Includes Camera, Speaker & Vision/Announce Vocabulary (<= 200 chars)

    @Test @MainActor
    func asrPromptHintIncludesCameraSpeakerAndKeyTermsWithin200Chars() {
        let controller = Controller()
        controller.bindings = [
            HomeBinding(name: "客厅灯", entity: "light.living_main"),
            HomeBinding(name: "客厅影院", entity: "media_player.living_room_cinema")
        ]
        controller.cameraBindings = [
            CameraBinding(alias: "客厅摄像头", streamName: "living_cam", room: "客厅")
        ]
        let hint = LocalVoicePipeline.buildASRPromptHint(controller: controller)
        #expect(hint.count <= 200)
        #expect(hint.contains("摄像头"))
        #expect(hint.contains("茶几"))
        #expect(hint.contains("播报"))
        #expect(hint.contains("默认音箱"))
        #expect(hint.contains("客厅摄像头"))
        #expect(hint.contains("客厅影院"))
    }
}
