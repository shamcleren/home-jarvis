import Foundation

// MARK: - MCP Configuration & Models

public enum MCPTransportKind: Codable, Equatable, Sendable {
    case http(url: String, headers: [String: String])
    case stdio(command: String, args: [String], env: [String: String])
}

public struct MCPServerConfig: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var transport: MCPTransportKind
    public var enabled: Bool
    /// Empty means allow all tools advertised by this server; non-empty restricts strictly to listed names.
    public var allowedTools: [String]
    /// When true (default), mutating tools are blocked unless explicitly allowed.
    public var readOnlyOnly: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        transport: MCPTransportKind,
        enabled: Bool = true,
        allowedTools: [String] = [],
        readOnlyOnly: Bool = true
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.enabled = enabled
        self.allowedTools = allowedTools
        self.readOnlyOnly = readOnlyOnly
    }

    public static let defaultsKey = "jarvis.mcp.servers"

    public static func loadAll(from defaults: UserDefaults = .standard) -> [MCPServerConfig] {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else {
            return []
        }
        return decoded
    }

    public static func saveAll(_ configs: [MCPServerConfig], to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(configs) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

public struct MCPToolDescriptor: Equatable, Sendable {
    public let serverID: String
    public let serverName: String
    public let name: String
    public let description: String
    public let isReadOnly: Bool

    public init(
        serverID: String,
        serverName: String,
        name: String,
        description: String,
        isReadOnly: Bool
    ) {
        self.serverID = serverID
        self.serverName = serverName
        self.name = name
        self.description = description
        self.isReadOnly = isReadOnly
    }
}

// MARK: - Transport Abstraction

public protocol MCPTransport: Sendable {
    func sendJSONRPC(_ requestBody: Data) async throws -> Data
    func close() async
}

/// Streamable HTTP MCP transport (supports both JSON and text/event-stream responses + Mcp-Session-Id).
public actor MCPHTTPTransport: MCPTransport {
    private let endpoint: URL
    private let extraHeaders: [String: String]
    private let session: URLSession
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private var sessionID: String?

    public init(
        url: URL,
        headers: [String: String] = [:],
        session: URLSession? = nil,
        policy: DataPolicy? = nil,
        allowLAN: Bool = false
    ) {
        self.endpoint = url
        self.extraHeaders = headers
        self.policy = policy
        self.allowLAN = allowLAN
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 15
            cfg.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: cfg)
        }
    }

    public func sendJSONRPC(_ requestBody: Data) async throws -> Data {
        if let policy {
            try policy.validateMCPServer(url: endpoint, isStdio: false, allowLAN: allowLAN)
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = requestBody
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionID {
            req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw Problem.message("MCP HTTP 响应无效")
        }
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            sessionID = sid
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Problem.message("MCP 服务返回 HTTP \(http.statusCode)：\(body.prefix(160))")
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/event-stream") {
            guard let jsonPayload = Self.extractLastSSEData(from: data) else {
                throw Problem.message("MCP SSE 响应中未找到有效 JSON-RPC 数据")
            }
            return jsonPayload
        }
        return data
    }

    public func close() async {
        sessionID = nil
    }

    static func extractLastSSEData(from data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lastJSON: Data?
        var currentLines = [String]()
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !payload.isEmpty { currentLines.append(payload) }
            } else if line.isEmpty, !currentLines.isEmpty {
                let joined = currentLines.joined(separator: "\n")
                if let d = joined.data(using: .utf8),
                   (try? JSONSerialization.jsonObject(with: d)) != nil {
                    lastJSON = d
                }
                currentLines.removeAll()
            }
        }
        if !currentLines.isEmpty {
            let joined = currentLines.joined(separator: "\n")
            if let d = joined.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: d)) != nil {
                lastJSON = d
            }
        }
        return lastJSON
    }
}

#if os(macOS)
/// Local stdio MCP transport (newline-delimited JSON-RPC 2.0 over Process pipes).
public actor MCPStdioTransport: MCPTransport {
    private let command: String
    private let args: [String]
    private let env: [String: String]
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var buffer = Data()

    public init(command: String, args: [String] = [], env: [String: String] = [:]) {
        self.command = command
        self.args = args
        self.env = env
    }

    private func ensureRunning() throws {
        if let process, process.isRunning { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: command.hasPrefix("/") ? command : "/usr/bin/env")
        proc.arguments = command.hasPrefix("/") ? args : ([command] + args)
        var mergedEnv = ProcessInfo.processInfo.environment
        for (k, v) in env { mergedEnv[k] = v }
        proc.environment = mergedEnv

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.buffer = Data()
    }

    public func sendJSONRPC(_ requestBody: Data) async throws -> Data {
        try ensureRunning()
        guard let inHandle = stdinPipe?.fileHandleForWriting,
              let outHandle = stdoutPipe?.fileHandleForReading else {
            throw Problem.message("MCP stdio 管道未就绪")
        }
        var line = requestBody
        line.append(0x0A)
        try inHandle.write(contentsOf: line)

        // Read until a valid JSON-RPC line with "id" arrives (skip server notifications).
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let rawLine = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                let trimmed = rawLine.filter { $0 != 0x0D }
                if trimmed.isEmpty { continue }
                if let obj = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any],
                   obj["id"] != nil {
                    return trimmed
                }
                continue
            }
            let chunk = outHandle.availableData
            if chunk.isEmpty {
                throw Problem.message("MCP stdio 子进程已退出")
            }
            buffer.append(chunk)
        }
        throw Problem.message("MCP stdio 响应超时")
    }

    public func close() async {
        process?.terminate()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        buffer.removeAll()
    }
}
#endif

// MARK: - MCP JSON-RPC 2.0 Client

public actor MCPClient {
    public let config: MCPServerConfig
    private let transport: any MCPTransport
    private let policy: DataPolicy?
    private let allowLAN: Bool
    private var nextID = 1
    private var initialized = false

    public init(
        config: MCPServerConfig,
        transport: (any MCPTransport)? = nil,
        policy: DataPolicy? = nil,
        allowLAN: Bool = false
    ) throws {
        self.config = config
        self.policy = policy
        self.allowLAN = allowLAN
        if let transport {
            self.transport = transport
        } else {
            switch config.transport {
            case .http(let rawURL, let headers):
                guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    throw Problem.message("无效的 MCP HTTP 地址：\(rawURL)")
                }
                self.transport = MCPHTTPTransport(url: url, headers: headers, policy: policy, allowLAN: allowLAN)
            case .stdio(let command, let args, let env):
                #if os(macOS)
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Problem.message("MCP stdio 命令不能为空")
                }
                self.transport = MCPStdioTransport(command: command, args: args, env: env)
                #else
                throw Problem.message("当前平台不支持 MCP stdio")
                #endif
            }
        }
    }

    /// Validates this client's configured transport against the attached `DataPolicy`, if any.
    public func checkPolicy() throws {
        guard let policy else { return }
        try policy.validateMCPServer(config, allowLAN: allowLAN)
    }

    public func initialize() async throws {
        guard !initialized else { return }
        _ = try await rpc(method: "initialize", params: [
            "protocolVersion": "2025-03-26",
            "capabilities": [String: Any](),
            "clientInfo": [
                "name": "HomeJarvis",
                "version": "1.0"
            ]
        ])
        initialized = true
    }

    public func listTools() async throws -> [MCPToolDescriptor] {
        try await initialize()
        let result = try await rpc(method: "tools/list", params: [:])
        let rawTools = result["tools"] as? [[String: Any]] ?? []
        let allowSet = Set(config.allowedTools.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })

        var descriptors = [MCPToolDescriptor]()
        for item in rawTools {
            guard let name = item["name"] as? String, !name.isEmpty else { continue }
            if !allowSet.isEmpty && !allowSet.contains(name) { continue }
            let desc = (item["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let annotations = item["annotations"] as? [String: Any]
            let readOnlyHint = annotations?["readOnlyHint"] as? Bool
            let isReadOnly = readOnlyHint ?? Self.inferReadOnly(toolName: name)
            descriptors.append(MCPToolDescriptor(
                serverID: config.id,
                serverName: config.name,
                name: name,
                description: desc,
                isReadOnly: isReadOnly
            ))
        }
        return descriptors
    }

    public func callTool(name: String, argumentsJSON: Data? = nil, maxChars: Int = 2400) async throws -> String {
        try await initialize()
        let argsObj: Any
        if let argumentsJSON, !argumentsJSON.isEmpty,
           let parsed = try? JSONSerialization.jsonObject(with: argumentsJSON) {
            argsObj = parsed
        } else {
            argsObj = [String: Any]()
        }
        let result = try await rpc(method: "tools/call", params: [
            "name": name,
            "arguments": argsObj
        ])
        let isError = result["isError"] as? Bool ?? false
        var parts = [String]()
        if let content = result["content"] as? [[String: Any]] {
            for block in content {
                if let text = block["text"] as? String, !text.isEmpty {
                    parts.append(text)
                }
            }
        }
        let joined = parts.isEmpty ? Self.stringify(result) : parts.joined(separator: "\n")
        if isError {
            throw Problem.message(joined.isEmpty ? "MCP 工具返回错误" : String(joined.prefix(400)))
        }
        if joined.count <= maxChars { return joined }
        return String(joined.prefix(maxChars)) + "\n…（已截断）"
    }

    public func close() async {
        initialized = false
        await transport.close()
    }

    private func rpc(method: String, params: [String: Any]) async throws -> [String: Any] {
        try checkPolicy()
        let id = nextID
        nextID += 1
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        let resData = try await transport.sendJSONRPC(reqData)
        guard let json = (try? JSONSerialization.jsonObject(with: resData)) as? [String: Any] else {
            throw Problem.message("MCP 返回了非 JSON 数据")
        }
        if let err = json["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? "未知 RPC 错误"
            throw Problem.message("MCP 错误：\(msg)")
        }
        return json["result"] as? [String: Any] ?? [:]
    }

    private static func inferReadOnly(toolName: String) -> Bool {
        let lower = toolName.lowercased()
        let readPrefixes = ["get_", "list_", "search_", "query_", "read_", "fetch_", "find_", "check_", "status_", "weather"]
        return readPrefixes.contains { lower.hasPrefix($0) || lower == $0 }
    }

    private static func stringify(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }
}

// MARK: - Multi-Server Registry & Guard

public actor MCPRegistry {
    private var configs: [MCPServerConfig]
    private var clients: [String: MCPClient] = [:]
    private var cachedTools: [MCPToolDescriptor] = []
    private var policy: DataPolicy?
    private var allowLAN: Bool
    private let transportOverride: (@Sendable (MCPServerConfig) -> (any MCPTransport)?)?

    public init(
        configs: [MCPServerConfig] = [],
        policy: DataPolicy? = nil,
        allowLAN: Bool = false,
        transportOverride: (@Sendable (MCPServerConfig) -> (any MCPTransport)?)? = nil
    ) {
        self.configs = configs
        self.policy = policy
        self.allowLAN = allowLAN
        self.transportOverride = transportOverride
    }

    public func updatePolicy(_ newPolicy: DataPolicy?, allowLAN: Bool = false) async {
        for client in clients.values {
            await client.close()
        }
        clients.removeAll()
        cachedTools.removeAll()
        self.policy = newPolicy
        self.allowLAN = allowLAN
    }

    public func updateConfigs(_ newConfigs: [MCPServerConfig]) async {
        for client in clients.values {
            await client.close()
        }
        clients.removeAll()
        cachedTools.removeAll()
        configs = newConfigs
    }

    public func currentConfigs() -> [MCPServerConfig] {
        configs
    }

    public func enabledServers() -> [MCPServerConfig] {
        configs.filter(\.enabled)
    }

    public func discoverTools() async -> (tools: [MCPToolDescriptor], errors: [String]) {
        var found = [MCPToolDescriptor]()
        var errors = [String]()
        for cfg in configs where cfg.enabled {
            do {
                let client = try clientFor(cfg)
                let tools = try await client.listTools()
                found.append(contentsOf: tools)
            } catch {
                errors.append("\(cfg.name)：\(error.localizedDescription)")
            }
        }
        cachedTools = found
        return (found, errors)
    }

    /// Returns whether the named MCP tool is explicitly declared/inferred read-only.
    /// Returns `nil` when the server or tool cannot be resolved (callers should fail closed for restricted roles).
    public func isToolReadOnly(serverName: String, toolName: String) async -> Bool? {
        guard let cfg = configs.first(where: { $0.enabled && ($0.name == serverName || $0.id == serverName) }) else {
            return nil
        }
        if let existing = cachedTools.first(where: { $0.serverID == cfg.id && $0.name == toolName }) {
            return existing.isReadOnly
        }
        guard let client = try? clientFor(cfg),
              let discovered = try? await client.listTools() else {
            return nil
        }
        cachedTools.removeAll { $0.serverID == cfg.id }
        cachedTools.append(contentsOf: discovered)
        return discovered.first(where: { $0.name == toolName })?.isReadOnly
    }

    public func call(
        serverName: String,
        toolName: String,
        argumentsJSON: Data? = nil,
        confirmedWrite: Bool = false
    ) async throws -> String {
        guard let cfg = configs.first(where: { $0.enabled && ($0.name == serverName || $0.id == serverName) }) else {
            throw Problem.message("未找到已启用的 MCP 服务「\(serverName)」")
        }
        if !cfg.allowedTools.isEmpty && !cfg.allowedTools.contains(toolName) {
            throw Problem.message("工具「\(toolName)」不在服务「\(cfg.name)」的白名单内")
        }

        let client = try clientFor(cfg)
        var descriptor = cachedTools.first { $0.serverID == cfg.id && $0.name == toolName }
        if descriptor == nil {
            let discovered = try await client.listTools()
            cachedTools.removeAll { $0.serverID == cfg.id }
            cachedTools.append(contentsOf: discovered)
            descriptor = discovered.first { $0.name == toolName }
        }
        guard let descriptor else {
            throw Problem.message("MCP 服务「\(cfg.name)」未声明工具「\(toolName)」")
        }
        if !descriptor.isReadOnly && cfg.readOnlyOnly && !confirmedWrite {
            throw Problem.message("工具「\(toolName)」属于写操作，当前 MCP 服务设置为仅允许只读；请在设置中放行或明确确认后再试")
        }
        return try await client.callTool(name: toolName, argumentsJSON: argumentsJSON)
    }

    private func clientFor(_ cfg: MCPServerConfig) throws -> MCPClient {
        if let existing = clients[cfg.id] { return existing }
        let override = transportOverride?(cfg)
        let client = try MCPClient(config: cfg, transport: override, policy: policy, allowLAN: allowLAN)
        clients[cfg.id] = client
        return client
    }
}
