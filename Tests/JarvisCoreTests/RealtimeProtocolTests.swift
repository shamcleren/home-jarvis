import Testing
import Foundation
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

private final class MockRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var connectedRequest: URLRequest?
    private(set) var sentMessages: [String] = []
    private(set) var closed = false
    private let stream: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var iterator: AsyncThrowingStream<String, Error>.AsyncIterator?

    init() {
        var cont: AsyncThrowingStream<String, Error>.Continuation!
        self.stream = AsyncThrowingStream { cont = $0 }
        self.continuation = cont
    }

    func connect(request: URLRequest) async throws {
        lock.withLock {
            connectedRequest = request
            closed = false
            iterator = stream.makeAsyncIterator()
        }
    }

    func send(text: String) async throws {
        try lock.withLock {
            if closed { throw CancellationError() }
            sentMessages.append(text)
        }
    }

    func receive() async throws -> String {
        let iter = lock.withLock { iterator }
        guard var current = iter else { throw CancellationError() }
        let value = try await current.next()
        lock.withLock { iterator = current }
        guard let value else { throw CancellationError() }
        return value
    }

    func push(_ text: String) {
        continuation.yield(text)
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        continuation.finish(throwing: CancellationError())
    }
}

@Test func gaHandshakeHasNoLegacyBetaHeaderAndSessionUpdateMatchesSpec() throws {
    let request = try RealtimeWire.handshakeRequest(model: .mini, apiKey: "sk-test-123456")
    #expect(request.url?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-123456")
    #expect(request.value(forHTTPHeaderField: "OpenAI-Beta") == nil)

    let tool = try RealtimeTool(
        name: "control_home",
        description: "查询或控制米家设备",
        parameters: ["type": "object", "properties": ["operations": ["type": "array"]]]
    )
    let json = try RealtimeWire.sessionUpdateJSON(instructions: "你是 Jarvis", voice: .marin, tools: [tool])
    let root = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(root["type"] as? String == "session.update")
    let session = try #require(root["session"] as? [String: Any])
    #expect(session["type"] as? String == "realtime")
    #expect(session["output_modalities"] as? [String] == ["audio"])
    #expect(session["tool_choice"] as? String == "auto")
    let audio = try #require(session["audio"] as? [String: Any])
    let input = try #require(audio["input"] as? [String: Any])
    #expect(input["turn_detection"] is NSNull)
    let inputFormat = try #require(input["format"] as? [String: Any])
    #expect(inputFormat["type"] as? String == "audio/pcm")
    #expect(inputFormat["rate"] as? Int == 24000)
    let transcription = try #require(input["transcription"] as? [String: Any])
    #expect(transcription["model"] as? String == "gpt-4o-mini-transcribe")
    #expect(transcription["language"] as? String == "zh")
    let output = try #require(audio["output"] as? [String: Any])
    #expect(output["voice"] as? String == "marin")
}

@MainActor @Test(.timeLimit(.minutes(1))) func realtimeParsesAudioTranscriptMultipleToolsAndInterrupt() async throws {
    let mock = MockRealtimeTransport()
    let suite = UserDefaults(suiteName: "jarvis.test.realtime.protocol.\(UUID().uuidString)")!
    let meter = UsageMeter(defaults: suite)

    let session = RealtimeSession(
        model: .mini,
        voice: .marin,
        apiKey: "sk-test-key",
        instructions: "你是管家",
        tools: [],
        idleTimeout: .seconds(60),
        metered: true,
        usageMeter: meter,
        transportFactory: { mock }
    )
    var events = [RealtimeEvent]()
    session.onEvent = { events.append($0) }

    try await session.appendAudio(Data([0x01, 0x02, 0x03, 0x04]))
    try await session.commitAudioAndCreateResponse()

    let pcmOut = Data([0x10, 0x20, 0x30, 0x40])
    mock.push(#"{"type":"session.created","session":{"id":"sess_1"}}"#)
    mock.push(#"{"type":"session.updated"}"#)
    mock.push(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":"查一下"}"#)
    mock.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"查一下客厅灯并把主卧灯打开"}"#)
    mock.push(#"{"type":"response.output_audio.delta","response_id":"resp_1","delta":"\#(pcmOut.base64EncodedString())"}"#)
    mock.push(#"{"type":"response.output_audio_transcript.delta","response_id":"resp_1","delta":"好，我来看看。"}"#)
    mock.push(#"{"type":"response.output_audio.done","response_id":"resp_1"}"#)
    mock.push(#"{"type":"response.function_call_arguments.done","call_id":"call_1","name":"control_home","arguments":"{\"ops\":[{\"op\":\"status\",\"device\":\"客厅灯\"}]}"}"#)
    mock.push(#"{"type":"response.function_call_arguments.done","call_id":"call_2","name":"media_control","arguments":"{\"action\":\"status\"}"}"#)
    mock.push(#"""
    {
      "type": "response.done",
      "response": {
        "id": "resp_1",
        "status": "completed",
        "output": [
          {"type": "function_call", "call_id": "call_1", "name": "control_home", "arguments": "{\"ops\":[{\"op\":\"status\",\"device\":\"客厅灯\"}]}"},
          {"type": "function_call", "call_id": "call_2", "name": "media_control", "arguments": "{\"action\":\"status\"}"}
        ],
        "usage": {
          "total_tokens": 500,
          "input_tokens": 300,
          "output_tokens": 200,
          "input_token_details": {"text_tokens": 100, "audio_tokens": 200, "cached_tokens": 50},
          "output_token_details": {"text_tokens": 40, "audio_tokens": 160, "reasoning_tokens": 0}
        }
      }
    }
    """#)

    for _ in 0..<50 where !events.contains(where: { if case .responseDone = $0 { return true }; return false }) {
        try await Task.sleep(for: .milliseconds(20))
    }

    #expect(events.contains(.sessionCreated(sessionID: "sess_1")))
    #expect(events.contains(.sessionUpdated))
    #expect(events.contains(.inputAudioTranscriptionCompleted(itemID: "item_1", transcript: "查一下客厅灯并把主卧灯打开")))
    #expect(events.contains(.outputAudioDelta(responseID: "resp_1", pcm: pcmOut)))
    #expect(events.contains(.outputAudioTranscriptDelta(responseID: "resp_1", delta: "好，我来看看。")))
    #expect(events.contains(.outputAudioDone(responseID: "resp_1")))

    let doneEvent = try #require(events.first { if case .responseDone = $0 { return true }; return false })
    if case .responseDone(let rid, let status, let calls, let usage) = doneEvent {
        #expect(rid == "resp_1")
        #expect(status == "completed")
        #expect(calls.count == 2)
        #expect(calls[0].callID == "call_1")
        #expect(calls[1].callID == "call_2")
        let u = try #require(usage)
        #expect(u.inputTokens == 300)
        #expect(u.inputAudioTokens == 200)
        #expect(u.inputCachedTokens == 50)
        #expect(u.outputAudioTokens == 160)
        #expect(u.dollars > 0)
    }

    // Verify usage recorded in UsageMeter
    let recorded = meter.usage(.mini)
    #expect(recorded.requests == 1)
    #expect(recorded.input == 300)
    #expect(recorded.output == 200)
    #expect(recorded.cached == 50)
    #expect(recorded.dollars > 0)

    // Submit tool outputs and then test cancelResponse (interrupt)
    try await session.submitFunctionCallOutputs([
        (callID: "call_1", output: #"{"ok":true}"#),
        (callID: "call_2", output: #"{"ok":true}"#)
    ])
    try await session.cancelResponse()
    mock.push(#"{"type":"response.done","response":{"id":"resp_2","status":"cancelled","output":[]}}"#)
    for _ in 0..<50 where !events.contains(where: { if case .responseDone("resp_2", "cancelled", _, _) = $0 { return true }; return false }) {
        try await Task.sleep(for: .milliseconds(20))
    }

    #expect(mock.sentMessages.contains { $0.contains(#""type":"function_call_output""#) && $0.contains("call_1") })
    #expect(mock.sentMessages.contains { $0.contains(#""type":"function_call_output""#) && $0.contains("call_2") })
    #expect(mock.sentMessages.contains { $0.contains(#""type":"response.cancel""#) })
    session.disconnect()
}

private final class TransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MockRealtimeTransport] = []
    func create() -> MockRealtimeTransport {
        let t = MockRealtimeTransport()
        lock.lock()
        items.append(t)
        lock.unlock()
        return t
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return items.count
    }
    subscript(index: Int) -> MockRealtimeTransport {
        lock.lock(); defer { lock.unlock() }
        return items[index]
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func realtimeIdleSleepAndReconnectInjectsLast4TextSummaries() async throws {
    let created = TransportBox()
    let session = RealtimeSession(
        model: .mini,
        voice: .marin,
        apiKey: "sk-test-sleep",
        instructions: "你是 Jarvis",
        tools: [],
        idleTimeout: .milliseconds(120),
        metered: false,
        transportFactory: { created.create() }
    )

    for i in 1...5 {
        session.recordSummary(user: "问题\(i)", assistant: "回答\(i)")
    }
    #expect(session.recentSummaries.count == 4)
    #expect(session.recentSummaries.first?.user == "问题2")

    try await session.ensureConnected()
    #expect(created.count == 1)
    #expect(session.isConnected)

    // Complete a response with no tool calls to arm idle sleep timer.
    created[0].push(#"{"type":"response.done","response":{"id":"r1","status":"completed","output":[]}}"#)

    for _ in 0..<50 where session.isConnected {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(!session.isConnected)
    #expect(session.isDormant)
    #expect(created[0].closed)

    // Next turn wakes up, creates a new transport, and injects last 4 pure-text summaries.
    try await session.sendUserText("继续刚才的话题")
    #expect(created.count == 2)
    #expect(session.isConnected)
    #expect(!session.isDormant)

    let secondSent = created[1].sentMessages
    #expect(secondSent.first?.contains(#""type":"session.update""#) == true)
    #expect(secondSent.contains { $0.contains("问题2") && $0.contains("input_text") })
    #expect(secondSent.contains { $0.contains("回答5") && $0.contains("output_text") })
    #expect(!secondSent.contains { $0.contains("问题1") })
    #expect(!secondSent.contains { $0.contains("input_audio_buffer") })
    session.disconnect()
}

@MainActor @Test func realtimeUsageEnforcesDailyOpenAILimit() throws {
    let suite = UserDefaults(suiteName: "jarvis.test.realtime.limit.\(UUID().uuidString)")!
    suite.set(500, forKey: "jarvis.limit.OpenAI")
    let meter = UsageMeter(defaults: suite)

    let parsed = try #require(RealtimeTokenUsage.parse([
        "input_tokens": 350,
        "output_tokens": 200,
        "total_tokens": 550,
        "input_token_details": ["text_tokens": 100, "audio_tokens": 250, "cached_tokens": 50],
        "output_token_details": ["text_tokens": 50, "audio_tokens": 150]
    ], model: .mini))
    #expect(parsed.inputTokens == 350)
    #expect(parsed.outputTokens == 200)
    #expect(parsed.dollars > 0.005)

    try meter.check(.mini)
    meter.record(.mini, elapsed: .milliseconds(420), report: parsed)
    #expect(throws: Error.self) {
        try meter.check(.mini)
    }
    #expect(throws: Error.self) {
        try meter.check(CloudModel.luna)
    }
}

// MARK: - RealtimeHub Tool Routing & Safety Tests

private final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    init(_ initial: [String: String]) { self.values = initial }
    subscript(key: String) -> String? {
        get { lock.withLock { values[key] } }
        set { lock.withLock { values[key] = newValue } }
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func realtimeHubMixedHomeQueryAndControlWithRoomAliasAndClarification() async throws {
    let states = StateBox([
        "light.living": "off",
        "switch.bedroom_main": "off"
    ])
    let hub = try HomeHub(address: "http://127.0.0.1:8123", key: "test-ha-token") { request in
        let path = request.url?.path ?? ""
        if path.hasPrefix("/api/states/") {
            let entity = String(path.dropFirst("/api/states/".count))
            let state = states[entity] ?? "unavailable"
            let body = #"{"entity_id":"\#(entity)","state":"\#(state)","attributes":{}}"#
            return (Data(body.utf8), 200)
        }
        if path.hasPrefix("/api/services/"), let bodyData = request.httpBody,
           let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
           let entity = json["entity_id"] as? String {
            let next = path.hasSuffix("/turn_off") ? "off" : "on"
            states[entity] = next
            return (Data("[]".utf8), 200)
        }
        return (Data("{}".utf8), 404)
    }

    let controller = Controller()
    controller.bindings = try HomeBinding.parse("客厅灯=light.living\n床头开关右键=switch.bedroom_main\n关掉所有灯=iphone.关掉所有灯")
    controller.rooms = [.bedroom: "switch.bedroom_main"]
    controller.hub = hub

    let rtHub = controller.realtimeHub
    let instructions = rtHub.buildInstructions()
    #expect(instructions.contains("客厅灯"))
    #expect(instructions.contains("床头开关右键"))
    #expect(!instructions.contains("light.living"))
    #expect(!instructions.contains("switch.bedroom_main"))

    let turnID = UUID()
    // 1. Mixed query + control in one tool call, using room alias "卧室灯" -> switch.bedroom_main.
    let mixedArgs = #"""
    {"operations":[
      {"op":"status","device":"客厅灯"},
      {"op":"on","device":"卧室灯"}
    ]}
    """#
    let mixedOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "c1", name: "control_home", arguments: mixedArgs),
        turnID: turnID
    )
    let mixedJSON = try #require(JSONSerialization.jsonObject(with: Data(mixedOut.utf8)) as? [String: Any])
    #expect(mixedJSON["ok"] as? Bool == true)
    let results = try #require(mixedJSON["results"] as? [[String: Any]])
    #expect(results.count == 2)
    #expect((results[0]["detail"] as? String)?.contains("已关") == true)
    #expect((results[1]["detail"] as? String)?.contains("已核实") == true)
    #expect(states["switch.bedroom_main"] == "on")
    #expect(states["light.living"] == "off")

    // 2. Unknown device must NEVER mutate anything and must return candidate aliases for clarification.
    let unknownArgs = #"{"operations":[{"op":"on","device":"阳台吸顶灯"}]}"#
    let unknownOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "c2", name: "control_home", arguments: unknownArgs),
        turnID: turnID
    )
    let unknownJSON = try #require(JSONSerialization.jsonObject(with: Data(unknownOut.utf8)) as? [String: Any])
    #expect(unknownJSON["ok"] as? Bool == false)
    let candidates = try #require(unknownJSON["candidates"] as? [String])
    #expect(candidates.contains("客厅灯"))
    #expect(states["light.living"] == "off")

    // 3. Switch cannot be dimmed — must return clear error.
    let dimSwitchArgs = #"{"operations":[{"op":"brightness","device":"卧室灯","brightness":50}]}"#
    let dimOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "c3", name: "control_home", arguments: dimSwitchArgs),
        turnID: turnID
    )
    let dimJSON = try #require(JSONSerialization.jsonObject(with: Data(dimOut.utf8)) as? [String: Any])
    #expect(dimJSON["ok"] as? Bool == false)
    #expect((dimJSON["error"] as? String)?.contains("调光") == true)

    // 4. iPhone shortcut scene returns phone confirmation hint without calling HA.
    let phoneArgs = #"{"operations":[{"op":"scene","device":"关掉所有灯"}]}"#
    let phoneOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "c4", name: "control_home", arguments: phoneArgs),
        turnID: turnID
    )
    let phoneJSON = try #require(JSONSerialization.jsonObject(with: Data(phoneOut.utf8)) as? [String: Any])
    #expect(phoneJSON["ok"] as? Bool == true)
    let phoneResults = try #require(phoneJSON["results"] as? [[String: Any]])
    #expect(phoneResults.first?["requires_phone_confirmation"] as? Bool == true)
    #expect(phoneResults.first?["shortcut"] as? String == "关掉所有灯")
}

@MainActor @Test func realtimeHubSlowTaskChecksPermissionsAndMediaFastToolWorks() async throws {
    var recordedMedia = [ToolCall]()
    let controller = Controller(media: { call, _ in
        recordedMedia.append(call)
        return "已发送播放 / 暂停"
    })
    controller.desktopEnabled = false
    let rtHub = controller.realtimeHub
    let turnID = UUID()

    let mediaOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "m1", name: "media_control", arguments: #"{"action":"pause"}"#),
        turnID: turnID
    )
    let mediaJSON = try #require(JSONSerialization.jsonObject(with: Data(mediaOut.utf8)) as? [String: Any])
    #expect(mediaJSON["ok"] as? Bool == true)
    #expect(recordedMedia == [ToolCall(.pause)])

    // Slow desktop task must refuse gracefully when desktop control is disabled.
    let slowOut = await rtHub.runSingleTool(
        RealtimeFunctionCall(callID: "s1", name: "desktop_task", arguments: #"{"task":"tencent_play","argument":"三体"}"#),
        turnID: turnID
    )
    let slowJSON = try #require(JSONSerialization.jsonObject(with: Data(slowOut.utf8)) as? [String: Any])
    #expect(slowJSON["ok"] as? Bool == false)
    #expect((slowJSON["error"] as? String)?.contains("桌面控制") == true)
}

@MainActor @Test(.timeLimit(.minutes(1))) func realtimeCancelDropsStaleResponseAudioAndTranscript() async throws {
    let mock = MockRealtimeTransport()
    let session = RealtimeSession(
        model: .mini,
        voice: .marin,
        apiKey: "sk-test-cancel-isolation",
        instructions: "你是 Jarvis",
        tools: [],
        metered: false,
        transportFactory: { mock }
    )

    var receivedAudio = [String]()
    var receivedTranscripts = [String]()
    var completedIDs = [String]()
    session.onEvent = { event in
        switch event {
        case .outputAudioDelta(let rid, _): receivedAudio.append(rid)
        case .outputAudioTranscriptDelta(let rid, let d): receivedTranscripts.append("\(rid):\(d)")
        case .responseDone(let rid, let status, _, _):
            if status == "completed" { completedIDs.append(rid) }
        default: break
        }
    }

    try await session.ensureConnected()
    try await session.sendUserText("讲八大行星", createResponse: true)
    mock.push(#"{"type":"response.created","response":{"id":"resp_old"}}"#)
    mock.push(#"{"type":"response.output_audio.delta","response_id":"resp_old","delta":"AAAA"}"#)
    for _ in 0..<50 where receivedAudio.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

    // Interrupt immediately and start a new turn while stale packets from resp_old are still in flight.
    try await session.cancelResponse()
    try await session.sendUserText("地球是第几颗", createResponse: true)

    mock.push(#"{"type":"response.output_audio.delta","response_id":"resp_old","delta":"BBBB"}"#)
    mock.push(#"{"type":"response.output_audio_transcript.delta","response_id":"resp_old","delta":"水星最靠近太阳"}"#)
    mock.push(#"{"type":"response.done","response":{"id":"resp_old","status":"cancelled","output":[]}}"#)
    mock.push(#"{"type":"response.created","response":{"id":"resp_new"}}"#)
    mock.push(#"{"type":"response.output_audio.delta","response_id":"resp_new","delta":"CCCC"}"#)
    mock.push(#"{"type":"response.output_audio_transcript.delta","response_id":"resp_new","delta":"第三颗。"}"#)
    mock.push(#"{"type":"response.done","response":{"id":"resp_new","status":"completed","output":[]}}"#)

    for _ in 0..<50 where completedIDs.isEmpty { try await Task.sleep(for: .milliseconds(15)) }

    // Only the very first pre-cancel packet from resp_old should have been delivered; all post-cancel packets must be dropped.
    #expect(receivedAudio == ["resp_old", "resp_new"])
    #expect(receivedTranscripts == ["resp_new:第三颗。"])
    #expect(completedIDs == ["resp_new"])
    session.disconnect()
}

@MainActor @Test(.timeLimit(.minutes(1))) func realtimeBargeInRejectsLateASRAndAudio() async throws {
    let mock = MockRealtimeTransport()
    let controller = Controller(hub: nil)
    controller.realtimeHub = RealtimeHub(controller: controller, metered: false, transportFactory: { mock })
    controller.configureRealtime(enabled: true, model: .mini, voice: .marin, apiKey: "fixture")
    controller.start("127.0.0.1")
    defer { controller.stop() }
    for _ in 0..<100 where controller.pairing == nil { try await Task.sleep(for: .milliseconds(20)) }
    let phone = PersistentClient()
    defer { phone.disconnect() }
    var events = [StreamEvent]()
    var audio = [Data]()
    phone.onEvent = { events.append($0) }
    phone.onAudioDown = { audio.append($0) }
    phone.connect(to: try #require(controller.pairing))
    for _ in 0..<100 where phone.state != .connected { try await Task.sleep(for: .milliseconds(20)) }

    let old = UUID(), new = UUID()
    for id in [old, new] {
        phone.sendControl(.startTalk(turnID: id))
        phone.sendAudioUp(Data(repeating: 0, count: 1920))
        phone.sendControl(.commitTalk(turnID: id))
    }
    // The link processes ping after both commits, before either ASR result arrives.
    phone.sendControl(.ping)
    for _ in 0..<100 where !events.contains(.pong) { try await Task.sleep(for: .milliseconds(20)) }
    try #require(events.contains(.interrupted(turnID: old)))
    mock.push(#"{"type":"input_audio_buffer.committed","item_id":"old"}"#)
    mock.push(#"{"type":"response.created","response":{"id":"r1"}}"#)
    mock.push(#"{"type":"input_audio_buffer.committed","item_id":"new"}"#)
    mock.push(#"{"type":"response.created","response":{"id":"r2"}}"#)
    mock.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"old","transcript":"旧指令"}"#)
    mock.push(#"{"type":"response.output_audio.delta","response_id":"r1","delta":"AAAA"}"#)
    mock.push(#"{"type":"response.done","response":{"id":"r1","status":"cancelled","output":[]}}"#)
    mock.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"new","transcript":"新指令"}"#)
    mock.push(#"{"type":"response.output_audio.delta","response_id":"r2","delta":"AQI="}"#)
    mock.push(#"{"type":"response.done","response":{"id":"r2","status":"completed","output":[]}}"#)
    for _ in 0..<100 where !events.contains(where: { if case .turnDone = $0 { return true }; return false }) {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(audio == [Data([1, 2])])
    let transcripts = events.filter { if case .userTranscript = $0 { return true }; return false }
    #expect(transcripts == [.userTranscript(turnID: new, text: "新指令", isFinal: true)])
    #expect(events.contains { if case .turnDone(let id, _) = $0 { return id == new }; return false })
}

@MainActor @Test func realtimeSummaryBackfillsLateUserTranscript() {
    let session = RealtimeSession(
        model: .mini,
        voice: .marin,
        apiKey: "sk-test-summary",
        instructions: "你是 Jarvis",
        metered: false
    )
    let id = UUID()
    session.recordSummary(turnID: id, user: "语音指令", assistant: "观影暗号已改为银河。")
    #expect(session.recentSummaries.last?.user == "语音指令")

    session.updateSummaryUser(turnID: id, user: "把观影暗号改成银河")
    #expect(session.recentSummaries.count == 1)
    #expect(session.recentSummaries.last?.user == "把观影暗号改成银河")
    #expect(session.recentSummaries.last?.assistant == "观影暗号已改为银河。")
}

