import Foundation

// MARK: - Models, Voices & Protocol Types

public enum RealtimeModel: String, CaseIterable, Codable, Sendable {
    case mini = "gpt-realtime-2.1-mini"
    case full = "gpt-realtime-2.1"

    public var label: String {
        switch self {
        case .mini: "GPT Realtime 2.1 Mini"
        case .full: "GPT Realtime 2.1"
        }
    }

    public var endpoint: URL {
        URL(string: "wss://api.openai.com/v1/realtime?model=\(rawValue)")!
    }

    public struct Rates: Sendable {
        public let inputText: Double
        public let cachedText: Double
        public let inputAudio: Double
        public let cachedAudio: Double
        public let outputText: Double
        public let outputAudio: Double
    }

    /// Estimated list prices per million tokens for local accounting.
    public var ratesPerMillion: Rates {
        switch self {
        case .mini:
            Rates(inputText: 0.60, cachedText: 0.06, inputAudio: 10.00, cachedAudio: 0.30, outputText: 2.40, outputAudio: 20.00)
        case .full:
            Rates(inputText: 4.00, cachedText: 0.40, inputAudio: 32.00, cachedAudio: 0.40, outputText: 16.00, outputAudio: 64.00)
        }
    }
}

public enum RealtimeVoice: String, CaseIterable, Codable, Sendable {
    case marin, cedar, alloy, coral, sage, shimmer, ash, verse

    public var label: String {
        switch self {
        case .marin: "Marin（默认）"
        case .cedar: "Cedar"
        case .alloy: "Alloy"
        case .coral: "Coral"
        case .sage: "Sage"
        case .shimmer: "Shimmer"
        case .ash: "Ash"
        case .verse: "Verse"
        }
    }
}

public struct RealtimeTool: Sendable, Equatable {
    public let name: String
    public let description: String
    /// Encoded JSON Schema object for tool `parameters`.
    public let parametersJSON: Data

    public init(name: String, description: String, parameters: [String: Any]) throws {
        self.name = name
        self.description = description
        self.parametersJSON = try JSONSerialization.data(withJSONObject: parameters)
    }

    public func dictionary() -> [String: Any] {
        let params = (try? JSONSerialization.jsonObject(with: parametersJSON) as? [String: Any]) ?? ["type": "object", "properties": [:]]
        return [
            "type": "function",
            "name": name,
            "description": description,
            "parameters": params
        ]
    }
}

public struct RealtimeFunctionCall: Equatable, Sendable {
    public let callID: String
    public let name: String
    public let arguments: String

    public init(callID: String, name: String, arguments: String) {
        self.callID = callID
        self.name = name
        self.arguments = arguments
    }
}

public struct RealtimeTurnSummary: Equatable, Sendable {
    public let turnID: UUID?
    public var user: String
    public var assistant: String

    public init(turnID: UUID? = nil, user: String, assistant: String) {
        self.turnID = turnID
        self.user = user
        self.assistant = assistant
    }
}

public enum RealtimeEvent: Equatable, Sendable {
    case sessionCreated(sessionID: String)
    case sessionUpdated
    case responseCreated(responseID: String)
    case inputAudioCommitted(itemID: String)
    case inputAudioTranscriptionDelta(itemID: String, delta: String)
    case inputAudioTranscriptionCompleted(itemID: String, transcript: String)
    case outputAudioDelta(responseID: String, pcm: Data)
    case outputAudioDone(responseID: String)
    case outputAudioTranscriptDelta(responseID: String, delta: String)
    case outputAudioTranscriptDone(responseID: String, transcript: String)
    case functionCallArgumentsDone(RealtimeFunctionCall)
    case responseDone(responseID: String, status: String, functionCalls: [RealtimeFunctionCall], usage: RealtimeTokenUsage?)
    case error(code: String?, message: String)
    case disconnected(reason: String?)
}

// MARK: - Transport Abstraction

public protocol RealtimeTransport: Sendable {
    func connect(request: URLRequest) async throws
    func send(text: String) async throws
    func receive() async throws -> String
    func close()
}

/// Native URLSessionWebSocketTask transport.
/// Explicitly cancels the WebSocket task on task cancellation because `receive()` does not unblock automatically.
public final class URLSessionRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 0
        return URLSession(configuration: config, delegate: NoCloudRedirect(), delegateQueue: nil)
    }()

    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?

    public init() {}

    public func connect(request: URLRequest) async throws {
        close()
        let ws = Self.session.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        lock.withLock { self.task = ws }
        ws.resume()
    }

    private func currentTask() -> URLSessionWebSocketTask? {
        lock.withLock { task }
    }

    public func send(text: String) async throws {
        guard let ws = currentTask() else {
            throw Problem.message("Realtime 连接已断开")
        }
        try await withTaskCancellationHandler {
            try await ws.send(.string(text))
        } onCancel: {
            ws.cancel(with: .goingAway, reason: nil)
        }
    }

    public func receive() async throws -> String {
        guard let ws = currentTask() else {
            throw Problem.message("Realtime 连接已断开")
        }
        return try await withTaskCancellationHandler {
            let message = try await ws.receive()
            switch message {
            case .string(let text):
                return text
            case .data(let data):
                return String(decoding: data, as: UTF8.self)
            @unknown default:
                throw Problem.message("Realtime 收到未知消息帧")
            }
        } onCancel: {
            ws.cancel(with: .goingAway, reason: nil)
        }
    }

    public func close() {
        lock.lock()
        let old = task
        task = nil
        lock.unlock()
        old?.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - GA Protocol Wire Builder & Parser

public enum RealtimeWire {
    public static func handshakeRequest(model: RealtimeModel, apiKey: String) throws -> URLRequest {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            throw Problem.message("请在大脑设置中填写有效的 OpenAI API Key")
        }
        var request = URLRequest(url: model.endpoint, timeoutInterval: 15)
        request.setValue("Bearer " + trimmed, forHTTPHeaderField: "Authorization")
        // GA protocol must NOT send legacy OpenAI-Beta header.
        return request
    }

    public static func sessionUpdateJSON(instructions: String, voice: RealtimeVoice, tools: [RealtimeTool]) throws -> String {
        let session: [String: Any] = [
            "type": "realtime",
            "output_modalities": ["audio"],
            "instructions": instructions,
            "audio": [
                "input": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "transcription": ["model": "gpt-4o-mini-transcribe", "language": "zh"],
                    "turn_detection": NSNull()
                ] as [String: Any],
                "output": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "voice": voice.rawValue
                ] as [String: Any]
            ] as [String: Any],
            "tools": tools.map { $0.dictionary() },
            "tool_choice": "auto"
        ]
        return try encode(["type": "session.update", "session": session])
    }

    public static func appendAudioJSON(_ pcm: Data) throws -> String {
        try encode([
            "type": "input_audio_buffer.append",
            "audio": pcm.base64EncodedString()
        ])
    }

    public static func commitAudioJSON() throws -> String {
        try encode(["type": "input_audio_buffer.commit"])
    }

    public static func clearAudioJSON() throws -> String {
        try encode(["type": "input_audio_buffer.clear"])
    }

    public static func createResponseJSON() throws -> String {
        try encode(["type": "response.create"])
    }

    public static func cancelResponseJSON() throws -> String {
        try encode(["type": "response.cancel"])
    }

    public static func userTextItemJSON(_ text: String) throws -> String {
        try encode([
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": text]]
            ] as [String: Any]
        ])
    }

    public static func assistantTextItemJSON(_ text: String) throws -> String {
        try encode([
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "assistant",
                "content": [["type": "output_text", "text": text]]
            ] as [String: Any]
        ])
    }

    public static func functionCallOutputJSON(callID: String, output: String) throws -> String {
        try encode([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callID,
                "output": output
            ] as [String: Any]
        ])
    }

    private static func encode(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    /// Parses a raw server JSON message into a strongly typed `RealtimeEvent`.
    /// Returns `nil` for informational/unhandled server events.
    public static func parseServerEvent(_ text: String, model: RealtimeModel) -> RealtimeEvent? {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String else { return nil }

        switch type {
        case "session.created":
            let session = root["session"] as? [String: Any]
            return .sessionCreated(sessionID: session?["id"] as? String ?? "")

        case "session.updated":
            return .sessionUpdated

        case "response.created":
            let response = root["response"] as? [String: Any]
            return .responseCreated(responseID: response?["id"] as? String ?? "")

        case "input_audio_buffer.committed":
            guard let id = root["item_id"] as? String, !id.isEmpty else { return nil }
            return .inputAudioCommitted(itemID: id)

        case "conversation.item.input_audio_transcription.delta":
            let itemID = root["item_id"] as? String ?? ""
            let delta = root["delta"] as? String ?? ""
            return .inputAudioTranscriptionDelta(itemID: itemID, delta: delta)

        case "conversation.item.input_audio_transcription.completed":
            let itemID = root["item_id"] as? String ?? ""
            let transcript = (root["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .inputAudioTranscriptionCompleted(itemID: itemID, transcript: transcript)

        case "response.output_audio.delta":
            let responseID = root["response_id"] as? String ?? ""
            guard let b64 = root["delta"] as? String, let pcm = Data(base64Encoded: b64) else { return nil }
            return .outputAudioDelta(responseID: responseID, pcm: pcm)

        case "response.output_audio.done":
            let responseID = root["response_id"] as? String ?? ""
            return .outputAudioDone(responseID: responseID)

        case "response.output_audio_transcript.delta":
            let responseID = root["response_id"] as? String ?? ""
            let delta = root["delta"] as? String ?? ""
            return .outputAudioTranscriptDelta(responseID: responseID, delta: delta)

        case "response.output_audio_transcript.done":
            let responseID = root["response_id"] as? String ?? ""
            let transcript = root["transcript"] as? String ?? ""
            return .outputAudioTranscriptDone(responseID: responseID, transcript: transcript)

        case "response.function_call_arguments.done":
            guard let callID = root["call_id"] as? String,
                  let name = root["name"] as? String else { return nil }
            let args = root["arguments"] as? String ?? "{}"
            return .functionCallArgumentsDone(RealtimeFunctionCall(callID: callID, name: name, arguments: args))

        case "response.done":
            let response = root["response"] as? [String: Any] ?? [:]
            let responseID = response["id"] as? String ?? ""
            let status = response["status"] as? String ?? "completed"
            var calls = [RealtimeFunctionCall]()
            if let outputs = response["output"] as? [[String: Any]] {
                for item in outputs where item["type"] as? String == "function_call" {
                    if let callID = item["call_id"] as? String, let name = item["name"] as? String {
                        let args = item["arguments"] as? String ?? "{}"
                        calls.append(RealtimeFunctionCall(callID: callID, name: name, arguments: args))
                    }
                }
            }
            let usage = (response["usage"] as? [String: Any]).flatMap { RealtimeTokenUsage.parse($0, model: model) }
            return .responseDone(responseID: responseID, status: status, functionCalls: calls, usage: usage)

        case "error":
            let err = root["error"] as? [String: Any]
            let code = err?["code"] as? String
            let message = err?["message"] as? String ?? "Realtime 服务返回未知错误"
            return .error(code: code, message: message)

        default:
            return nil
        }
    }
}

// MARK: - RealtimeSession

@MainActor
public final class RealtimeSession {
    public private(set) var model: RealtimeModel
    public private(set) var voice: RealtimeVoice
    private var apiKey: String
    private var instructions: String
    private var tools: [RealtimeTool]
    private let idleTimeout: Duration
    private let metered: Bool
    private let usageMeter: UsageMeter
    private let transportFactory: @Sendable () -> any RealtimeTransport

    private var transport: (any RealtimeTransport)?
    private var receiveTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var responseStartedAt: ContinuousClock.Instant?
    private var activeResponseID: String?
    private var cancelledResponseIDs = Set<String>()
    private var discardNextCreatedCount = 0
    private var pendingCallsByResponse = [String: [RealtimeFunctionCall]]()
    private var unkeyedPendingCalls = [RealtimeFunctionCall]()

    public private(set) var isConnected = false
    public private(set) var isDormant = false
    public private(set) var recentSummaries: [RealtimeTurnSummary] = []

    public var onEvent: (@MainActor @Sendable (RealtimeEvent) -> Void)?

    public init(
        model: RealtimeModel = .mini,
        voice: RealtimeVoice = .marin,
        apiKey: String,
        instructions: String,
        tools: [RealtimeTool] = [],
        idleTimeout: Duration = .seconds(105),
        metered: Bool = true,
        usageMeter: UsageMeter = .shared,
        transportFactory: @escaping @Sendable () -> any RealtimeTransport = { URLSessionRealtimeTransport() }
    ) {
        self.model = model
        self.voice = voice
        self.apiKey = apiKey
        self.instructions = instructions
        self.tools = tools
        self.idleTimeout = idleTimeout
        self.metered = metered
        self.usageMeter = usageMeter
        self.transportFactory = transportFactory
    }

    public func ensureConnected() async throws {
        cancelIdleTimer()
        if isConnected, transport != nil { return }
        if metered { try usageMeter.check(model) }
        let request = try RealtimeWire.handshakeRequest(model: model, apiKey: apiKey)
        let ws = transportFactory()
        try await ws.connect(request: request)
        transport = ws
        isConnected = true
        isDormant = false
        pendingCallsByResponse.removeAll()
        unkeyedPendingCalls.removeAll()

        startReceiveLoop(ws)

        do {
            let update = try RealtimeWire.sessionUpdateJSON(instructions: instructions, voice: voice, tools: tools)
            try await ws.send(text: update)

            // On wake from dormancy or reconnect, inject up to 4 concise text turns only (no audio token replay).
            for turn in recentSummaries.suffix(4) {
                if !turn.user.isEmpty {
                    try await ws.send(text: RealtimeWire.userTextItemJSON(turn.user))
                }
                if !turn.assistant.isEmpty {
                    try await ws.send(text: RealtimeWire.assistantTextItemJSON(turn.assistant))
                }
            }
        } catch {
            teardown(dormant: false, notifyReason: error.localizedDescription)
            throw error
        }
    }

    public func updateSession(model: RealtimeModel? = nil, voice: RealtimeVoice? = nil,
                              apiKey: String? = nil, instructions: String? = nil,
                              tools: [RealtimeTool]? = nil) async throws {
        let modelChanged = (model != nil && model != self.model) || (apiKey != nil && apiKey != self.apiKey)
        if let model { self.model = model }
        if let voice { self.voice = voice }
        if let apiKey { self.apiKey = apiKey }
        if let instructions { self.instructions = instructions }
        if let tools { self.tools = tools }

        if modelChanged {
            disconnect()
            return
        }
        guard isConnected, let ws = transport else { return }
        let update = try RealtimeWire.sessionUpdateJSON(instructions: self.instructions, voice: self.voice, tools: self.tools)
        try await ws.send(text: update)
    }

    public func appendAudio(_ pcm: Data) async throws {
        guard !pcm.isEmpty else { return }
        cancelIdleTimer()
        try await ensureConnected()
        guard let ws = transport else { throw Problem.message("Realtime 连接不可用") }
        try await ws.send(text: RealtimeWire.appendAudioJSON(pcm))
    }

    public func commitAudioAndCreateResponse() async throws {
        cancelIdleTimer()
        if metered { try usageMeter.check(model) }
        try await ensureConnected()
        guard let ws = transport else { throw Problem.message("Realtime 连接不可用") }
        responseStartedAt = .now
        try await ws.send(text: RealtimeWire.commitAudioJSON())
        try await ws.send(text: RealtimeWire.createResponseJSON())
    }

    public func clearAudioBuffer() async throws {
        guard isConnected, let ws = transport else { return }
        try await ws.send(text: RealtimeWire.clearAudioJSON())
        armIdleTimer()
    }

    public func cancelResponse() async throws {
        if let activeID = activeResponseID, !activeID.isEmpty {
            cancelledResponseIDs.insert(activeID)
            activeResponseID = nil
        } else if responseStartedAt != nil {
            // `response.cancel` fired before `response.created` arrived from server.
            discardNextCreatedCount += 1
        }
        unkeyedPendingCalls.removeAll()
        guard isConnected, let ws = transport else { return }
        try await ws.send(text: RealtimeWire.cancelResponseJSON())
    }

    public func sendUserText(_ text: String, createResponse: Bool = true) async throws {
        cancelIdleTimer()
        if metered { try usageMeter.check(model) }
        try await ensureConnected()
        guard let ws = transport else { throw Problem.message("Realtime 连接不可用") }
        try await ws.send(text: RealtimeWire.userTextItemJSON(text))
        if createResponse {
            responseStartedAt = .now
            try await ws.send(text: RealtimeWire.createResponseJSON())
        }
    }

    public func submitFunctionCallOutputs(_ outputs: [(callID: String, output: String)], createResponse: Bool = true) async throws {
        cancelIdleTimer()
        if metered && createResponse { try usageMeter.check(model) }
        try await ensureConnected()
        guard let ws = transport else { throw Problem.message("Realtime 连接不可用") }
        for item in outputs {
            try await ws.send(text: RealtimeWire.functionCallOutputJSON(callID: item.callID, output: item.output))
        }
        if createResponse {
            responseStartedAt = .now
            try await ws.send(text: RealtimeWire.createResponseJSON())
        }
    }

    public func recordSummary(turnID: UUID? = nil, user: String, assistant: String) {
        let u = String(user.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let a = String(assistant.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        guard !u.isEmpty || !a.isEmpty else { return }
        if let turnID, let idx = recentSummaries.firstIndex(where: { $0.turnID == turnID }) {
            if !u.isEmpty { recentSummaries[idx].user = u }
            if !a.isEmpty { recentSummaries[idx].assistant = a }
            return
        }
        recentSummaries.append(RealtimeTurnSummary(turnID: turnID, user: u, assistant: a))
        if recentSummaries.count > 4 {
            recentSummaries.removeFirst(recentSummaries.count - 4)
        }
    }

    public func updateSummaryUser(turnID: UUID, user: String) {
        let u = String(user.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !u.isEmpty, let idx = recentSummaries.firstIndex(where: { $0.turnID == turnID }) else { return }
        recentSummaries[idx].user = u
    }

    public func clearSummaries() {
        recentSummaries.removeAll()
    }

    public func sleepNow() {
        teardown(dormant: true, notifyReason: nil)
    }

    public func disconnect() {
        teardown(dormant: false, notifyReason: nil)
    }

    /// Standalone handshake check verifying GA WebSocket connection and `session.updated`.
    public static func probe(
        model: RealtimeModel,
        voice: RealtimeVoice = .marin,
        apiKey: String,
        timeout: Duration = .seconds(10),
        transportFactory: @escaping @Sendable () -> any RealtimeTransport = { URLSessionRealtimeTransport() }
    ) async throws -> Duration {
        let start = ContinuousClock.now
        let request = try RealtimeWire.handshakeRequest(model: model, apiKey: apiKey)
        let ws = transportFactory()
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            ws.close()
        }
        defer {
            timeoutTask.cancel()
            ws.close()
        }
        try await ws.connect(request: request)
        let update = try RealtimeWire.sessionUpdateJSON(instructions: "你是中文家庭助手 Jarvis。", voice: voice, tools: [])
        try await ws.send(text: update)
        while !Task.isCancelled {
            let text = try await ws.receive()
            guard let event = RealtimeWire.parseServerEvent(text, model: model) else { continue }
            switch event {
            case .sessionUpdated:
                return start.duration(to: .now)
            case .error(_, let message):
                throw Problem.message("Realtime 试连失败 · " + message)
            default:
                continue
            }
        }
        throw Problem.message("Realtime 试连超时")
    }

    private func startReceiveLoop(_ ws: any RealtimeTransport) {
        receiveTask?.cancel()
        let activeModel = model
        receiveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    let raw = try await ws.receive()
                    guard !Task.isCancelled, let self, self.isConnected else { return }
                    guard let event = RealtimeWire.parseServerEvent(raw, model: activeModel) else { continue }
                    self.handleParsedEvent(event)
                } catch {
                    guard let self, self.isConnected else { return }
                    if !Task.isCancelled {
                        self.teardown(dormant: false, notifyReason: error.localizedDescription)
                    }
                    return
                }
            }
        }
    }

    private func handleParsedEvent(_ event: RealtimeEvent) {
        switch event {
        case .responseCreated(let responseID):
            if discardNextCreatedCount > 0 {
                discardNextCreatedCount -= 1
                if !responseID.isEmpty { cancelledResponseIDs.insert(responseID) }
                return
            }
            if !responseID.isEmpty { activeResponseID = responseID }
            onEvent?(event)

        case .outputAudioDelta(let responseID, _),
             .outputAudioDone(let responseID),
             .outputAudioTranscriptDelta(let responseID, _),
             .outputAudioTranscriptDone(let responseID, _):
            if !responseID.isEmpty, cancelledResponseIDs.contains(responseID) {
                return
            }
            if discardNextCreatedCount > 0 {
                if !responseID.isEmpty { cancelledResponseIDs.insert(responseID) }
                return
            }
            if activeResponseID == nil && !responseID.isEmpty {
                activeResponseID = responseID
            }
            onEvent?(event)

        case .functionCallArgumentsDone(let call):
            if discardNextCreatedCount > 0 { return }
            unkeyedPendingCalls.append(call)
            onEvent?(event)

        case .responseDone(let responseID, let status, let parsedCalls, let usage):
            let elapsed = responseStartedAt.map { $0.duration(to: .now) } ?? .zero
            let wasCancelled = (!responseID.isEmpty && cancelledResponseIDs.remove(responseID) != nil) || status == "cancelled"
            if !responseID.isEmpty && activeResponseID == responseID {
                activeResponseID = nil
            }
            if !wasCancelled {
                responseStartedAt = nil
            }
            if metered, usage != nil {
                usageMeter.record(model, elapsed: elapsed, report: usage)
            }
            if wasCancelled {
                pendingCallsByResponse.removeValue(forKey: responseID)
                unkeyedPendingCalls.removeAll()
                onEvent?(.responseDone(responseID: responseID, status: "cancelled", functionCalls: [], usage: usage))
                return
            }
            // Merge streamed function_call_arguments.done calls with response.done output calls, preserving order and deduplicating by call_id.
            var merged = [RealtimeFunctionCall]()
            var seen = Set<String>()
            for call in unkeyedPendingCalls + (pendingCallsByResponse.removeValue(forKey: responseID) ?? []) + parsedCalls {
                if seen.insert(call.callID).inserted {
                    merged.append(call)
                }
            }
            unkeyedPendingCalls.removeAll()
            let enriched = RealtimeEvent.responseDone(responseID: responseID, status: status, functionCalls: merged, usage: usage)
            onEvent?(enriched)
            if merged.isEmpty {
                armIdleTimer()
            }

        default:
            onEvent?(event)
        }
    }

    private func armIdleTimer() {
        idleTask?.cancel()
        let timeout = idleTimeout
        idleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.isConnected else { return }
            self.sleepNow()
        }
    }

    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func teardown(dormant: Bool, notifyReason: String?) {
        cancelIdleTimer()
        let oldTask = receiveTask
        receiveTask = nil
        let oldTransport = transport
        transport = nil
        let wasConnected = isConnected
        isConnected = false
        isDormant = dormant
        pendingCallsByResponse.removeAll()
        unkeyedPendingCalls.removeAll()
        cancelledResponseIDs.removeAll()
        activeResponseID = nil
        discardNextCreatedCount = 0
        responseStartedAt = nil
        // Explicitly cancel the WebSocket before/with task cancellation so receive() unblocks immediately.
        oldTransport?.close()
        oldTask?.cancel()
        if wasConnected, let notifyReason {
            onEvent?(.disconnected(reason: notifyReason))
        }
    }
}
