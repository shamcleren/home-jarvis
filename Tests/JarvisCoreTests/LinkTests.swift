import Testing
import Foundation
@testable import JarvisLink

@MainActor @Test(.timeLimit(.minutes(1))) func encryptedRoundTrip() async throws {
    let server = Remote(), phone = Client()
    defer { server.stop() }
    var pairing: Pairing?
    var received = 0
    let pcm = Data(repeating: 23, count: 384000)
    try server.start(host: "127.0.0.1") { pairing = $0 } handle: { request in
        received += 1
        guard case .audio(let actual) = request, actual == pcm else { return Feedback("错误") }
        return Feedback("收到")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)
    let reply = await withCheckedContinuation { c in
        phone.send(.audio(pcm), to: pair) { c.resume(returning: $0) }
    }
    #expect(reply?.message == "收到")
    let wrong = Pairing(host: pair.host, port: pair.port, key: Data(repeating: 0, count: 32))
    let rejected = await withCheckedContinuation { c in
        phone.send(.audio(pcm), to: wrong) { c.resume(returning: $0) }
    }
    #expect(rejected == nil)
    #expect(received == 1)
}

@MainActor @Test(.timeLimit(.minutes(1))) func persistentFrameBidirectionalAndCoexistsWithShortRequests() async throws {
    let server = Remote()
    defer { server.stop() }
    let turnID = UUID()
    let upChunk = Data((0..<1920).map { UInt8($0 & 0xff) })
    let downChunk = Data((0..<960).map { UInt8(($0 * 3) & 0xff) })

    var serverFrames = [StreamFrame]()
    server.realtimeSession = { link in
        link.send(.ready(model: "gpt-realtime-2.1-mini", realtimeEnabled: true))
        for await frame in link.incoming {
            serverFrames.append(frame)
            if frame.kind == .audioUp {
                link.sendAudioDown(downChunk)
            } else if frame.kind == .control, case .commitTalk(let id) = frame.decodeControl() {
                link.send(.userTranscript(turnID: id, text: "客厅灯开着吗", isFinal: true))
                link.send(.assistantTranscriptDelta(turnID: id, delta: "客厅灯"))
                link.send(.assistantTranscriptDelta(turnID: id, delta: "现在是关着的。"))
                link.send(.assistantAudioDone(turnID: id))
                link.send(.turnDone(turnID: id, feedback: Feedback("客厅灯现在是关着的。", answer: "客厅灯现在是关着的。")))
            }
        }
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1") { pairing = $0 } handle: { request in
        if case .ping = request { return Feedback("已连接") }
        return Feedback("其他")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)

    let client = PersistentClient()
    defer { client.disconnect() }
    var events = [StreamEvent]()
    var audioDownReceived = [Data]()
    client.onEvent = { events.append($0) }
    client.onAudioDown = { audioDownReceived.append($0) }
    client.connect(to: pair)

    for _ in 0..<60 where !events.contains(.ready(model: "gpt-realtime-2.1-mini", realtimeEnabled: true)) {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(client.state == .connected)

    // Verify short-lived request coexists while persistent session is open.
    let shortClient = Client()
    let pingReply = await withCheckedContinuation { c in
        shortClient.send(.ping, to: pair) { c.resume(returning: $0) }
    }
    #expect(pingReply?.message == "已连接")

    // Verify strict FIFO order: startTalk -> audioUp -> commitTalk + heartbeat ping/pong.
    client.sendControl(.ping)
    client.sendControl(.startTalk(turnID: turnID))
    client.sendAudioUp(upChunk)
    client.sendControl(.commitTalk(turnID: turnID))

    for _ in 0..<80 where !events.contains(where: { if case .turnDone = $0 { return true }; return false }) {
        try await Task.sleep(for: .milliseconds(30))
    }

    #expect(events.contains(.pong))
    #expect(audioDownReceived == [downChunk])
    #expect(serverFrames.count == 3)
    #expect(serverFrames[0].decodeControl() == .startTalk(turnID: turnID))
    #expect(serverFrames[1] == .audioUp(upChunk))
    #expect(serverFrames[2].decodeControl() == .commitTalk(turnID: turnID))
    #expect(events.contains(.userTranscript(turnID: turnID, text: "客厅灯开着吗", isFinal: true)))
    #expect(events.contains(.assistantTranscriptDelta(turnID: turnID, delta: "客厅灯")))
    #expect(events.contains(.assistantTranscriptDelta(turnID: turnID, delta: "现在是关着的。")))
    #expect(events.contains(.assistantAudioDone(turnID: turnID)))
}

@MainActor @Test(.timeLimit(.minutes(1))) func persistentClientReconnectsAfterServerDrop() async throws {
    let key = Remote.newKey()
    let server = Remote()
    defer { server.stop() }
    var sessionCount = 0
    var activeLink: RealtimeLink?
    server.realtimeSession = { link in
        sessionCount += 1
        activeLink = link
        link.send(.ready(model: "gpt-realtime-2.1-mini", realtimeEnabled: true))
        for await _ in link.incoming {}
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: key) { pairing = $0 } handle: { _, _ in Feedback("ok") }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)

    let client = PersistentClient()
    defer { client.disconnect() }
    client.reconnectBaseDelay = .milliseconds(80)
    client.reconnectMaxDelay = .milliseconds(250)
    var readyCount = 0
    client.onEvent = {
        if case .ready = $0 { readyCount += 1 }
    }
    client.connect(to: pair)

    for _ in 0..<60 where readyCount < 1 { try await Task.sleep(for: .milliseconds(30)) }
    #expect(readyCount == 1)
    #expect(sessionCount == 1)

    // Force close server-side link and verify automatic reconnect.
    activeLink?.close()

    for _ in 0..<80 where readyCount < 2 { try await Task.sleep(for: .milliseconds(40)) }
    #expect(readyCount >= 2)
    #expect(sessionCount >= 2)
    #expect(client.state == .connected)
}

@MainActor @Test(.timeLimit(.minutes(1))) func persistentClientBuffersFramesAndIgnoresReconnectWhileConnecting() async throws {
    let key = Remote.newKey()
    let server = Remote()
    defer { server.stop() }
    var sessionCount = 0
    var received: [String] = []
    server.realtimeSession = { link in
        sessionCount += 1
        link.send(.ready(model: "gpt-realtime-2.1-mini", realtimeEnabled: true))
        for await frame in link.incoming {
            if frame.kind == .audioUp {
                received.append("audio:\(frame.payload.count)")
            } else if frame.kind == .control, let ctrl = frame.decodeControl() {
                switch ctrl {
                case .startTalk(let id):
                    received.append("start:\(id.uuidString)")
                case .commitTalk(let id):
                    received.append("commit:\(id.uuidString)")
                    link.send(.turnDone(turnID: id, feedback: Feedback("ok")))
                default:
                    break
                }
            }
        }
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: key) { pairing = $0 } handle: { _, _ in Feedback("ok") }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)

    let client = PersistentClient()
    defer { client.disconnect() }
    var turnCompleted = false
    client.onEvent = {
        if case .turnDone = $0 { turnCompleted = true }
    }

    // Start connecting, repeatedly call reconnectNow() while connecting, and immediately send talk + audio frames.
    client.connect(to: pair)
    #expect(client.state == .connecting)
    client.reconnectNow()
    client.reconnectNow()

    let turnID = UUID()
    client.sendControl(.startTalk(turnID: turnID))
    client.sendAudioUp(Data(repeating: 0x11, count: 960))
    client.sendAudioUp(Data(repeating: 0x22, count: 960))
    client.sendControl(.commitTalk(turnID: turnID))

    for _ in 0..<100 where !turnCompleted { try await Task.sleep(for: .milliseconds(30)) }
    #expect(turnCompleted)
    #expect(sessionCount == 1)
    #expect(received == [
        "start:\(turnID.uuidString)",
        "audio:960",
        "audio:960",
        "commit:\(turnID.uuidString)",
    ])
}

@MainActor @Test(.timeLimit(.minutes(1))) func persistentClientSuspendAndResumeFromBackground() async throws {
    let key = Remote.newKey()
    let server = Remote()
    defer { server.stop() }
    var sessionCount = 0
    server.realtimeSession = { link in
        sessionCount += 1
        link.send(.ready(model: "gpt-realtime-2.1-mini", realtimeEnabled: true))
        for await _ in link.incoming {}
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: key) { pairing = $0 } handle: { _, _ in Feedback("ok") }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)

    let client = PersistentClient()
    defer { client.disconnect() }
    var readyCount = 0
    client.onEvent = {
        if case .ready = $0 { readyCount += 1 }
    }

    client.connect(to: pair)
    for _ in 0..<60 where readyCount < 1 { try await Task.sleep(for: .milliseconds(30)) }
    #expect(client.state == .connected)

    client.suspendForBackground()
    #expect(client.state == .disconnected)
    try await Task.sleep(for: .milliseconds(150))
    #expect(client.state == .disconnected)

    client.resumeFromBackground()
    for _ in 0..<60 where readyCount < 2 { try await Task.sleep(for: .milliseconds(30)) }
    #expect(client.state == .connected)
    #expect(sessionCount == 2)
}

@Test func timelineStreamingUpdatesByTurnID() {
    var timeline = Timeline()
    let id = UUID()
    timeline.beginTurn(id: id, request: "正在听…")
    #expect(timeline.turns.count == 1)
    #expect(timeline.turns[0].id == id)
    #expect(timeline.turns[0].stage == "我在听…")

    timeline.updateUserTranscript(id: id, text: "帮我查一下客厅灯")
    #expect(timeline.turns[0].request == "帮我查一下客厅灯")

    timeline.recordToolStatus(id: id, label: "查询客厅灯", activity: .looking, completed: false)
    #expect(timeline.turns[0].stage == "查询客厅灯")
    #expect(timeline.turns[0].actions.isEmpty)

    timeline.recordToolStatus(id: id, label: "客厅灯已关", activity: .looking, completed: true)
    #expect(timeline.turns[0].actions == ["客厅灯已关"])

    timeline.appendAssistantDelta(id: id, delta: "客厅灯")
    timeline.appendAssistantDelta(id: id, delta: "现在关着。")
    #expect(timeline.turns[0].answer == "客厅灯现在关着。")

    timeline.finishTurn(id: id, feedback: Feedback("客厅灯现在关着。", provider: "GPT Realtime 2.1 Mini", usage: "100 入 / 50 出"))
    #expect(timeline.turns[0].stage == nil)
    #expect(timeline.turns[0].activity == nil)
    #expect(timeline.turns[0].answer == "客厅灯现在关着。")
    #expect(timeline.turns[0].actions == ["客厅灯已关"])
    #expect(timeline.turns[0].provider == "GPT Realtime 2.1 Mini")
    #expect(timeline.turns[0].usage == "100 入 / 50 出")
}

@Test @MainActor func pairingRemoteHostValidationAndBackwardCompatibility() throws {
    // Legacy pairing JSON without remoteHost/memberName decodes cleanly
    let key = Remote.newKey()
    let legacyJSON = """
    {"host":"192.168.1.10","port":8788,"key":"\(key.base64EncodedString())"}
    """
    let legacy = try JSONDecoder().decode(Pairing.self, from: Data(legacyJSON.utf8))
    #expect(legacy.host == "192.168.1.10")
    #expect(legacy.port == 8788)
    #expect(legacy.remoteHost == nil)
    #expect(legacy.memberName == nil)

    // Tailscale IPv4 CGNAT validation (100.64.0.0/10)
    #expect(Pairing.isTailscaleIPv4("100.64.0.1"))
    #expect(Pairing.isTailscaleIPv4("100.100.100.100"))
    #expect(Pairing.isTailscaleIPv4("100.127.255.254"))
    #expect(!Pairing.isTailscaleIPv4("100.63.255.255"))
    #expect(!Pairing.isTailscaleIPv4("100.128.0.1"))
    #expect(!Pairing.isTailscaleIPv4("192.168.1.1"))

    // Valid remote host (Tailscale IPv4, MagicDNS, or domain)
    #expect(Pairing.isValidRemoteHost("100.88.12.34"))
    #expect(Pairing.isValidRemoteHost("mac-mini.tail12345.ts.net"))
    #expect(!Pairing.isValidRemoteHost(""))
    #expect(!Pairing.isValidRemoteHost("bad host"))
    #expect(!Pairing.isValidRemoteHost("https://example.com"))

    // Full pairing round-trip with remoteHost & memberName
    let full = Pairing(host: "192.168.1.10", port: 8788, key: key, remoteHost: "100.88.12.34", memberName: "爸爸")
    let decoded = try JSONDecoder().decode(Pairing.self, from: JSONEncoder().encode(full))
    #expect(decoded == full)
}

@Test @MainActor func persistentClientFallsBackToRemoteHostWhenLANUnreachable() async throws {
    let server = Remote()
    defer { server.stop() }
    var serverReady = false
    server.realtimeSession = { link in
        serverReady = true
        link.send(.ready(model: "test", realtimeEnabled: true))
        for await _ in link.incoming { break }
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: Remote.newKey()) { pairing = $0 } handle: { _, _ in
        Feedback("ok")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(20)) }
    let realPair = try #require(pairing)

    // Simulate unreachable LAN host (192.0.2.1 TEST-NET-1) with reachable remoteHost (127.0.0.1)
    let dualPair = Pairing(host: "192.0.2.1", port: realPair.port, key: realPair.key, remoteHost: "127.0.0.1")

    let client = PersistentClient()
    client.lanProbeTimeout = .milliseconds(250)
    client.remoteProbeTimeout = .seconds(3)
    defer { client.disconnect() }

    var gotReady = false
    var observedRoutes = [PersistentClient.Route]()
    client.onRouteChange = { observedRoutes.append($0) }
    client.onEvent = {
        if case .ready = $0 { gotReady = true }
    }

    client.connect(to: dualPair)
    for _ in 0..<100 where !gotReady { try await Task.sleep(for: .milliseconds(30)) }

    #expect(gotReady)
    #expect(serverReady)
    #expect(client.state == .connected)
    #expect(client.activeRoute == .remote)
    #expect(observedRoutes.contains(.remote))
}

@Test @MainActor func shortClientFallsBackToRemoteHostWhenLANUnreachable() async throws {
    let server = Remote()
    defer { server.stop() }
    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: Remote.newKey()) { pairing = $0 } handle: { request, _ in
        if case .ping = request { return Feedback("已连接") }
        return Feedback("收到")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(20)) }
    let realPair = try #require(pairing)

    // Unreachable LAN host + reachable remoteHost
    let dualPair = Pairing(host: "192.0.2.1", port: realPair.port, key: realPair.key, remoteHost: "127.0.0.1")
    let client = Client()
    client.lanConnectTimeout = .milliseconds(250)
    client.lanWaitingFallbackDelay = .milliseconds(100)
    client.remoteConnectTimeout = .seconds(3)

    let reply = await withCheckedContinuation { c in
        client.send(.ping, to: dualPair) { c.resume(returning: $0) }
    }
    #expect(reply?.message == "已连接")
    #expect(client.lastUsedRoute == .remote)
    #expect(client.failure == nil)
}

@Test @MainActor func persistentClientFastFallbacksToRemoteOnWaitingState() async throws {
    let server = Remote()
    defer { server.stop() }
    var readySent = false
    server.realtimeSession = { link in
        readySent = true
        link.send(.ready(model: "fast-fallback", realtimeEnabled: false, localVoiceEnabled: true))
        for await _ in link.incoming { break }
    }

    var pairing: Pairing?
    try server.start(host: "127.0.0.1", port: 0, key: Remote.newKey()) { pairing = $0 } handle: { _, _ in
        Feedback("ok")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(20)) }
    let realPair = try #require(pairing)

    // Give LAN probe a long timeout (5s) so ONLY the 80ms `.waiting` fast-fallback can complete quickly.
    let dualPair = Pairing(host: "192.0.2.1", port: realPair.port, key: realPair.key, remoteHost: "127.0.0.1")
    let client = PersistentClient()
    client.lanProbeTimeout = .seconds(5)
    client.lanWaitingFallbackDelay = .milliseconds(80)
    client.remoteProbeTimeout = .seconds(3)
    defer { client.disconnect() }

    var gotReady = false
    client.onEvent = {
        if case .ready = $0 { gotReady = true }
    }

    let start = ContinuousClock.now
    client.connect(to: dualPair)
    #expect(client.state == .connecting)
    #expect(client.activeRoute == .lan)
    client.triggerWaitingStateForTesting()

    for _ in 0..<80 where !gotReady { try await Task.sleep(for: .milliseconds(25)) }
    let elapsed = start.duration(to: .now)

    #expect(gotReady)
    #expect(readySent)
    #expect(client.state == .connected)
    #expect(client.activeRoute == .remote)
    #expect(elapsed < .seconds(2))
}

@Test func streamControlIdentifyAndTextTurnSpeakReplyBackwardCompatibility() throws {
    let turnID = UUID()

    // 1. Legacy textTurn JSON without `speakReply` decodes cleanly with `speakReply == false`
    let legacyTextJSON = """
    {"textTurn":{"turnID":"\(turnID.uuidString)","text":"客厅灯开着吗"}}
    """
    let decodedLegacy = try JSONDecoder().decode(StreamControl.self, from: Data(legacyTextJSON.utf8))
    #expect(decodedLegacy == .textTurn(turnID: turnID, text: "客厅灯开着吗", speakReply: false))

    // 2. textTurn with speakReply: true round-trips cleanly
    let spokenControl = StreamControl.textTurn(turnID: turnID, text: "现在几点了", speakReply: true)
    let encodedSpoken = try StreamFrame.control(spokenControl).encode()
    let parsedSpoken = try #require(StreamFrame(wireData: encodedSpoken)?.decodeControl())
    #expect(parsedSpoken == spokenControl)

    // 3. identify control frame round-trips cleanly (full and partial nil)
    let fullID = StreamControl.identify(memberName: "小明", deviceID: "dev-uuid-1")
    let decodedFullID = try #require(StreamFrame(wireData: try StreamFrame.control(fullID).encode())?.decodeControl())
    #expect(decodedFullID == fullID)

    let partialIDJSON = """
    {"identify":{"memberName":"妈妈"}}
    """
    let decodedPartialID = try JSONDecoder().decode(StreamControl.self, from: Data(partialIDJSON.utf8))
    #expect(decodedPartialID == .identify(memberName: "妈妈", deviceID: nil))

    let emptyIDJSON = """
    {"identify":{}}
    """
    let decodedEmptyID = try JSONDecoder().decode(StreamControl.self, from: Data(emptyIDJSON.utf8))
    #expect(decodedEmptyID == .identify(memberName: nil, deviceID: nil))
}


