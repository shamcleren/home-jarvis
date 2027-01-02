import AVFoundation
import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore
@testable import JarvisLink

private typealias B2JSON = [String: Any]

private actor MultiDomainMockHA {
    var states: [String: (state: String, attrs: B2JSON)]
    var posts: [(path: String, body: B2JSON)] = []
    var postCount: Int { posts.count }
    var stuckEntities: Set<String> = []

    init(
        states: [String: (state: String, attrs: B2JSON)],
        stuckEntities: Set<String> = []
    ) {
        self.states = states
        self.stuckEntities = stuckEntities
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let path = try #require(request.url?.path)
        if request.httpMethod == "POST" {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? B2JSON) ?? [:]
            posts.append((path, body))
            let entity = body["entity_id"] as? String ?? ""
            if !stuckEntities.contains(entity), var entry = states[entity] {
                if path.hasSuffix("/climate/turn_on") {
                    entry.state = "cool"
                } else if path.hasSuffix("/climate/turn_off") {
                    entry.state = "off"
                } else if path.hasSuffix("/climate/set_temperature"), let temp = body["temperature"] as? Int {
                    if entry.state == "off" { entry.state = "cool" }
                    entry.attrs["temperature"] = Double(temp)
                } else if path.hasSuffix("/climate/set_hvac_mode"), let mode = body["hvac_mode"] as? String {
                    entry.state = mode
                } else if path.hasSuffix("/cover/open_cover") {
                    entry.state = "open"
                    entry.attrs["current_position"] = 100
                } else if path.hasSuffix("/cover/close_cover") {
                    entry.state = "closed"
                    entry.attrs["current_position"] = 0
                } else if path.hasSuffix("/cover/stop_cover") {
                    // keep current state
                } else if path.hasSuffix("/cover/set_cover_position"), let pos = body["position"] as? Int {
                    entry.state = pos == 0 ? "closed" : "open"
                    entry.attrs["current_position"] = pos
                } else if path.hasSuffix("/fan/turn_on") {
                    entry.state = "on"
                } else if path.hasSuffix("/fan/turn_off") {
                    entry.state = "off"
                    entry.attrs["percentage"] = 0
                } else if path.hasSuffix("/fan/set_percentage"), let pct = body["percentage"] as? Int {
                    entry.state = pct == 0 ? "off" : "on"
                    entry.attrs["percentage"] = pct
                } else if path.hasSuffix("/media_player/turn_on") {
                    entry.state = "idle"
                } else if path.hasSuffix("/media_player/turn_off") {
                    entry.state = "off"
                } else if path.hasSuffix("/media_player/media_play") {
                    entry.state = "playing"
                } else if path.hasSuffix("/media_player/media_pause") {
                    entry.state = "paused"
                } else if path.hasSuffix("/media_player/volume_set"), let vol = body["volume_level"] as? Double {
                    entry.attrs["volume_level"] = vol
                } else if path.hasSuffix("/lock/unlock") {
                    entry.state = "unlocked"
                } else if path.hasSuffix("/lock/lock") {
                    entry.state = "locked"
                } else if path.hasSuffix("/alarm_control_panel/alarm_arm_away") {
                    entry.state = "armed_away"
                } else if path.hasSuffix("/alarm_control_panel/alarm_disarm") {
                    entry.state = "disarmed"
                }
                states[entity] = entry
            }
            return (Data("[]".utf8), 200)
        }
        if path == "/api/states" {
            let list: [B2JSON] = states.map { id, item in
                ["entity_id": id, "state": item.state, "attributes": item.attrs]
            }
            return (try JSONSerialization.data(withJSONObject: list), 200)
        }
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        guard let item = states[entity] else { return (Data(), 404) }
        let doc: B2JSON = ["entity_id": entity, "state": item.state, "attributes": item.attrs]
        return (try JSONSerialization.data(withJSONObject: doc), 200)
    }
}

private struct MockWakeASR: LocalASRProvider {
    let reply: String
    let counter: CallCounter

    func transcribe(pcm16k: Data, language: String) async throws -> String {
        try await transcribe(pcm16k: pcm16k, language: language, prompt: nil)
    }

    func transcribe(pcm16k: Data, language: String, prompt: String?) async throws -> String {
        await counter.increment()
        return reply
    }

    func probe() async throws -> String { "ok" }
}

private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private struct StubLocalTTS: LocalTTSProvider {
    let chunks: [Data]
    let shouldFail: Bool
    let delayMs: Int
    let counter: CallCounter

    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        let chunks = self.chunks
        let shouldFail = self.shouldFail
        let delayMs = self.delayMs
        let counter = self.counter
        return AsyncThrowingStream { continuation in
            Task {
                await counter.increment()
                if shouldFail {
                    continuation.finish(throwing: Problem.message("模拟本地 TTS 不可用"))
                    return
                }
                for chunk in chunks {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    if delayMs > 0 {
                        try? await Task.sleep(for: .milliseconds(delayMs))
                    }
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
        }
    }

    func probe() async throws -> String { "ok" }
}

@MainActor
private final class SpyMacPCMPlayer: MacPCMPlayer {
    var receivedChunks: [Data] = []
    var stopCount = 0
    var markedDone = false
    var autoDrainOnMarkDone = true
    private var lastDrainCallback: (@MainActor () -> Void)?

    func enqueue(_ pcm24k: Data, onDrained: @escaping @MainActor () -> Void) {
        receivedChunks.append(pcm24k)
        lastDrainCallback = onDrained
    }

    func markStreamDone() {
        markedDone = true
        if autoDrainOnMarkDone {
            let cb = lastDrainCallback
            lastDrainCallback = nil
            cb?()
        }
    }

    func stop() {
        stopCount += 1
        lastDrainCallback = nil
    }
}

private func makeLoudPCM16k(ms: Int, amplitude: Int16 = 8000) -> Data {
    let samples = max(1, (16_000 * ms) / 1000)
    var data = Data(capacity: samples * 2)
    for i in 0..<samples {
        var sample = (i % 2 == 0 ? amplitude : -amplitude).littleEndian
        withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
    }
    return data
}

private func makeSilentPCM16k(ms: Int) -> Data {
    let samples = max(1, (16_000 * ms) / 1000)
    return Data(repeating: 0, count: samples * 2)
}

@Suite struct Batch2HomeAndVoiceTests {

    // MARK: - 1. Multi-Platform HA Catalog Discovery

    @Test func catalogDiscoversAllMainstreamPlatformsPreservingManualPriorityAndSkippingConflicts() throws {
        let devices = Data(#"""
        {"result":[
          {"id":"d_ac","name":"客厅空调","model":"gree.ac","area_id":"living"},
          {"id":"d_curtain","name":"主卧窗帘","model":"aqara.curtain.b1","area_id":"bed"},
          {"id":"d_fan","name":"客厅风扇","model":"zhimi.fan.za5","area_id":"living"},
          {"id":"d_sensor","name":"客厅","model":"lumi.weather","area_id":"living"},
          {"id":"d_tv","name":"客厅电视","model":"apple_tv_4k","area_id":"living"},
          {"id":"d_hue","name":"书房台灯","model":"hue.bulb","area_id":"study"},
          {"id":"d_lock","name":"入户门锁","model":"aqara.lock","area_id":"entry"},
          {"id":"d_dup1","name":"重复灯","model":"matter.light"},
          {"id":"d_dup2","name":"重复灯","model":"matter.light"},
          {"id":"d_demo","name":"演示设备","model":"demo.light"}
        ]}
        """#.utf8)
        let entities = Data(#"""
        {"result":[
          {"entity_id":"climate.living_ac","device_id":"d_ac","original_name":"空调","platform":"gree"},
          {"entity_id":"cover.bed_curtain","device_id":"d_curtain","original_name":"窗帘","platform":"aqara"},
          {"entity_id":"fan.living_fan","device_id":"d_fan","original_name":"风扇","platform":"xiaomi_miio"},
          {"entity_id":"sensor.living_temperature","device_id":"d_sensor","original_name":"温度","platform":"mqtt"},
          {"entity_id":"sensor.living_humidity","device_id":"d_sensor","original_name":"湿度","platform":"mqtt"},
          {"entity_id":"sensor.living_rssi","device_id":"d_sensor","original_name":"信号强度","platform":"mqtt"},
          {"entity_id":"media_player.living_tv","device_id":"d_tv","original_name":"Apple TV","platform":"homekit_controller"},
          {"entity_id":"light.study_lamp","device_id":"d_hue","original_name":"台灯","platform":"hue"},
          {"entity_id":"lock.front_door","device_id":"d_lock","original_name":"门锁","platform":"matter"},
          {"entity_id":"light.dup_one","device_id":"d_dup1","original_name":"Light","platform":"matter"},
          {"entity_id":"light.dup_two","device_id":"d_dup2","original_name":"Light","platform":"matter"},
          {"entity_id":"light.demo_only","device_id":"d_demo","original_name":"Demo","platform":"demo"}
        ]}
        """#.utf8)
        let areas = Data(#"{"result":[{"area_id":"living","name":"客厅"},{"area_id":"bed","name":"主卧"},{"area_id":"study","name":"书房"},{"area_id":"entry","name":"玄关"}]}"#.utf8)

        let catalog = try HomeCatalog(devices: devices, entities: entities, areas: areas)
        let manual = try HomeBinding.parse("我的书房灯=light.study_lamp")
        let merged = catalog.merged(with: manual)
        let entitiesFound = Set(merged.map(\.entity))
        let namesFound = Set(merged.map(\.name))

        #expect(entitiesFound.contains("climate.living_ac"))
        #expect(entitiesFound.contains("cover.bed_curtain"))
        #expect(entitiesFound.contains("fan.living_fan"))
        #expect(entitiesFound.contains("sensor.living_temperature"))
        #expect(entitiesFound.contains("sensor.living_humidity"))
        #expect(entitiesFound.contains("media_player.living_tv"))
        #expect(entitiesFound.contains("lock.front_door"))
        // Diagnostic RSSI sensor & demo platform are skipped
        #expect(!entitiesFound.contains("sensor.living_rssi"))
        #expect(!entitiesFound.contains("light.demo_only"))
        // Duplicate conflict never guesses
        #expect(!entitiesFound.contains("light.dup_one"))
        #expect(!entitiesFound.contains("light.dup_two"))
        // Manual alias takes strict priority over auto-discovered name
        #expect(namesFound.contains("我的书房灯"))
        #expect(!namesFound.contains("书房台灯"))
    }

    // MARK: - 2. HomeHub Multi-Domain Execution, Readback Verification & Security Red Lines

    @Test func homeHubExecutesAndVerifiesClimateCoverFanMediaSensorAndSecurityRedLines() async throws {
        let bindings = try HomeBinding.parse("""
        客厅空调=climate.living
        客厅窗帘=cover.living
        客厅风扇=fan.living
        客厅温度=sensor.living_temp
        卧室湿度=sensor.bed_hum
        客厅电视=media_player.living_tv
        入户门锁=lock.front
        全屋安防=alarm_control_panel.home
        """)

        let mockHA = MultiDomainMockHA(states: [
            "climate.living": ("off", ["current_temperature": 27.5, "temperature": 25.0]),
            "cover.living": ("closed", ["current_position": 0]),
            "fan.living": ("off", ["percentage": 0]),
            "sensor.living_temp": ("24.5", ["unit_of_measurement": "°C", "device_class": "temperature"]),
            "sensor.bed_hum": ("52", ["unit_of_measurement": "%", "device_class": "humidity"]),
            "media_player.living_tv": ("paused", ["volume_level": 0.35]),
            "lock.front": ("locked", [:]),
            "alarm_control_panel.home": ("disarmed", [:])
        ])
        let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [0]) {
            try await mockHA.send($0)
        }

        // 1. Sensor natural Mandarin readback & hard write refusal (0 POSTs)
        let tempText = try await hub.check(bindings.first { $0.entity == "sensor.living_temp" }!)
        #expect(tempText == "客厅温度 24.5°C")
        let humText = try await hub.check(bindings.first { $0.entity == "sensor.bed_hum" }!)
        #expect(humText == "卧室湿度 52%")

        let sensorWrite = ExecutionPolicy.evaluate(
            [ToolCall(.homeOn, text: "客厅温度")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .deny(let msg) = sensorWrite {
            #expect(msg.contains("只读传感器"))
        } else {
            Issue.record("传感器写操作必须被硬拒绝")
        }

        // 2. Climate temperature out-of-range (50°C / 5°C) rejected in code before HA write
        for badTemp in [5, 50] {
            let decision = ExecutionPolicy.evaluate(
                [ToolCall(.homeTemperature, value: badTemp, text: "客厅空调")],
                entry: .compatible,
                bindings: bindings,
                confirmationMode: .autonomous
            )
            if case .deny(let msg) = decision {
                #expect(msg.contains("16 到 30"))
            } else {
                Issue.record("越界温度 \(badTemp) 必须硬拒绝")
            }
        }
        #expect(await mockHA.postCount == 0)

        // 3. Climate: temperature 26°C + mode cool
        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeTemperature, value: 26, text: "客厅空调")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
            #expect(res.spokenReply.contains("26°C"))
        } else { Issue.record("合法空调调温应放行") }

        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeClimateMode, text: "客厅空调", scope: "heat")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
            #expect(res.spokenReply.contains("制热"))
        } else { Issue.record("合法空调切换模式应放行") }

        let acStatus = try await hub.check(bindings.first { $0.entity == "climate.living" }!)
        #expect(acStatus.contains("制热中") && acStatus.contains("26°C"))

        // 4. Cover: position 50% + stop + close
        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homePosition, value: 50, text: "客厅窗帘")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
            #expect(res.spokenReply.contains("50%"))
        } else { Issue.record("窗帘位置应放行") }

        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeStop, text: "客厅窗帘")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
        } else { Issue.record("窗帘停止应放行") }

        // 5. Fan: speed 60%
        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeFanSpeed, value: 60, text: "客厅风扇")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
            #expect(res.spokenReply.contains("60%"))
        } else { Issue.record("风扇风速应放行") }

        // 6. Media player: play + volume 70%
        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeMediaPlayPause, text: "客厅电视", scope: "play")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
        } else { Issue.record("媒体播放器播放应放行") }

        if case .allow(_, let steps) = ExecutionPolicy.evaluate(
            [ToolCall(.homeMediaVolume, value: 70, text: "客厅电视")],
            entry: .compatible,
            bindings: bindings,
            confirmationMode: .autonomous
        ) {
            let res = try await hub.executeAndVerify(steps[0])
            #expect(res.verified)
            #expect(res.spokenReply.contains("70%"))
        } else { Issue.record("媒体播放器音量应放行") }

        // 7. Security red lines: lock.* and alarm_control_panel.* MUST require confirmation with risk=.irreversibleOrSensitive EVEN in .autonomous
        let lockDecision = ExecutionPolicy.evaluate(
            [ToolCall(.homeOn, text: "入户门锁")],
            entry: .realtime,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .requireConfirmation(let risk, _, _) = lockDecision {
            #expect(risk == .irreversibleOrSensitive)
        } else {
            Issue.record("lock.* 即使在 autonomous 模式下也必须归类为 irreversibleOrSensitive 且强制确认")
        }

        let alarmDecision = ExecutionPolicy.evaluate(
            [ToolCall(.homeOff, text: "全屋安防")],
            entry: .standard,
            bindings: bindings,
            confirmationMode: .autonomous
        )
        if case .requireConfirmation(let risk, _, _) = alarmDecision {
            #expect(risk == .irreversibleOrSensitive)
        } else {
            Issue.record("alarm_control_panel.* 即使在 autonomous 模式下也必须归类为 irreversibleOrSensitive 且强制确认")
        }
    }

    // MARK: - 3. CompatibleFastPath & RealtimeHub New Device Domains

    @Test func compatibleFastPathMatchesNewDevicesAndBlocksSafetyNegatives() throws {
        let bindings = try HomeBinding.parse("""
        客厅空调=climate.living
        卧室空调=climate.bedroom
        客厅窗帘=cover.living
        卧室窗帘=cover.bedroom
        客厅风扇=fan.living
        客厅温度=sensor.living_temp
        卧室湿度=sensor.bed_hum
        """)

        func control(_ sentence: String) throws -> CompatibleFastPath.DeterministicHomeControl? {
            let targets = try HomeTargets(sentence, bindings: bindings, rooms: [:])
            return CompatibleFastPath.matchStrictPreLLMHomeControl(sentence, targets: targets, bindings: bindings)
        }

        func status(_ sentence: String) throws -> CompatibleFastPath.Match? {
            let targets = try HomeTargets(sentence, bindings: bindings, rooms: [:])
            return CompatibleFastPath.match(sentence, targets: targets, bindings: bindings)
        }

        // Positive controls
        #expect(try control("打开客厅空调") == .control([ToolCall(.homeOn, text: "客厅空调")]))
        #expect(try control("关掉卧室空调") == .control([ToolCall(.homeOff, text: "卧室空调")]))
        #expect(try control("客厅空调调到 26 度") == .control([ToolCall(.homeTemperature, value: 26, text: "客厅空调")]))
        #expect(try control("卧室空调开制冷") == .control([ToolCall(.homeClimateMode, text: "卧室空调", scope: "cool")]))
        #expect(try control("打开客厅窗帘") == .control([ToolCall(.homeOn, text: "客厅窗帘")]))
        #expect(try control("关上卧室窗帘") == .control([ToolCall(.homeOff, text: "卧室窗帘")]))
        #expect(try control("客厅窗帘开到一半") == .control([ToolCall(.homePosition, value: 50, text: "客厅窗帘")]))
        #expect(try control("打开客厅风扇") == .control([ToolCall(.homeOn, text: "客厅风扇")]))

        // Positive read-only sensor & appliance status queries
        #expect(try status("客厅温度多少") == .homeStatus([ToolCall(.homeStatus, text: "客厅温度")]))
        #expect(try status("卧室湿度多少") == .homeStatus([ToolCall(.homeStatus, text: "卧室湿度")]))
        #expect(try status("客厅空调关了吗") == .homeStatus([ToolCall(.homeStatus, text: "客厅空调")]))

        // Safety negatives: negation never executes, status question never writes
        #expect(try control("先别开空调") == nil)
        #expect(try control("客厅空调关了吗") == nil)

        // Out-of-range temperature & sensor write produce calls that ExecutionPolicy deterministically denies
        if case .control(let badSteps) = try control("客厅空调调到 50 度") {
            let decision = ExecutionPolicy.evaluate(badSteps, entry: .compatible, bindings: bindings)
            if case .deny = decision {} else { Issue.record("50度必须被拦截") }
        } else {
            Issue.record("预期命中越界温度拦截链路")
        }
        if case .control(let sensorSteps) = try control("打开客厅温度") {
            let decision = ExecutionPolicy.evaluate(sensorSteps, entry: .compatible, bindings: bindings)
            if case .deny(let msg) = decision {
                #expect(msg.contains("只读传感器"))
            } else {
                Issue.record("对传感器下开关指令必须被硬拒绝")
            }
        } else {
            Issue.record("预期命中传感器只读拒绝链路")
        }
    }

    @Test @MainActor func realtimeHubControlHomeSupportsClimateCoverSensorAndLockConfirmation() async throws {
        let bindings = try HomeBinding.parse("""
        客厅空调=climate.living
        客厅窗帘=cover.living
        客厅温度=sensor.living_temp
        入户门锁=lock.front
        """)
        let mockHA = MultiDomainMockHA(states: [
            "climate.living": ("cool", ["current_temperature": 26.0, "temperature": 25.0]),
            "cover.living": ("closed", ["current_position": 0]),
            "sensor.living_temp": ("23.5", ["unit_of_measurement": "°C"]),
            "lock.front": ("locked", [:])
        ])
        let controller = Controller(hub: nil)
        controller.bindings = bindings
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture", verificationDelaysMs: [0]) {
            try await mockHA.send($0)
        }

        // Climate temperature + cover position + sensor status in one control_home call
        let okRes = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt_1",
                name: "control_home",
                arguments: #"{"operations":[{"op":"status","device":"客厅温度"},{"op":"temperature","device":"客厅空调","temperature":24},{"op":"position","device":"客厅窗帘","position":50}]}"#
            ),
            turnID: UUID()
        )
        #expect(okRes.contains("23.5°C"))
        #expect(okRes.contains("24°C"))
        #expect(okRes.contains("50%"))

        // Lock write must stage confirmation with 0 lock POSTs
        let postsBeforeLock = await mockHA.postCount
        let lockRes = await controller.realtimeHub.runSingleTool(
            RealtimeFunctionCall(
                callID: "rt_lock",
                name: "control_home",
                arguments: #"{"operations":[{"op":"on","device":"入户门锁"}]}"#
            ),
            turnID: UUID()
        )
        #expect(lockRes.contains("requires_confirmation"))
        #expect(await mockHA.postCount == postsBeforeLock)
    }

    // MARK: - 4. MacWakeWordListener (Mocked Audio, Zero Real Hardware Mic)

    @Test @MainActor func macWakeWordListenerDegradesWithoutHardwareSuppressesPlaybackAndExecutesWakeCommand() async throws {
        let controller = Controller(hub: nil)
        controller.applyDataPolicy(.local, allowLAN: false)
        var wakeCfg = WakeWordConfig(enabled: true, wakeWords: ["贾维斯"], playbackCooldownMs: 500)
        controller.updateWakeWordConfig(wakeCfg)

        // 1. No hardware mic -> graceful degradation, never crashes
        let noMicListener = MacWakeWordListener(
            controller: controller,
            hardware: .init(
                hasAudioInputDevice: { false },
                authorizationStatus: { .authorized },
                requestAccess: { false }
            ),
            allowLiveEngine: false
        )
        await noMicListener.startListeningIfAuthorized()
        #expect(!noMicListener.isListening)
        #expect(noMicListener.statusText.contains("未检测到麦克风"))

        // 2. Authorized headless listener with mock ASR & command capture
        let asrCounter = CallCounter()
        var executedCommands = [String]()
        let listener = MacWakeWordListener(
            controller: controller,
            hardware: .init(
                hasAudioInputDevice: { true },
                authorizationStatus: { .authorized },
                requestAccess: { true }
            ),
            allowLiveEngine: false
        )
        listener.asrOverride = MockWakeASR(reply: "贾维斯，客厅灯开着吗", counter: asrCounter)
        listener.commandHandlerOverride = { cmd in
            executedCommands.append(cmd)
            return nil
        }

        await listener.startListeningIfAuthorized()
        #expect(listener.isListening)

        // 3. Playback anti-self-wakeup gate: loud audio during playback must NOT trigger ASR or command
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        controller.wakeWordEngine.setPlaybackActive(true, now: t0)
        _ = await listener.ingestPCM16k(makeLoudPCM16k(ms: 400), now: t0.addingTimeInterval(0.1))
        _ = await listener.ingestPCM16k(makeSilentPCM16k(ms: 700), now: t0.addingTimeInterval(0.6))
        #expect(await asrCounter.count == 0)
        #expect(executedCommands.isEmpty)

        // 4. After playback + cooldown expires, wake speech triggers local ASR & executes extracted command
        controller.wakeWordEngine.setPlaybackActive(false, now: t0.addingTimeInterval(1.0))
        let tActive = t0.addingTimeInterval(2.0)
        _ = await listener.ingestPCM16k(makeLoudPCM16k(ms: 400), now: tActive)
        let event = await listener.ingestPCM16k(makeSilentPCM16k(ms: 700), now: tActive.addingTimeInterval(0.7))
        #expect(event == .command("客厅灯开着吗"))
        #expect(await asrCounter.count == 1)
        #expect(executedCommands == ["客厅灯开着吗"])

        // 5. Exclusive mic mutual exclusion pauses & resumes cleanly
        listener.pauseForExclusiveMic(reason: "按住说话")
        #expect(listener.isPausedForExclusiveMic)
        #expect(!listener.isListening)
        let ignoredWhilePaused = await listener.ingestPCM16k(makeLoudPCM16k(ms: 400), now: tActive.addingTimeInterval(3.0))
        #expect(ignoredWhilePaused == nil)

        listener.resumeAfterExclusiveMic(reason: "按住说话")
        #expect(!listener.isPausedForExclusiveMic)
        wakeCfg.enabled = false
        controller.updateWakeWordConfig(wakeCfg)
        listener.stop()
        #expect(!listener.isListening)
    }

    // MARK: - 5. Hybrid CloudBrain SSE Streaming & Fallback

    @Test func cloudBrainParsesOpenAIAndGeminiSSEAndFallsBackOnToolCalls() async throws {
        // 1. OpenAI Responses API SSE parsing
        #expect(CloudBrain.parseOpenAISSEPayload(#"{"type":"response.output_text.delta","delta":"你好，"}"#) == .text("你好，"))
        #expect(CloudBrain.parseOpenAISSEPayload(#"{"choices":[{"delta":{"content":"今天天气不错。"}}]}"#) == .text("今天天气不错。"))
        #expect(CloudBrain.parseOpenAISSEPayload(#"{"type":"response.function_call_arguments.delta","delta":"{}"}"#) == .toolCallDetected)
        #expect(CloudBrain.parseOpenAISSEPayload("[DONE]") == .done)

        // 2. Gemini streamGenerateContent SSE parsing
        #expect(CloudBrain.parseGeminiSSEPayload(#"{"candidates":[{"content":{"parts":[{"text":"天空因为瑞利散射呈现蓝色。"}]}}]}"#) == .text("天空因为瑞利散射呈现蓝色。"))
        #expect(CloudBrain.parseGeminiSSEPayload(#"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"home_plan","args":{}}}]}}]}"#) == .toolCallDetected)

        // 3. OpenAI end-to-end streamConversationalReply forwards deltas incrementally
        let openAIBrain = CloudBrain(
            model: .luna,
            key: "stub-key",
            streamTransport: { request, onLine in
                #expect(request.url?.absoluteString.contains("/v1/responses") == true)
                await onLine(#"data: {"type":"response.output_text.delta","delta":"第一句。"}"#)
                await onLine(#"data: {"type":"response.output_text.delta","delta":"第二句。"}"#)
                await onLine("data: [DONE]")
                return 200
            }
        )
        let receivedDeltas = DeltaCollector()
        let fullOpenAI = try await openAIBrain.streamConversationalReply("为什么天空是蓝的", context: []) { delta in
            await receivedDeltas.append(delta)
        }
        #expect(fullOpenAI == "第一句。第二句。")
        #expect(await receivedDeltas.items == ["第一句。", "第二句。"])

        // 4. Gemini end-to-end streamConversationalReply
        let geminiBrain = CloudBrain(
            model: .helium,
            key: "stub-key",
            streamTransport: { request, onLine in
                #expect(request.url?.absoluteString.contains("streamGenerateContent?alt=sse") == true)
                await onLine(#"data: {"candidates":[{"content":{"parts":[{"text":"太阳系有八大行星。"}]}}]}"#)
                return 200
            }
        )
        let fullGemini = try await geminiBrain.streamConversationalReply("太阳系有几颗行星", context: []) { _ in }
        #expect(fullGemini == "太阳系有八大行星。")

        // 5. Pure conversational guard keeps tool-intent queries on non-streaming `plan(...)`
        let sampleBindings = try HomeBinding.parse("客厅灯=light.living\n客厅空调=climate.living")
        #expect(CloudBrain.isLikelyPureConversational("为什么天空是蓝色的？", bindings: sampleBindings))
        #expect(!CloudBrain.isLikelyPureConversational("打开客厅空调", bindings: sampleBindings))
        #expect(!CloudBrain.isLikelyPureConversational("客厅灯开着吗", bindings: sampleBindings))
        #expect(!CloudBrain.isLikelyPureConversational("暂停一下", bindings: sampleBindings))
    }

    // MARK: - 6. MacSpeech Local High-Quality TTS Priority, Fallback & Instant Interrupt

    @Test @MainActor func macSpeechPrefersLocalTTSReusesCacheFallsBackAndInterruptsCleanly() async throws {
        let wakeEngine = WakeWordEngine(config: WakeWordConfig(enabled: true, playbackCooldownMs: 0))
        let cache = LocalTTSAudioCache()
        let ttsCounter = CallCounter()
        let spyPlayer = SpyMacPCMPlayer()
        var systemFallbackSpoken = [String]()

        let speech = MacSpeech()
        speech.wakeWordEngine = wakeEngine
        speech.ttsCache = cache
        speech.pcmPlayerFactory = { spyPlayer }
        speech.systemSpeakOverride = { text in
            systemFallbackSpoken.append(text)
            speech.stop()
        }

        let samplePCM = Data(repeating: 0x33, count: 1920)
        speech.localTTSResolver = {
            (StubLocalTTS(chunks: [samplePCM], shouldFail: false, delayMs: 0, counter: ttsCounter), "kokoro|zf_xiaoxiao")
        }

        // 1. First call uses local TTS & caches PCM
        speech.speak("你好，客厅灯已打开。")
        for _ in 0..<50 where !spyPlayer.markedDone {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(speech.usedLocalTTSLastTurn)
        #expect(!speech.usedSystemFallbackLastTurn)
        #expect(await ttsCounter.count == 1)
        #expect(spyPlayer.receivedChunks == [samplePCM])
        #expect(!speech.isSpeaking)
        #expect(!wakeEngine.isPlaybackSuppressed())

        // 2. Second identical phrase hits 0ms PCM cache (0 additional TTS calls)
        spyPlayer.markedDone = false
        speech.speak("你好，客厅灯已打开。")
        for _ in 0..<50 where !spyPlayer.markedDone {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await ttsCounter.count == 1)
        #expect(spyPlayer.receivedChunks.count == 2)

        // 3. Failing local TTS seamlessly falls back to system speech
        speech.localTTSResolver = {
            (StubLocalTTS(chunks: [], shouldFail: true, delayMs: 0, counter: ttsCounter), "kokoro|zf_xiaoxiao")
        }
        speech.speak("本地合成临时不可用时的回退文本")
        for _ in 0..<50 where systemFallbackSpoken.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(systemFallbackSpoken == ["本地合成临时不可用时的回退文本"])
        #expect(speech.usedSystemFallbackLastTurn)

        // 4. Instant barge-in interrupt cancels slow local TTS and releases wakeEngine playback suppression
        spyPlayer.autoDrainOnMarkDone = false
        let slowChunks = (0..<5).map { i in Data(repeating: UInt8(0x10 + i), count: 1920) }
        speech.localTTSResolver = {
            (StubLocalTTS(chunks: slowChunks, shouldFail: false, delayMs: 40, counter: ttsCounter), "kokoro|slow")
        }
        let beforeStop = spyPlayer.receivedChunks.count
        speech.speak("这是一段较长的本地语音播报，用来验证中途立刻打断能力。")
        for _ in 0..<50 where spyPlayer.receivedChunks.count == beforeStop {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(speech.isSpeaking)
        #expect(wakeEngine.isPlaybackSuppressed())
        speech.stop()
        let countAtStop = spyPlayer.receivedChunks.count
        #expect(!speech.isSpeaking)
        #expect(!wakeEngine.isPlaybackSuppressed())
        try await Task.sleep(for: .milliseconds(160))
        #expect(spyPlayer.receivedChunks.count == countAtStop)
    }
}

private actor DeltaCollector {
    private(set) var items: [String] = []
    func append(_ value: String) { items.append(value) }
}
