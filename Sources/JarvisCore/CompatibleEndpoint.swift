import Foundation

/// A service root or a versioned API base, never a full completion URL.
public struct CompatibleEndpoint: Equatable, Sendable {
    public let baseURL: URL
    public let isLoopback: Bool

    public var isLAN: Bool { DataPolicy.isLANHost(baseURL.host ?? "") }
    public var chatURL: URL { baseURL.appending(path: "chat/completions") }
    public var keychainService: String { "local.homejarvis.mac.compatible." + baseURL.absoluteString }

    public init(_ address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed, encodingInvalidCharacters: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else {
            throw Problem.message("请填写服务基础地址，不要包含账号、密码、查询参数或片段")
        }
        isLoopback = DataPolicy.isLoopbackHost(host)
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            throw Problem.message("仅本机回环地址可使用 HTTP，其他服务请使用 HTTPS")
        }
        parts.scheme = scheme
        let path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.hasSuffix("chat/completions"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw Problem.message("请填写 API 基础地址，例如 http://127.0.0.1:11434/v1")
        }
        parts.path = path.isEmpty ? "/v1" : "/" + path
        guard let url = parts.url else { throw Problem.message("模型服务地址无效") }
        baseURL = url
    }

    public func isAllowed(by policy: DataPolicy, allowLAN: Bool = false) -> Bool {
        policy.allowsEndpoint(self, allowLAN: allowLAN)
    }

    public func validate(against policy: DataPolicy, allowLAN: Bool = false) throws {
        try policy.validateEndpoint(self, allowLAN: allowLAN)
    }

    /// Never send a saved chat credential to a different API path for discovery.
    public func ollamaModels(transport: CloudBrain.Transport? = nil) async throws -> [String] {
        guard isLoopback, baseURL.path == "/v1" else {
            throw Problem.message("仅本机 Ollama 的 /v1 地址支持自动发现，请手动填写模型名")
        }
        let url = baseURL.deletingLastPathComponent().appending(path: "api/tags")
        let request = URLRequest(url: url, timeoutInterval: 5)
        let data = try await CompatibleHTTP.fetch(request, transport: transport)
        struct Catalog: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            throw Problem.message("未能识别 Ollama 模型清单，请检查服务或手动填写模型名")
        }
        return catalog.models.map(\.name).sorted()
    }
}

public enum CompatibleStreamEvent: Equatable, Sendable {
    case contentDelta(String)
    /// Complete message content decoded from a non-SSE `application/json` fallback response.
    case fallbackContent(String)
    case toolCallDelta(index: Int, id: String?, name: String?, argumentsDelta: String)
    case finishReason(String)
}

public struct CompatibleBrain: Sendable {
    /// Default output token cap: comfortably fits 1–2 tool_calls JSON or a concise 1–2 sentence Chinese reply
    /// while preventing runaway multi-sentence refusals that inflate LLM + TTS latency.
    public static let defaultMaxTokens = 200

    /// Injectable streaming transport returning `(byteChunkStream, httpStatusCode, contentTypeHeader)`.
    public typealias StreamTransport = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, Int, String?)

    public let endpoint: CompatibleEndpoint
    public let model: String
    public let maxTokens: Int
    private let key: String
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private let transport: CloudBrain.Transport?
    private let streamTransport: StreamTransport?

    public init(endpoint: CompatibleEndpoint, model: String, key: String = "",
                policy: DataPolicy? = nil, allowLAN: Bool = false,
                maxTokens: Int = CompatibleBrain.defaultMaxTokens,
                transport: CloudBrain.Transport? = nil,
                streamTransport: StreamTransport? = nil) throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("请填写有效的模型名称")
        }
        guard !token.contains(where: \.isWhitespace),
              !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.message("兼容服务的 API Key 格式无效")
        }
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }
        self.endpoint = endpoint
        self.model = name
        self.maxTokens = max(32, min(1024, maxTokens))
        self.key = token
        self.policy = policy
        self.allowLAN = allowLAN
        self.transport = transport
        self.streamTransport = streamTransport
    }

    func postChat(_ body: Data) async throws -> Data {
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }
        var request = URLRequest(url: endpoint.chatURL, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        return try await CompatibleHTTP.fetch(request, transport: transport)
    }

    public func streamChat(_ body: Data) async throws -> AsyncThrowingStream<CompatibleStreamEvent, Error> {
        try Task.checkCancellation()
        if let policy {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
        }
        var request = URLRequest(url: endpoint.chatURL, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        request.httpBody = body

        let (rawStream, contentType) = try await CompatibleHTTP.stream(
            request,
            streamTransport: streamTransport,
            fallbackTransport: transport
        )
        return CompatibleSSEParser.parse(stream: rawStream, contentType: contentType)
    }
}

private enum CompatibleHTTP {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoCloudRedirect(), delegateQueue: nil)
    }()

    static func fetch(_ request: URLRequest, transport: CloudBrain.Transport?) async throws -> Data {
        try Task.checkCancellation()
        let data: Data, status: Int
        do {
            if let transport {
                (data, status) = try await transport(request)
            } else {
                let response = try await session.data(for: request)
                data = response.0
                status = (response.1 as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch is URLError {
            try Task.checkCancellation()
            throw Problem.message("无法连接兼容服务，请检查地址、服务状态及超时设置")
        }
        try Task.checkCancellation()
        guard status == 200 else {
            throw Problem.message("兼容服务请求失败（HTTP \(status)），请检查地址、模型名和访问权限")
        }
        return data
    }

    static func stream(
        _ request: URLRequest,
        streamTransport: CompatibleBrain.StreamTransport?,
        fallbackTransport: CloudBrain.Transport?
    ) async throws -> (AsyncThrowingStream<Data, Error>, String?) {
        try Task.checkCancellation()
        let upstream: AsyncThrowingStream<Data, Error>
        let status: Int
        let contentType: String?
        do {
            if let streamTransport {
                (upstream, status, contentType) = try await streamTransport(request)
            } else if let fallbackTransport {
                let (data, code) = try await fallbackTransport(request)
                status = code
                contentType = "application/json"
                upstream = AsyncThrowingStream { continuation in
                    if !data.isEmpty { continuation.yield(data) }
                    continuation.finish()
                }
            } else {
                let (bytes, response) = try await session.bytes(for: request)
                let http = response as? HTTPURLResponse
                status = http?.statusCode ?? 0
                contentType = http?.value(forHTTPHeaderField: "Content-Type")
                upstream = makeLineChunkStream(from: bytes)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch is URLError {
            try Task.checkCancellation()
            throw Problem.message("无法连接兼容服务，请检查地址、服务状态及超时设置")
        }
        try Task.checkCancellation()
        guard status == 200 else {
            throw Problem.message("兼容服务请求失败（HTTP \(status)），请检查地址、模型名和访问权限")
        }
        return (upstream, contentType)
    }

    private static func makeLineChunkStream(from bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(512)
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        chunk.append(byte)
                        // Flush immediately on newline for lowest SSE TTFT, or when buffer grows large.
                        if byte == 0x0A || chunk.count >= 4_096 {
                            continuation.yield(chunk)
                            chunk = Data()
                            chunk.reserveCapacity(512)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
            }
        }
    }
}

private enum CompatibleSSEParser {
    private static let maxResponseBytes = 262_144

    private enum Mode {
        case detecting
        case sse
        case jsonFallback
    }

    static func parse(
        stream: AsyncThrowingStream<Data, Error>,
        contentType: String?
    ) -> AsyncThrowingStream<CompatibleStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    let normalizedCT = contentType?.lowercased() ?? ""
                    var mode: Mode
                    if normalizedCT.contains("text/event-stream") {
                        mode = .sse
                    } else if normalizedCT.contains("application/json") {
                        mode = .jsonFallback
                    } else {
                        mode = .detecting
                    }

                    var buffer = Data()
                    var totalBytes = 0
                    var finishedByDone = false

                    for try await chunk in stream {
                        try Task.checkCancellation()
                        guard !chunk.isEmpty else { continue }
                        totalBytes += chunk.count
                        guard totalBytes <= maxResponseBytes else {
                            throw Problem.message("模型返回内容过大，已拒绝。")
                        }
                        buffer.append(chunk)

                        if mode == .detecting {
                            if let firstNonWS = buffer.first(where: { !isASCIIWhitespace($0) }) {
                                mode = (firstNonWS == 0x7B) ? .jsonFallback : .sse // '{' -> JSON fallback
                            } else {
                                continue
                            }
                        }

                        if mode == .sse {
                            if try drainSSELines(from: &buffer, final: false, continuation: continuation) {
                                finishedByDone = true
                                break
                            }
                        }
                    }

                    try Task.checkCancellation()
                    if !finishedByDone {
                        switch mode {
                        case .detecting:
                            if !buffer.isEmpty {
                                try emitFallbackJSON(buffer, continuation: continuation)
                            }
                        case .sse:
                            _ = try drainSSELines(from: &buffer, final: true, continuation: continuation)
                        case .jsonFallback:
                            try emitFallbackJSON(buffer, continuation: continuation)
                        }
                    }

                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let problem as Problem {
                    continuation.finish(throwing: problem)
                } catch {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: Problem.message("兼容服务流式传输中断，请稍后再试"))
                    }
                }
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Returns `true` if `data: [DONE]` was encountered.
    private static func drainSSELines(
        from buffer: inout Data,
        final: Bool,
        continuation: AsyncThrowingStream<CompatibleStreamEvent, Error>.Continuation
    ) throws -> Bool {
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            try Task.checkCancellation()
            var lineData = Data(buffer[buffer.startIndex..<newlineIndex])
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            if try processSSELine(lineData, continuation: continuation) {
                return true
            }
        }
        if final && !buffer.isEmpty {
            try Task.checkCancellation()
            var tail = buffer
            buffer.removeAll(keepingCapacity: false)
            if tail.last == 0x0D {
                tail.removeLast()
            }
            if try processSSELine(tail, continuation: continuation) {
                return true
            }
        }
        return false
    }

    /// Returns `true` if `data: [DONE]` was encountered.
    private static func processSSELine(
        _ lineData: Data,
        continuation: AsyncThrowingStream<CompatibleStreamEvent, Error>.Continuation
    ) throws -> Bool {
        guard !lineData.isEmpty else { return false }
        guard let line = String(data: lineData, encoding: .utf8) else {
            throw Problem.message("模型流式返回包含无效 UTF-8 数据。")
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix(":") {
            return false
        }
        guard trimmed.hasPrefix("data:") else {
            // Ignore non-data SSE fields such as `event:`, `id:`, `retry:`.
            return false
        }
        let payloadText = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard !payloadText.isEmpty else { return false }
        if payloadText == "[DONE]" {
            return true
        }

        let payloadData = Data(payloadText.utf8)
        guard let root = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw Problem.message("模型刚才没回复清楚，我先没动，麻烦再说一遍。")
        }
        if let errorValue = root["error"], !(errorValue is NSNull) {
            throw Problem.message("模型服务这边出了点状况，请稍后再试。")
        }
        guard let choices = root["choices"] as? [[String: Any]] else {
            return false
        }
        guard let choice = choices.first else {
            // Final usage-only chunks may have an empty `choices` array.
            return false
        }

        if let delta = choice["delta"] as? [String: Any] {
            if let refusal = delta["refusal"], !(refusal is NSNull) {
                if let text = refusal as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw Problem.message("这个请求模型没法处理，我先没动。")
                }
                if !(refusal is String) {
                    throw Problem.message("模型刚才没回复清楚，请再试一次。")
                }
            }
            if let legacyCall = delta["function_call"], !(legacyCall is NSNull) {
                throw Problem.message("模型返回了不支持的操作格式，我先没动。")
            }
            if let rawCalls = delta["tool_calls"] as? [[String: Any]] {
                for call in rawCalls {
                    let index = call["index"] as? Int ?? 0
                    let id = call["id"] as? String
                    let function = call["function"] as? [String: Any]
                    let name = function?["name"] as? String
                    let argsDelta = function?["arguments"] as? String ?? ""
                    continuation.yield(.toolCallDelta(index: index, id: id, name: name, argumentsDelta: argsDelta))
                }
            }
            if let content = delta["content"] as? String, !content.isEmpty {
                continuation.yield(.contentDelta(content))
            }
        }

        if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
            continuation.yield(.finishReason(finishReason))
        }
        return false
    }

    private static func emitFallbackJSON(
        _ data: Data,
        continuation: AsyncThrowingStream<CompatibleStreamEvent, Error>.Continuation
    ) throws {
        guard !data.isEmpty, data.count <= maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.message("模型刚才没回复清楚，我先没动，麻烦再说一遍。")
        }
        if let errorValue = root["error"], !(errorValue is NSNull) {
            throw Problem.message("模型服务这边出了点状况，请稍后再试。")
        }
        guard let choices = root["choices"] as? [[String: Any]], choices.count == 1 else {
            throw Problem.message("模型刚才没给出明确回复，请再试一次。")
        }
        let choice = choices[0]
        guard let message = choice["message"] as? [String: Any],
              message["role"] as? String == "assistant" else {
            throw Problem.message("模型刚才没回复清楚，请再试一次。")
        }
        if let refusal = message["refusal"], !(refusal is NSNull) {
            if let text = refusal as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Problem.message("这个请求模型没法处理，我先没动。")
            }
            if !(refusal is String) {
                throw Problem.message("模型刚才没回复清楚，请再试一次。")
            }
        }
        if let legacyCall = message["function_call"], !(legacyCall is NSNull) {
            throw Problem.message("模型返回了不支持的操作格式，我先没动。")
        }

        // Emit tool calls BEFORE any content so downstream speech guards immediately mute TTS.
        if let rawCalls = message["tool_calls"] as? [[String: Any]], !rawCalls.isEmpty {
            for (idx, call) in rawCalls.enumerated() {
                let id = call["id"] as? String
                let function = call["function"] as? [String: Any]
                let name = function?["name"] as? String
                let args = function?["arguments"] as? String ?? ""
                continuation.yield(.toolCallDelta(index: idx, id: id, name: name, argumentsDelta: args))
            }
        }
        if let content = message["content"] as? String, !content.isEmpty {
            continuation.yield(.fallbackContent(content))
        }
        if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
            continuation.yield(.finishReason(finishReason))
        }
    }
}
