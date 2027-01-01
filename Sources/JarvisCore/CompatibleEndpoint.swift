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

public struct CompatibleBrain: Sendable {
    /// Default output token cap: comfortably fits 1–2 tool_calls JSON or a concise 1–2 sentence Chinese reply
    /// while preventing runaway multi-sentence refusals that inflate LLM + TTS latency.
    public static let defaultMaxTokens = 160

    public let endpoint: CompatibleEndpoint
    public let model: String
    public let maxTokens: Int
    private let key: String
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private let transport: CloudBrain.Transport?

    public init(endpoint: CompatibleEndpoint, model: String, key: String = "",
                policy: DataPolicy? = nil, allowLAN: Bool = false,
                maxTokens: Int = CompatibleBrain.defaultMaxTokens,
                transport: CloudBrain.Transport? = nil) throws {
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
}
