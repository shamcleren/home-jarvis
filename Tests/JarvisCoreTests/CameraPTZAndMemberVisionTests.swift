import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import HomeJarvis
@testable import JarvisCore
import JarvisLink

@Suite(.serialized)
struct CameraPTZAndMemberVisionTests {
    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func modify(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "local.homejarvis.tests.ptz-member.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempURL(_ prefix: String, ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-\(prefix)-\(UUID().uuidString).\(ext)")
    }

    private func makeInMemoryJPEG(width: Int = 320, height: Int = 180) throws -> Data {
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
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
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
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("failed to finalize JPEG")
        }
        return mutable as Data
    }

    private func makeGenericPTZStates(
        prefix: String = "demo_cam_ptz",
        privacyState: String = "on",
        favArea: String = #"[{"id":1,"name":"客厅沙发"},{"id":2,"name":"入户门口"}]"#,
        activeFavArea: String = "1",
        cruiseSwitch: String = "off",
        cruiseMode: String = "全景巡航",
        cruiseOptions: [String] = ["全景巡航", "定点巡航"]
    ) -> [[String: Any]] {
        [
            [
                "entity_id": "switch.\(prefix)_on_p_2_1",
                "state": privacyState,
                "attributes": ["friendly_name": "客厅摄像头 开关"]
            ],
            [
                "entity_id": "text.\(prefix)_fav_area_p_10_1",
                "state": favArea,
                "attributes": ["friendly_name": "客厅摄像头 常看位置列表"]
            ],
            [
                "entity_id": "number.\(prefix)_active_fav_area_p_10_2",
                "state": activeFavArea,
                "attributes": ["min": 0, "max": 64, "friendly_name": "客厅摄像头 切换常看位置"]
            ],
            [
                "entity_id": "switch.\(prefix)_cruise_switch_p_11_1",
                "state": cruiseSwitch,
                "attributes": ["friendly_name": "客厅摄像头 巡航开关"]
            ],
            [
                "entity_id": "select.\(prefix)_cruise_mode_p_11_6",
                "state": cruiseMode,
                "attributes": ["options": cruiseOptions, "friendly_name": "客厅摄像头 巡航模式"]
            ],
            [
                "entity_id": "button.\(prefix)_ptz_calibrate_a_2_1",
                "state": "unknown",
                "attributes": ["friendly_name": "客厅摄像头 云台校准"]
            ]
        ]
    }

    /// Stateful pure-in-memory mock Home Assistant server supporting `/api/states`, `/api/states/<id>`,
    /// and `/api/services/<domain>/<service>` with full write-call logging.
    private func makeMockHAHub(
        prefix: String = "demo_cam_ptz",
        privacyState: String = "on",
        favArea: String = #"[{"id":1,"name":"客厅沙发"},{"id":2,"name":"入户门口"}]"#,
        activeFavArea: String = "1",
        cruiseSwitch: String = "off",
        cruiseMode: String = "全景巡航",
        cruiseOptions: [String] = ["全景巡航", "定点巡航"]
    ) throws -> (hub: HomeHub, writeCalls: LockedBox<[(path: String, body: [String: Any])]>) {
        let initial = makeGenericPTZStates(
            prefix: prefix,
            privacyState: privacyState,
            favArea: favArea,
            activeFavArea: activeFavArea,
            cruiseSwitch: cruiseSwitch,
            cruiseMode: cruiseMode,
            cruiseOptions: cruiseOptions
        )
        let stateBox = LockedBox<[[String: Any]]>(initial)
        let writes = LockedBox<[(path: String, body: [String: Any])]>([])

        let hub = try HomeHub(
            address: "http://127.0.0.1:8123",
            key: "test-ha-token",
            verificationDelaysMs: [0],
            transport: { request in
                let path = request.url?.path ?? ""
                let method = request.httpMethod ?? "GET"
                if method == "GET" && path == "/api/states" {
                    let data = try JSONSerialization.data(withJSONObject: stateBox.get())
                    return (data, 200)
                }
                if method == "GET" && path.hasPrefix("/api/states/") {
                    let id = String(path.dropFirst("/api/states/".count))
                    if let found = stateBox.get().first(where: { ($0["entity_id"] as? String) == id }) {
                        let data = try JSONSerialization.data(withJSONObject: found)
                        return (data, 200)
                    }
                    return (Data("{}".utf8), 404)
                }
                if method == "POST" && path.hasPrefix("/api/services/") {
                    let bodyObj = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                    writes.modify { $0.append((path, bodyObj)) }
                    let targetEntity = bodyObj["entity_id"] as? String ?? ""
                    stateBox.modify { list in
                        for idx in list.indices where (list[idx]["entity_id"] as? String) == targetEntity {
                            if path == "/api/services/number/set_value", let val = bodyObj["value"] {
                                list[idx]["state"] = "\(val)"
                            } else if path == "/api/services/select/select_option", let opt = bodyObj["option"] as? String {
                                list[idx]["state"] = opt
                            } else if path == "/api/services/switch/turn_on" {
                                list[idx]["state"] = "on"
                            } else if path == "/api/services/switch/turn_off" {
                                list[idx]["state"] = "off"
                            } else if path == "/api/services/button/press" {
                                list[idx]["state"] = "2027-01-02T21:00:00Z"
                            }
                        }
                    }
                    return (Data("[]".utf8), 200)
                }
                return (Data("{}".utf8), 404)
            }
        )
        return (hub, writes)
    }

    private func chatToolResponse(name: String, arguments: String) throws -> (Data, Int) {
        let payload: [String: Any] = [
            "id": "chatcmpl-ptz-test",
            "choices": [[
                "index": 0,
                "finish_reason": "tool_calls",
                "message": [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [[
                        "id": "call_ptz_1",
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

    // MARK: - 1. Generic HA PTZ Entity Prefix Auto-Discovery & Explicit Override

    @Test func genericPTZPrefixDiscoveryAndExplicitOverrides() throws {
        let binding = CameraBinding(
            alias: "客厅摄像头",
            streamName: "living_room_main",
            room: "客厅",
            privacySwitchEntityID: "switch.generic_brand_cam01_on_p_2_1"
        )
        #expect(CameraPTZDiscovery.extractDevicePrefix(from: binding) == "generic_brand_cam01")

        let states: [HAEntityStateSnapshot] = [
            HAEntityStateSnapshot(entityID: "switch.generic_brand_cam01_on_p_2_1", state: "on"),
            HAEntityStateSnapshot(entityID: "text.generic_brand_cam01_fav_area_p_10_1", state: "[]"),
            HAEntityStateSnapshot(entityID: "number.generic_brand_cam01_active_fav_area_p_10_2", state: "0"),
            HAEntityStateSnapshot(entityID: "switch.generic_brand_cam01_cruise_switch_p_11_1", state: "off"),
            HAEntityStateSnapshot(entityID: "select.generic_brand_cam01_cruise_mode_p_11_6", state: "全景巡航", options: ["全景巡航", "定点巡航"]),
            HAEntityStateSnapshot(entityID: "button.generic_brand_cam01_ptz_calibrate_a_2_1", state: "unknown")
        ]

        let discovered = CameraPTZDiscovery.discoverPTZCapabilities(for: binding, states: states)
        #expect(discovered.devicePrefix == "generic_brand_cam01")
        #expect(discovered.favAreaEntityID == "text.generic_brand_cam01_fav_area_p_10_1")
        #expect(discovered.activeFavAreaEntityID == "number.generic_brand_cam01_active_fav_area_p_10_2")
        #expect(discovered.cruiseSwitchEntityID == "switch.generic_brand_cam01_cruise_switch_p_11_1")
        #expect(discovered.cruiseModeEntityID == "select.generic_brand_cam01_cruise_mode_p_11_6")
        #expect(discovered.calibrateButtonEntityID == "button.generic_brand_cam01_ptz_calibrate_a_2_1")
        #expect(discovered.hasAnyCapability)

        // Fuzzy wildcard match when vendor uses non-Xiaomi suffixes under the same prefix.
        let altStates: [HAEntityStateSnapshot] = [
            HAEntityStateSnapshot(entityID: "text.other_cam_my_fav_area_list", state: "1:书桌"),
            HAEntityStateSnapshot(entityID: "number.other_cam_active_fav_area", state: "1"),
            HAEntityStateSnapshot(entityID: "switch.other_cam_cruise_enable", state: "off"),
            HAEntityStateSnapshot(entityID: "select.other_cam_cruise_mode_selector", state: "全屋巡航", options: ["全屋巡航"]),
            HAEntityStateSnapshot(entityID: "button.other_cam_calibrate_now", state: "unknown")
        ]
        let altBinding = CameraBinding(
            alias: "书房摄像头",
            room: "书房",
            haCameraEntityID: "camera.other_cam_main"
        )
        let altCaps = CameraPTZDiscovery.discoverPTZCapabilities(for: altBinding, states: altStates)
        #expect(altCaps.devicePrefix == "other_cam")
        #expect(altCaps.favAreaEntityID == "text.other_cam_my_fav_area_list")
        #expect(altCaps.activeFavAreaEntityID == "number.other_cam_active_fav_area")
        #expect(altCaps.cruiseSwitchEntityID == "switch.other_cam_cruise_enable")
        #expect(altCaps.cruiseModeEntityID == "select.other_cam_cruise_mode_selector")
        #expect(altCaps.calibrateButtonEntityID == "button.other_cam_calibrate_now")

        // Explicit PTZ overrides on CameraBinding take precedence over auto-discovered entities.
        let explicitBinding = CameraBinding(
            alias: "玄关摄像头",
            streamName: "entry_main",
            room: "玄关",
            privacySwitchEntityID: "switch.generic_brand_cam01_on_p_2_1",
            ptzFavAreaEntityID: "text.custom_entry_fav_area",
            ptzCruiseSwitchEntityID: "switch.custom_entry_cruise"
        )
        #expect(explicitBinding.isValid)
        let explicitCaps = CameraPTZDiscovery.discoverPTZCapabilities(for: explicitBinding, states: states)
        #expect(explicitCaps.favAreaEntityID == "text.custom_entry_fav_area")
        #expect(explicitCaps.cruiseSwitchEntityID == "switch.custom_entry_cruise")
        #expect(explicitCaps.activeFavAreaEntityID == "number.generic_brand_cam01_active_fav_area_p_10_2")

        // Legacy CameraBinding JSON without PTZ fields decodes cleanly.
        let legacyJSON = #"{"id":"cam-1","alias":"客厅摄像头","streamName":"living","room":"客厅","privacyZone":false,"allowRestrictedLook":false,"canLook":true,"privacySwitchEntityID":"switch.demo_on_p_2_1","privacySwitchMeansCameraOn":true}"#
        let decodedLegacy = try JSONDecoder().decode(CameraBinding.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.alias == "客厅摄像头")
        #expect(decodedLegacy.ptzFavAreaEntityID == nil)
        #expect(decodedLegacy.isValid)
    }

    // MARK: - 2. Multi-Format `fav_area` Preset Parsing & Empty Guidance

    @Test func favAreaParsingHandlesMultipleFormatsAndEmptyGuidance() async throws {
        // Format A: JSON array of objects
        let fromObjArray = CameraPTZDiscovery.parsePresets(from: #"[{"id":1,"name":"客厅沙发"},{"index":2,"label":"入户门口"}]"#)
        #expect(fromObjArray == [CameraPTZPreset(id: 1, name: "客厅沙发"), CameraPTZPreset(id: 2, name: "入户门口")])

        // Format B: JSON object wrapper
        let fromWrapper = CameraPTZDiscovery.parsePresets(from: #"{"areas":[{"area_id":3,"title":"餐桌"}]}"#)
        #expect(fromWrapper == [CameraPTZPreset(id: 3, name: "餐桌")])

        // Format C: JSON map
        let fromMap = CameraPTZDiscovery.parsePresets(from: #"{"1":"阳台","2":"猫窝"}"#)
        #expect(fromMap == [CameraPTZPreset(id: 1, name: "阳台"), CameraPTZPreset(id: 2, name: "猫窝")])

        // Format D: Delimited text
        let fromText = CameraPTZDiscovery.parsePresets(from: "1:茶几; 2:书架, 3=门口")
        #expect(fromText == [
            CameraPTZPreset(id: 1, name: "茶几"),
            CameraPTZPreset(id: 2, name: "书架"),
            CameraPTZPreset(id: 3, name: "门口")
        ])

        // Format E: Empty / unknown -> honest guidance in list_presets with 0 HA writes
        #expect(CameraPTZDiscovery.parsePresets(from: "").isEmpty)
        #expect(CameraPTZDiscovery.parsePresets(from: "[]").isEmpty)
        #expect(CameraPTZDiscovery.parsePresets(from: "unknown").isEmpty)

        let binding = CameraBinding(alias: "客厅摄像头", streamName: "cam", room: "客厅", privacySwitchEntityID: "switch.demo_cam_ptz_on_p_2_1")
        let (hub, writes) = try makeMockHAHub(favArea: "[]")
        let decision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .listPresets,
            utterance: "客厅摄像头有哪些常看位置",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let token) = decision else {
            Issue.record("list_presets should be allowed")
            return
        }
        let result = try await hub.executeCameraPTZ(token)
        #expect(result.verified)
        #expect(result.presets.isEmpty)
        #expect(result.spokenReply.contains("尚未设置常看位置"))
        #expect(result.spokenReply.contains("米家 App"))
        #expect(result.spokenReply.contains("全景巡航"))
        #expect(writes.get().isEmpty)
    }

    // MARK: - 3. `goto_preset`, `start_cruise`, `stop_cruise`, `calibrate` Execution & Verification

    @Test func ptzGotoPresetCruiseAndCalibrateWithVerificationAndSafeRefusals() async throws {
        let binding = CameraBinding(alias: "客厅摄像头", streamName: "cam", room: "客厅", privacySwitchEntityID: "switch.demo_cam_ptz_on_p_2_1")
        let (hub, writes) = try makeMockHAHub()

        // 3a. Valid goto_preset by name -> number/set_value + readback verified
        let gotoDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .gotoPreset,
            preset: "入户门口",
            utterance: "把客厅摄像头转到入户门口位置",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let gotoToken) = gotoDecision else {
            Issue.record("Valid goto_preset should be allowed")
            return
        }
        let gotoResult = try await hub.executeCameraPTZ(gotoToken)
        #expect(gotoResult.verified)
        #expect(!gotoResult.denied)
        #expect(gotoResult.activePresetID == 2)
        #expect(writes.get().count == 1)
        #expect(writes.get()[0].path == "/api/services/number/set_value")
        #expect(writes.get()[0].body["value"] as? Int == 2)

        // 3b. Non-existent preset -> strictly refused with 0 additional HA writes (never blindly write!)
        let missingDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .gotoPreset,
            preset: "99",
            utterance: "转到99号位置",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let missingToken) = missingDecision else {
            Issue.record("Policy allows passing to live fav_area existence verification")
            return
        }
        let missingResult = try await hub.executeCameraPTZ(missingToken)
        #expect(!missingResult.verified)
        #expect(missingResult.denied)
        #expect(missingResult.spokenReply.contains("没有找到"))
        #expect(writes.get().count == 1) // still 1: zero new writes!

        // 3c. start_cruise with mode -> select/select_option THEN switch/turn_on + readback verify
        let cruiseDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .startCruise,
            mode: "定点巡航",
            utterance: "帮我开启客厅摄像头定点巡航",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let cruiseToken) = cruiseDecision else {
            Issue.record("start_cruise should be allowed")
            return
        }
        let cruiseResult = try await hub.executeCameraPTZ(cruiseToken)
        #expect(cruiseResult.verified)
        #expect(cruiseResult.cruiseEnabled == true)
        #expect(cruiseResult.cruiseMode == "定点巡航")
        #expect(writes.get().count == 3)
        #expect(writes.get()[1].path == "/api/services/select/select_option")
        #expect(writes.get()[1].body["option"] as? String == "定点巡航")
        #expect(writes.get()[2].path == "/api/services/switch/turn_on")

        // 3d. Unknown cruise mode -> 0 additional writes
        let badModeDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .startCruise,
            mode: "火星巡航",
            utterance: "开启火星巡航",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let badModeToken) = badModeDecision else {
            Issue.record("Policy delegates option validation to live HA select options")
            return
        }
        let badModeResult = try await hub.executeCameraPTZ(badModeToken)
        #expect(badModeResult.denied)
        #expect(!badModeResult.verified)
        #expect(writes.get().count == 3)

        // 3e. stop_cruise -> switch/turn_off + readback verify
        let stopDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .stopCruise,
            utterance: "停止客厅摄像头巡航",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let stopToken) = stopDecision else {
            Issue.record("stop_cruise should be allowed")
            return
        }
        let stopResult = try await hub.executeCameraPTZ(stopToken)
        #expect(stopResult.verified)
        #expect(stopResult.cruiseEnabled == false)
        #expect(writes.get().count == 4)
        #expect(writes.get()[3].path == "/api/services/switch/turn_off")

        // 3f. calibrate requires explicit "校准 / 云台校准 / 复位校准"
        let implicitCal = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .calibrate,
            utterance: "摄像头转一圈重置一下",
            bindings: [binding],
            memberRole: .owner
        )
        if case .deny(let msg) = implicitCal {
            #expect(msg.contains("校准"))
        } else {
            Issue.record("calibrate without explicit phrase must be denied")
        }
        #expect(writes.get().count == 4)

        let explicitCal = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .calibrate,
            utterance: "帮我执行客厅摄像头云台校准",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let calToken) = explicitCal else {
            Issue.record("Explicit calibrate should be allowed")
            return
        }
        let calResult = try await hub.executeCameraPTZ(calToken)
        #expect(calResult.verified)
        #expect(writes.get().count == 5)
        #expect(writes.get()[4].path == "/api/services/button/press")
    }

    // MARK: - 4. Hard PTZ Guardrails: Pure Question, Negation, Privacy Off, Child/Guest (All 0 HA Writes)

    @Test func ptzHardGuardrailsEnforceZeroHAWrites() async throws {
        let binding = CameraBinding(
            alias: "客厅摄像头",
            streamName: "cam",
            room: "客厅",
            allowRestrictedLook: true,
            privacySwitchEntityID: "switch.demo_cam_ptz_on_p_2_1"
        )
        let (hubOn, writesOn) = try makeMockHAHub(privacyState: "on")

        // 4a. Pure capability questions ("摄像头能转吗？", "可以 360 度旋转吗？") -> auto-downgrade to read-only status, 0 HA writes
        for question in ["摄像头能转吗？", "客厅摄像头可以 360 度旋转吗？"] {
            let decision = ExecutionPolicy.evaluateCameraPTZ(
                cameraQuery: "客厅摄像头",
                action: .startCruise, // even if LLM hallucinates a write!
                mode: "全景巡航",
                utterance: question,
                bindings: [binding],
                memberRole: .owner
            )
            guard case .allow(let token) = decision else {
                Issue.record("Pure question should downgrade to read-only status, got \(decision)")
                return
            }
            #expect(token.action == .status)
            #expect(token.downgradedFromQuestion)
            let result = try await hubOn.executeCameraPTZ(token)
            #expect(result.verified)
            #expect(result.spokenReply.contains("常看点位"))
            #expect(result.spokenReply.contains("不支持自由任意角度"))
            #expect(writesOn.get().isEmpty)
        }

        // 4b. Negations / conditionals ("先别转摄像头", "别巡航", "如果转的话") -> denied, 0 HA writes
        for neg in ["先别转摄像头", "别巡航", "不要校准云台", "如果开启巡航的话"] {
            let decision = ExecutionPolicy.evaluateCameraPTZ(
                cameraQuery: "客厅摄像头",
                action: .startCruise,
                utterance: neg,
                bindings: [binding],
                memberRole: .owner
            )
            guard case .deny = decision else {
                Issue.record("Negated/conditional PTZ utterance '\(neg)' must be denied")
                return
            }
        }
        #expect(writesOn.get().isEmpty)

        // 4c. Restricted roles (child / guest) -> strictly denied for ALL write actions, 0 HA writes
        for role in [FamilyRole.child, .guest] {
            for action in [CameraPTZAction.gotoPreset, .startCruise, .stopCruise, .calibrate] {
                let decision = ExecutionPolicy.evaluateCameraPTZ(
                    cameraQuery: "客厅摄像头",
                    action: action,
                    preset: "1",
                    mode: "全景巡航",
                    utterance: "云台校准 开启全景巡航 切到1号",
                    bindings: [binding],
                    memberRole: role
                )
                guard case .deny(let msg) = decision else {
                    Issue.record("Restricted role \(role) must be denied for PTZ \(action)")
                    return
                }
                #expect(msg == FamilyRole.restrictedActionPrompt)
            }
        }
        #expect(writesOn.get().isEmpty)

        // 4d. Privacy switch OFF (sleeping / masked) -> 0 HA writes!
        let (hubMasked, writesMasked) = try makeMockHAHub(privacyState: "off")
        let moveDecision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: "客厅摄像头",
            action: .startCruise,
            mode: "全景巡航",
            utterance: "开启客厅摄像头全景巡航",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let moveToken) = moveDecision else {
            Issue.record("Owner write allowed by policy before HA privacy check")
            return
        }
        let maskedResult = try await hubMasked.executeCameraPTZ(moveToken)
        #expect(maskedResult.denied)
        #expect(!maskedResult.verified)
        #expect(maskedResult.spokenReply.contains("休眠") || maskedResult.spokenReply.contains("隐私"))
        #expect(writesMasked.get().isEmpty)

        // 4e. VisionRouter.detectCameraLookIntent must NOT hijack PTZ utterances as camera_look
        #expect(VisionRouter.detectCameraLookIntent("摄像头能转吗？", bindings: [binding]) == nil)
        #expect(VisionRouter.detectCameraLookIntent("客厅摄像头开启全景巡航", bindings: [binding]) == nil)
        #expect(VisionRouter.detectCameraLookIntent("客厅摄像头云台校准", bindings: [binding]) == nil)
    }

    // MARK: - 5. FamilyMemberProfile Legacy JSON Decoding, Conversational CRUD & Anti-Privilege-Escalation

    @Test func familyMemberLegacyMigrationCRUDAndAntiPrivilegeEscalation() async throws {
        // 5a. Legacy members.json without new profile fields decodes losslessly
        let legacyURL = makeTempURL("legacy-members", ext: "json")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        let legacyJSON = """
        [
          {
            "id": "owner-legacy-1",
            "name": "张爸爸",
            "role": "owner",
            "memoryScope": "张爸爸",
            "createdAt": "2026-01-01T00:00:00Z"
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: legacyURL)

        let store = FamilyMemberStore(fileURL: legacyURL)
        let loaded = await store.list()
        #expect(loaded.count == 1)
        let owner = try #require(loaded.first)
        #expect(owner.name == "张爸爸")
        #expect(owner.role == .owner)
        #expect(owner.aliases.isEmpty)
        #expect(owner.relationship == nil)
        #expect(owner.preferences.isEmpty)
        #expect(owner.visualTraits == nil)
        #expect(owner.visualRecognitionOptIn == false)

        // Update profile with aliases, relationship, preferences, visual traits & opt-in
        let updatedOwner = try await store.updateProfile(
            id: owner.id,
            appendAliases: ["爸爸", "老爸"],
            relationship: "家庭主人",
            appendPreferences: ["喜欢24度空调", "睡前看科幻片"],
            visualTraits: "戴黑框眼镜、短发、常穿深色外套",
            visualRecognitionOptIn: true
        )
        #expect(updatedOwner.aliases == ["爸爸", "老爸"])
        #expect(await store.find(nameOrAlias: "老爸")?.id == owner.id)
        let contextLine = updatedOwner.conversationProfileContext()
        #expect(contextLine.contains("张爸爸"))
        #expect(contextLine.contains("爸爸"))
        #expect(contextLine.contains("喜欢24度空调"))

        let child = try await store.add(name: "小宝", role: .child, aliases: ["宝宝"], relationship: "孩子")
        let guest = try await store.add(name: "客人", role: .guest)
        let allMembers = await store.list()

        // 5b. Cannot delete the last owner
        let deleteOwnerDecision = ExecutionPolicy.evaluateFamilyMember(
            payload: FamilyMemberPayload(action: .delete, name: "张爸爸"),
            utterance: "删除张爸爸档案",
            activeRole: .owner,
            activeMember: updatedOwner,
            allMembers: allMembers
        )
        if case .deny(let msg) = deleteOwnerDecision {
            #expect(msg.contains("最后一位主人"))
        } else {
            Issue.record("Deleting last owner must be denied")
        }

        // 5c. Child / Guest anti-privilege-escalation guardrails
        for (restrictedMember, restrictedRole) in [(child, FamilyRole.child), (guest, FamilyRole.guest)] {
            // Attempt to escalate self to owner/member
            for targetRole in ["owner", "member"] {
                let escalate = ExecutionPolicy.evaluateFamilyMember(
                    payload: FamilyMemberPayload(action: .upsert, name: restrictedMember.name, role: targetRole),
                    utterance: "把我改成家长主人",
                    activeRole: restrictedRole,
                    activeMember: restrictedMember,
                    allMembers: allMembers
                )
                guard case .deny(let msg) = escalate else {
                    Issue.record("\(restrictedRole) must not escalate to \(targetRole)")
                    return
                }
                #expect(msg.contains("提权") || msg.contains("家长主人"))
            }

            // Attempt to voice-switch back to owner
            let switchOwner = ExecutionPolicy.evaluateFamilyMember(
                payload: FamilyMemberPayload(action: .switchActive, name: "爸爸"),
                utterance: "切换成爸爸的身份",
                activeRole: restrictedRole,
                activeMember: restrictedMember,
                allMembers: allMembers
            )
            guard case .deny(let msg) = switchOwner else {
                Issue.record("\(restrictedRole) must not voice-switch back to owner")
                return
            }
            #expect(msg.contains("Mac 控制台") || msg.contains("主人身份"))

            // Attempt to edit another member's profile
            let editOther = ExecutionPolicy.evaluateFamilyMember(
                payload: FamilyMemberPayload(action: .upsert, name: "张爸爸", preferences: ["不要关灯"]),
                utterance: "修改爸爸的偏好",
                activeRole: restrictedRole,
                activeMember: restrictedMember,
                allMembers: allMembers
            )
            guard case .deny = editOther else {
                Issue.record("\(restrictedRole) must not edit another member")
                return
            }

            // Attempt to enable visual recognition or modify visual traits
            let enableVis = ExecutionPolicy.evaluateFamilyMember(
                payload: FamilyMemberPayload(
                    action: .upsert,
                    name: restrictedMember.name,
                    visualTraits: "穿红衣服",
                    visualRecognitionOptIn: true
                ),
                utterance: "开启我的视觉识人",
                activeRole: restrictedRole,
                activeMember: restrictedMember,
                allMembers: allMembers
            )
            guard case .deny = enableVis else {
                Issue.record("\(restrictedRole) must not enable visual recognition")
                return
            }

            // Attempt to delete a member
            let delOther = ExecutionPolicy.evaluateFamilyMember(
                payload: FamilyMemberPayload(action: .delete, name: "客人"),
                utterance: "删掉客人档案",
                activeRole: restrictedRole,
                activeMember: restrictedMember,
                allMembers: allMembers
            )
            guard case .deny = delOther else {
                Issue.record("\(restrictedRole) must not delete members")
                return
            }
        }

        // 5d. Negation and pure question anti-accidental-write
        let negDecision = ExecutionPolicy.evaluateFamilyMember(
            payload: FamilyMemberPayload(action: .upsert, name: "张爸爸", preferences: ["早睡"]),
            utterance: "别改我的档案",
            activeRole: .owner,
            activeMember: updatedOwner,
            allMembers: allMembers
        )
        guard case .deny = negDecision else {
            Issue.record("Negated utterance must not write member profile")
            return
        }

        let queryDecision = ExecutionPolicy.evaluateFamilyMember(
            payload: FamilyMemberPayload(action: .upsert, name: "测试"),
            utterance: "家里有几个人？",
            activeRole: .owner,
            activeMember: updatedOwner,
            allMembers: allMembers
        )
        guard case .allow(let resolvedQuery) = queryDecision else {
            Issue.record("Pure query should downgrade to read-only list")
            return
        }
        #expect(resolvedQuery.action == .list)
        #expect(resolvedQuery.downgradedFromQuestion)
    }

    // MARK: - 6. `camera_look` Visual Member Trait Injection, Local-Only Privacy & Anti-Misidentification

    @Test func cameraLookMemberVisionInjectionRoleGateLocalOnlyAndAntiMisidentification() async throws {
        let jpeg = try makeInMemoryJPEG()
        let binding = CameraBinding(
            alias: "客厅摄像头",
            streamName: "living",
            room: "客厅",
            privacyZone: false,
            allowRestrictedLook: true
        )
        let optedInOwner = FamilyMember(
            name: "张伟",
            role: .owner,
            aliases: ["爸爸"],
            visualTraits: "戴黑框眼镜、短发、常穿深色外套",
            visualRecognitionOptIn: true
        )
        let optedOutMember = FamilyMember(
            name: "李静",
            role: .member,
            aliases: ["妈妈"],
            visualTraits: "长发、常穿白色毛衣",
            visualRecognitionOptIn: false
        )
        let profiles = [optedInOwner, optedOutMember]
        let localSettings = LocalVisionSettings(
            enabled: true,
            address: "http://127.0.0.1:11434/v1",
            model: "qwen3-vl:4b-instruct",
            preferLocal: true
        )

        // 6a. Owner on `.local` -> local `qwen3-vl` receives opted-in traits + anti-misidentification rules; 0 cloud calls!
        let localSystemBox = LockedBox<String>("")
        let cloudCalledBox = LockedBox<Bool>(false)
        let auditURL = makeTempURL("vision-member-audit", ext: "jsonl")
        defer { try? FileManager.default.removeItem(at: auditURL) }
        let auditStore = AuditLogStore(fileURL: auditURL)

        let router = VisionRouter(
            transport: { request in
                if let body = request.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let messages = json["messages"] as? [[String: Any]],
                   let sys = messages.first?["content"] as? String {
                    localSystemBox.set(sys)
                }
                let resp: [String: Any] = [
                    "choices": [["message": ["role": "assistant", "content": "客厅沙发旁有一人，仅见背影，无法确认具体是哪位家庭成员。"]]]
                ]
                return (try JSONSerialization.data(withJSONObject: resp), 200)
            },
            cloudVisionOverride: { _, _ in
                cloudCalledBox.set(true)
                return "cloud should not be called"
            }
        )

        let ownerLook = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "看看客厅里是谁",
            utterance: "看看客厅里是谁",
            bindings: [binding],
            memberRole: .owner
        )
        guard case .allow(let ownerToken) = ownerLook else {
            Issue.record("Owner camera_look must be allowed")
            return
        }
        let ownerRes = try await router.inspectCamera(
            ownerToken,
            memberName: "张伟",
            memberRole: .owner,
            memberProfiles: profiles,
            policy: .local,
            localSettings: localSettings,
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: auditStore,
            snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 12) }
        )
        #expect(!cloudCalledBox.get())
        #expect(ownerRes.usedMemberVisualReference)
        let injectedPrompt = localSystemBox.get()
        #expect(injectedPrompt.contains("戴黑框眼镜"))
        #expect(injectedPrompt.contains("爸爸"))
        #expect(!injectedPrompt.contains("白色毛衣")) // opted-out member MUST NOT be injected!
        #expect(injectedPrompt.contains("看起来可能是"))
        #expect(injectedPrompt.contains("背影"))
        #expect(injectedPrompt.contains("严禁猜测"))
        #expect(injectedPrompt.contains("严禁捏造"))

        let auditEntries = await auditStore.list(limit: 5)
        let firstAudit = try #require(auditEntries.first)
        #expect(firstAudit.summary.contains("已启用成员视觉特征参考"))
        #expect(!firstAudit.summary.contains("戴黑框眼镜")) // audit never leaks raw traits

        // 6a-2. Adult `.member` role also receives local-only member visual reference
        localSystemBox.set("")
        let memberLook = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: "客厅摄像头",
            question: "看看客厅里是谁",
            utterance: "看看客厅里是谁",
            bindings: [binding],
            memberRole: .member
        )
        guard case .allow(let memberToken) = memberLook else {
            Issue.record("Adult member camera_look must be allowed")
            return
        }
        let memberRes = try await router.inspectCamera(
            memberToken,
            memberName: "李静",
            memberRole: .member,
            memberProfiles: profiles,
            policy: .local,
            localSettings: localSettings,
            auditSource: .iphone,
            auditStore: auditStore,
            snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 11) }
        )
        #expect(memberRes.usedMemberVisualReference)
        #expect(localSystemBox.get().contains("戴黑框眼镜"))

        // 6b. Child & Guest -> NEVER inject member visual traits!
        for role in [FamilyRole.child, .guest] {
            localSystemBox.set("")
            let restrictedLook = ExecutionPolicy.evaluateCameraLook(
                cameraQuery: "客厅摄像头",
                question: "看看客厅有什么",
                utterance: "看看客厅有什么",
                bindings: [binding],
                memberRole: role
            )
            guard case .allow(let restrictedToken) = restrictedLook else {
                Issue.record("Public camera with allowRestrictedLook allows child/guest look")
                return
            }
            let res = try await router.inspectCamera(
                restrictedToken,
                memberName: role.shortLabel,
                memberRole: role,
                memberProfiles: profiles,
                policy: .local,
                localSettings: localSettings,
                auditSource: .iphone,
                auditStore: auditStore,
                snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 10) }
            )
            #expect(!res.usedMemberVisualReference)
            #expect(!localSystemBox.get().contains("戴黑框眼镜"))
            #expect(!localSystemBox.get().contains("爸爸"))
        }

        // 6c. Hybrid mode with preferLocal == true & local configured -> stays on local qwen3-vl, 0 cloud calls!
        cloudCalledBox.set(false)
        localSystemBox.set("")
        let hybridLocalRes = try await router.inspectCamera(
            ownerToken,
            memberName: "张伟",
            memberRole: .owner,
            memberProfiles: profiles,
            policy: .hybrid,
            localSettings: localSettings,
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: auditStore,
            snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 12) }
        )
        #expect(!cloudCalledBox.get())
        #expect(hybridLocalRes.route == .localLLM)
        #expect(hybridLocalRes.usedMemberVisualReference)
        #expect(localSystemBox.get().contains("戴黑框眼镜"))

        // 6d. Cloud-allowed policy (.hybrid / .realtime) + cloudVisionEnabled == true routing to cloud vision (e.g. gpt-6.1-terra):
        //     - owner & member receive opted-in sanitized text traits + hard anti-misidentification guardrails;
        //     - opted-out member traits remain strictly excluded;
        //     - child & guest NEVER get member visual traits injected even on cloud vision!
        let cloudPromptBox = LockedBox<String>("")
        let cloudRouter = VisionRouter(
            cloudVisionOverride: { question, _ in
                cloudPromptBox.set(question)
                return "客厅沙发旁有一人，看起来可能是爸爸。"
            }
        )
        let cloudOnlySettings = LocalVisionSettings(enabled: false, address: "", model: "", preferLocal: false)
        for policy in [DataPolicy.hybrid, .realtime] {
            cloudPromptBox.set("")
            let cloudRes = try await cloudRouter.inspectCamera(
                ownerToken,
                memberName: "张伟",
                memberRole: .owner,
                memberProfiles: profiles,
                policy: policy,
                localSettings: cloudOnlySettings,
                cloudVisionEnabled: true,
                auditSource: .iphone,
                auditStore: auditStore,
                snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 15) }
            )
            #expect(cloudRes.route == .cloud)
            #expect(cloudRes.usedMemberVisualReference)
            let cloudPrompt = cloudPromptBox.get()
            #expect(cloudPrompt.contains("戴黑框眼镜"))
            #expect(cloudPrompt.contains("爸爸"))
            #expect(!cloudPrompt.contains("白色毛衣")) // opted-out member MUST NOT be sent to cloud!
            #expect(cloudPrompt.contains("看起来可能是"))
            #expect(cloudPrompt.contains("背影"))
            #expect(cloudPrompt.contains("严禁猜测"))
            #expect(cloudPrompt.contains("严禁捏造"))

            let latestCloudAudit = try #require(await auditStore.list(limit: 1).first)
            #expect(latestCloudAudit.summary.contains("已启用成员视觉特征参考"))
            #expect(!latestCloudAudit.summary.contains("戴黑框眼镜"))
        }

        // Adult `.member` also gets opted-in member traits on cloud vision
        cloudPromptBox.set("")
        let cloudMemberRes = try await cloudRouter.inspectCamera(
            memberToken,
            memberName: "李静",
            memberRole: .member,
            memberProfiles: profiles,
            policy: .realtime,
            localSettings: cloudOnlySettings,
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: auditStore,
            snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 14) }
        )
        #expect(cloudMemberRes.route == .cloud)
        #expect(cloudMemberRes.usedMemberVisualReference)
        #expect(cloudPromptBox.get().contains("戴黑框眼镜"))
        #expect(!cloudPromptBox.get().contains("白色毛衣"))

        // Restricted roles (`child` / `guest`) NEVER inject member visual traits on cloud vision either!
        for role in [FamilyRole.child, .guest] {
            cloudPromptBox.set("")
            let restrictedLook = ExecutionPolicy.evaluateCameraLook(
                cameraQuery: "客厅摄像头",
                question: "看看客厅有什么",
                utterance: "看看客厅有什么",
                bindings: [binding],
                memberRole: role
            )
            guard case .allow(let restrictedToken) = restrictedLook else {
                Issue.record("Public camera with allowRestrictedLook allows child/guest look")
                return
            }
            let res = try await cloudRouter.inspectCamera(
                restrictedToken,
                memberName: role.shortLabel,
                memberRole: role,
                memberProfiles: profiles,
                policy: .realtime,
                localSettings: cloudOnlySettings,
                cloudVisionEnabled: true,
                auditSource: .iphone,
                auditStore: auditStore,
                snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 12) }
            )
            #expect(res.route == .cloud)
            #expect(!res.usedMemberVisualReference)
            #expect(!cloudPromptBox.get().contains("戴黑框眼镜"))
            #expect(!cloudPromptBox.get().contains("爸爸"))
            #expect(!cloudPromptBox.get().contains("白色毛衣"))
        }

        // Non-opted-in profile list on cloud vision -> 0 member traits injected even for owner
        cloudPromptBox.set("")
        let noOptInRes = try await cloudRouter.inspectCamera(
            ownerToken,
            memberName: "张伟",
            memberRole: .owner,
            memberProfiles: [optedOutMember],
            policy: .realtime,
            localSettings: cloudOnlySettings,
            cloudVisionEnabled: true,
            auditSource: .iphone,
            auditStore: auditStore,
            snapshotCapture: { _ in CameraSnapshotResult(jpegData: jpeg, width: 320, height: 180, sourceLabel: "go2rtc", latencyMs: 11) }
        )
        #expect(noOptInRes.route == .cloud)
        #expect(!noOptInRes.usedMemberVisualReference)
        #expect(!cloudPromptBox.get().contains("白色毛衣"))
    }

    // MARK: - 7. Three-Entry Parity (CompatibleBrain / Controller / RealtimeHub) + Audit Persistence

    @Test @MainActor func threeEntryParityForCameraPTZAndFamilyMember() async throws {
        let defaults = makeIsolatedDefaults()
        let auditURL = makeTempURL("parity-audit", ext: "jsonl")
        let membersURL = makeTempURL("parity-members", ext: "json")
        defer {
            try? FileManager.default.removeItem(at: auditURL)
            try? FileManager.default.removeItem(at: membersURL)
        }
        let auditStore = AuditLogStore(fileURL: auditURL)
        let memberStore = FamilyMemberStore(fileURL: membersURL)
        let owner = try await memberStore.add(name: "王爸爸", role: .owner, aliases: ["爸爸"], preferences: ["看电影开柔光"])
        let child = try await memberStore.add(name: "乐乐", role: .child, aliases: ["宝宝"])

        let binding = CameraBinding(
            alias: "客厅摄像头",
            streamName: "living_4k",
            room: "客厅",
            privacySwitchEntityID: "switch.demo_cam_ptz_on_p_2_1"
        )
        let (hub, writes) = try makeMockHAHub()

        let nextTool = LockedBox<(name: String, args: String)>((CompatibleBrain.cameraPTZToolName, #"{"camera":"客厅摄像头","action":"start_cruise","mode":"全景巡航"}"#))
        let compatEp = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let compatBrain = try CompatibleBrain(endpoint: compatEp, model: "qwen3:8b", policy: .local) { _ in
            let current = nextTool.get()
            return try self.chatToolResponse(name: current.name, arguments: current.args)
        }

        // Verify CompatibleBrain KV prefix stays clean when unconfigured, and exposes camera_ptz + family_member when enabled.
        let unconfiguredPrewarm = try compatBrain.buildPrewarmRequestBody(fixtures: ["客厅灯"])
        let unconfiguredText = String(decoding: unconfiguredPrewarm, as: UTF8.self)
        #expect(!unconfiguredText.contains(CompatibleBrain.cameraPTZToolName))
        #expect(!unconfiguredText.contains(CompatibleBrain.familyMemberToolName))

        let enabledPrewarm = try compatBrain.buildPrewarmRequestBody(
            fixtures: ["客厅灯"],
            cameraAliases: ["客厅摄像头"],
            familyMemberEnabled: true
        )
        let enabledText = String(decoding: enabledPrewarm, as: UTF8.self)
        #expect(enabledText.contains(CompatibleBrain.cameraPTZToolName))
        #expect(enabledText.contains(CompatibleBrain.familyMemberToolName))

        let controller = Controller(
            hub: hub,
            familyMemberStore: memberStore,
            auditLogStore: auditStore
        )
        controller.setActiveMember(owner)
        controller.updateCameraBindings([binding], defaults: defaults)
        controller.configureCompatible(compatBrain)
        await controller.realtimeHub.reloadExtensionContext(pushSessionUpdate: false)

        // RealtimeHub exposes both `camera_ptz` and `family_member` tools + active member context
        let rtTools = controller.realtimeHub.buildTools()
        #expect(rtTools.contains { $0.name == CompatibleBrain.cameraPTZToolName })
        #expect(rtTools.contains { $0.name == CompatibleBrain.familyMemberToolName })
        let rtInstructions = controller.realtimeHub.buildInstructions()
        #expect(rtInstructions.contains("王爸爸"))
        #expect(rtInstructions.contains("看电影开柔光"))

        // Compatible E2E: camera_ptz start_cruise
        let ptzFeedback = await controller.handle(.text("帮我开启客厅摄像头全景巡航"))
        #expect(ptzFeedback.warning != true)
        #expect((ptzFeedback.answer ?? ptzFeedback.message).contains("开启云台巡航"))
        #expect(writes.get().contains { $0.path == "/api/services/switch/turn_on" })

        // Compatible E2E: family_member upsert
        nextTool.set((
            CompatibleBrain.familyMemberToolName,
            #"{"action":"upsert","name":"陈妈妈","aliases":["妈妈"],"relationship":"母亲","role":"member","preferences":["早上喝美式"],"visual_traits":"中长发、常穿米色开衫","visual_recognition_opt_in":true}"#
        ))
        let memberFeedback = await controller.handle(.text("添加家庭成员陈妈妈，称呼妈妈，偏好早上喝美式"))
        #expect(memberFeedback.warning != true)
        #expect((memberFeedback.answer ?? memberFeedback.message).contains("陈妈妈"))
        let savedMom = await memberStore.find(nameOrAlias: "妈妈")
        #expect(savedMom?.name == "陈妈妈")
        #expect(savedMom?.visualRecognitionOptIn == true)

        // RealtimeHub E2E: switch to child, then verify child cannot escalate or turn PTZ!
        controller.setActiveMember(child)
        let childSwitchTurnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("切换成王爸爸的身份", turnID: childSwitchTurnID)
        let childSwitchJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-child-esc",
                name: CompatibleBrain.familyMemberToolName,
                arguments: #"{"action":"switch_active","name":"王爸爸"}"#
            ),
            turnID: childSwitchTurnID
        )
        #expect(childSwitchJSON.contains("\"ok\":false"))
        #expect(controller.activeMember?.id == child.id)

        let writesBeforeChildPTZ = writes.get().count
        let childPTZTurnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("停止客厅摄像头巡航", turnID: childPTZTurnID)
        let childPTZJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-child-ptz",
                name: CompatibleBrain.cameraPTZToolName,
                arguments: #"{"camera":"客厅摄像头","action":"stop_cruise"}"#
            ),
            turnID: childPTZTurnID
        )
        #expect(childPTZJSON.contains("\"ok\":false"))
        #expect(writes.get().count == writesBeforeChildPTZ)

        // RealtimeHub E2E: owner can list & delete non-owner member cleanly
        controller.setActiveMember(owner)
        let listJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-owner-list",
                name: CompatibleBrain.familyMemberToolName,
                arguments: #"{"action":"list"}"#
            ),
            turnID: UUID()
        )
        #expect(listJSON.contains("\"ok\":true"))
        #expect(listJSON.contains("陈妈妈"))

        let deleteTurnID = UUID()
        controller.realtimeHub.setTurnUserTranscriptForTesting("删除家庭成员陈妈妈", turnID: deleteTurnID)
        let deleteJSON = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt-owner-del",
                name: CompatibleBrain.familyMemberToolName,
                arguments: #"{"action":"delete","name":"陈妈妈"}"#
            ),
            turnID: deleteTurnID
        )
        #expect(deleteJSON.contains("\"ok\":true"))
        #expect(await memberStore.find(nameOrAlias: "陈妈妈") == nil)

        // CloudBrain prompt & conversational guard recognize PTZ & family member tools
        #expect(!CloudBrain.isLikelyPureConversational("开启客厅摄像头全景巡航", bindings: []))
        #expect(!CloudBrain.isLikelyPureConversational("查看家庭成员档案", bindings: []))

        // Verify audit entries exist for PTZ & family member operations with zero leaked secrets
        let allAudits = await auditStore.list(limit: 20)
        #expect(allAudits.contains { $0.summary.contains("摄像头云台") })
        #expect(allAudits.contains { $0.summary.contains("家庭成员档案") })
        #expect(allAudits.allSatisfy { !$0.summary.contains("test-ha-token") })
    }
}
