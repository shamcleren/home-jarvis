import Foundation

/// Unified outbound network and data boundary policy for Home Jarvis.
///
/// Separates where data is allowed to go from how voice/planning is processed,
/// matching Docs/LocalFirstRoadmap.md §3.
public enum DataPolicy: String, CaseIterable, Codable, Sendable {
    /// Device-only rules, on-device speech, loopback inference, and optionally
    /// explicitly authorized LAN services. Blocks cloud models, Realtime cloud,
    /// external HTTP MCP servers, and remote host fallback by default.
    case local
    /// Local-first for media/home control, with opt-in cloud text/vision models
    /// and external tools. Does not transmit raw realtime audio to cloud.
    case hybrid
    /// Full capability including native realtime cloud audio sessions, cloud
    /// text/vision models, external MCP servers, and remote host fallback.
    case realtime

    /// UserDefaults key for persisting the active `DataPolicy`.
    public static let preferenceKey = "jarvis.data.policy"

    /// UserDefaults key for explicitly authorizing LAN (RFC1918 / `.local`) endpoints in `.local` mode.
    public static let allowLANPreferenceKey = "jarvis.data.allowLAN"

    /// UserDefaults key for explicitly authorizing private remote-to-home fallback
    /// (such as user-owned Tailscale `100.64.0.0/10` / `.ts.net` overlay) in `.local` mode.
    /// Never relaxes external cloud AI model or Realtime cloud restrictions.
    public static let allowRemoteInLocalPreferenceKey = "jarvis.data.allowRemoteInLocal"

    public var label: String {
        switch self {
        case .local:
            "本地 Local"
        case .hybrid:
            "混合 Hybrid"
        case .realtime:
            "原生实时 Realtime"
        }
    }

    public var boundaryDescription: String {
        switch self {
        case .local:
            "仅允许本机规则、设备端听写与本机回环推理（可选授权局域网端点），严格拦截所有外部云端 AI 服务与外部 HTTP MCP；如已配置自建 Tailscale 加密内网或开启允许离家连回家，可仅用于手机直连家中 Mac，全程仍零云端大模型出网。"
        case .hybrid:
            "高频媒体与家居操作优先本地完成，复杂规划与视觉分析可按需调用云端模型；不向云端传输原生实时语音流。"
        case .realtime:
            "允许启用原生实时云端语音会话（向选定实时模型传输原声），同时支持云端文字、视觉分析与外部工具服务。"
        }
    }

    public var disclosures: [String] {
        switch self {
        case .local:
            [
                "严格禁止访问任何外部云端 AI 服务（云端文字/视觉模型及原生实时云端语音均硬拦截）。",
                "兼容模型与 HTTP MCP 仅允许本机回环地址，局域网地址需明确授权，公网地址一律硬拦截。",
                "用户自建 Tailscale 加密内网连回家（100.64.0.0/10 或 .ts.net）仅用于 iPhone 直连家中 Mac，不属于外部云端 AI；未配置远程地址或显式关闭时仅监听局域网单网卡。"
            ]
        case .hybrid:
            [
                "允许按配置使用云端文字与视觉模型及外部 HTTP MCP 服务。",
                "禁止开启云端原生实时语音（Realtime），不向云端持续传输原声音频。",
                "允许已配对终端在必要时使用远程备选地址。"
            ]
        case .realtime:
            [
                "允许开启云端原生实时语音会话，按住说话音频将流式传输至所选实时模型。",
                "允许使用云端文字/视觉模型、外部 HTTP MCP 服务与远程备选地址。",
                "随时可切回「本地 Local」或「混合 Hybrid」，下一轮立即按新边界生效。"
            ]
        }
    }

    /// Whether cloud text/vision models (OpenAI / Gemini / remote compatible endpoints) are allowed.
    public var allowsCloudModels: Bool {
        switch self {
        case .local: false
        case .hybrid, .realtime: true
        }
    }

    /// Whether cloud native realtime audio sessions (e.g. OpenAI Realtime) are allowed.
    public var allowsRealtimeCloud: Bool {
        self == .realtime
    }

    /// Whether Tailnet / remoteHost fallback is allowed by default.
    /// Blocked in `.local` unless explicitly overridden.
    public var allowsRemoteFallback: Bool {
        self != .local
    }

    /// Evaluates remote fallback with an explicit per-call override escape hatch.
    /// Does NOT relax cloud AI model or Realtime cloud boundaries (`allowsCloudModels` / `allowsRealtimeCloud` remain `false` in `.local`).
    public func allowsRemoteFallback(explicitOverride: Bool) -> Bool {
        self != .local || explicitOverride
    }

    /// Evaluates whether a configured remote-to-home host (e.g. Tailscale `100.64.0.0/10` or `.ts.net`)
    /// is permitted under this policy.
    ///
    /// - Never permits external cloud AI models (`allowsCloudModels` / `allowsRealtimeCloud` stay `false` in `.local`).
    /// - Returns `false` when `remoteHost` is empty.
    /// - In `.hybrid` / `.realtime`: permits any valid non-empty remote host.
    /// - In `.local`:
    ///   - If `explicitPreference == true`: permits the configured remote host.
    ///   - If `explicitPreference == false`: blocks remote fallback even if a Tailscale address is saved.
    ///   - If `explicitPreference == nil` (default): permits only user-owned private Tailscale hosts (`100.64.0.0/10` or `.ts.net`).
    public func allowsRemoteFallback(explicitPreference: Bool?, remoteHost: String?) -> Bool {
        guard let raw = remoteHost?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        if self != .local {
            return true
        }
        if let explicitPreference {
            return explicitPreference
        }
        return Self.isTailscaleRemoteHost(raw)
    }

    /// Evaluates whether a `CompatibleEndpoint` is permitted under this policy.
    ///
    /// - In `.local`: allows loopback (`127.0.0.1` / `localhost` / `::1`), allows RFC1918
    ///   private IPv4 / `.local` mDNS hosts only when `allowLAN == true`, and rejects all
    ///   public internet hosts.
    /// - In `.hybrid` / `.realtime`: allows valid HTTPS or loopback endpoints.
    public func allowsEndpoint(_ endpoint: CompatibleEndpoint, allowLAN: Bool = false) -> Bool {
        let scheme = endpoint.baseURL.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && endpoint.isLoopback) else {
            return false
        }
        switch self {
        case .local:
            if endpoint.isLoopback { return true }
            if allowLAN, endpoint.isLAN { return true }
            return false
        case .hybrid, .realtime:
            return true
        }
    }

    /// Returns a human-readable Chinese reason if `endpoint` is blocked under this policy, or `nil` when allowed.
    public func endpointRejectionReason(_ endpoint: CompatibleEndpoint, allowLAN: Bool = false) -> String? {
        if allowsEndpoint(endpoint, allowLAN: allowLAN) { return nil }
        let host = endpoint.baseURL.host ?? endpoint.baseURL.absoluteString
        if self == .local {
            if endpoint.isLAN, !allowLAN {
                return "当前为本地数据策略（Local），局域网端点「\(host)」未获明确授权，已阻止外连；请开启局域网授权或切换至混合模式"
            }
            return "当前为本地数据策略（Local），已阻止访问公网模型端点「\(host)」；请改用本机回环服务或切换至混合/原生实时模式"
        }
        return "端点「\(host)」不符合当前数据策略要求，仅本机回环地址允许 HTTP，其他服务须使用 HTTPS"
    }

    /// Throws `Problem.message` if `endpoint` is disallowed under this policy.
    public func validateEndpoint(_ endpoint: CompatibleEndpoint, allowLAN: Bool = false) throws {
        if let reason = endpointRejectionReason(endpoint, allowLAN: allowLAN) {
            throw Problem.message(reason)
        }
    }

    /// Evaluates whether a `SpeechServiceEndpoint` (local/external ASR or TTS) is permitted under this policy.
    public func allowsSpeechEndpoint(_ endpoint: SpeechServiceEndpoint, allowLAN: Bool = false) -> Bool {
        let scheme = endpoint.baseURL.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && endpoint.isLoopback) else {
            return false
        }
        switch self {
        case .local:
            if endpoint.isLoopback { return true }
            if allowLAN, endpoint.isLAN { return true }
            return false
        case .hybrid, .realtime:
            return true
        }
    }

    /// Returns a clear Chinese rejection reason if a speech endpoint is blocked under this policy, or `nil` when allowed.
    public func speechEndpointRejectionReason(_ endpoint: SpeechServiceEndpoint, allowLAN: Bool = false) -> String? {
        if allowsSpeechEndpoint(endpoint, allowLAN: allowLAN) { return nil }
        let host = endpoint.baseURL.host ?? endpoint.baseURL.absoluteString
        if self == .local {
            if endpoint.isLAN, !allowLAN {
                return "当前为本地数据策略（Local），局域网语音服务端点「\(host)」未获明确授权，已阻止外连；请开启局域网授权或切换至混合模式"
            }
            return "当前为本地数据策略（Local），已阻止访问公网语音服务端点「\(host)」；请改用本机回环语音服务或切换至混合/原生实时模式"
        }
        return "语音服务端点「\(host)」不符合当前数据策略要求，仅本机回环地址允许 HTTP，其他服务须使用 HTTPS"
    }

    /// Throws `Problem.message` if a speech endpoint is disallowed under this policy.
    public func validateSpeechEndpoint(_ endpoint: SpeechServiceEndpoint, allowLAN: Bool = false) throws {
        if let reason = speechEndpointRejectionReason(endpoint, allowLAN: allowLAN) {
            throw Problem.message(reason)
        }
    }

    /// Evaluates whether a `CameraGatewayEndpoint` (e.g. local/LAN `go2rtc`) is permitted under this policy.
    ///
    /// - In `.local`: allows loopback (`127.0.0.1` / `localhost` / `::1`), allows RFC1918 private IPv4 /
    ///   `.local` mDNS hosts when `allowLAN == true`, and strictly rejects all public internet camera gateways.
    /// - In `.hybrid` / `.realtime`: allows loopback/LAN HTTP or valid HTTPS endpoints.
    public func allowsCameraGateway(_ endpoint: CameraGatewayEndpoint, allowLAN: Bool = false) -> Bool {
        let scheme = endpoint.baseURL.scheme?.lowercased()
        let isLocalNet = endpoint.isLoopback || endpoint.isLAN
        guard scheme == "https" || (scheme == "http" && isLocalNet) else {
            return false
        }
        switch self {
        case .local:
            if endpoint.isLoopback { return true }
            if allowLAN, endpoint.isLAN { return true }
            return false
        case .hybrid, .realtime:
            return true
        }
    }

    /// Returns a clear Chinese rejection reason if a camera gateway endpoint is blocked under this policy, or `nil` when allowed.
    public func cameraGatewayRejectionReason(_ endpoint: CameraGatewayEndpoint, allowLAN: Bool = false) -> String? {
        if allowsCameraGateway(endpoint, allowLAN: allowLAN) { return nil }
        let host = endpoint.baseURL.host ?? endpoint.baseURL.absoluteString
        if self == .local {
            if endpoint.isLAN, !allowLAN {
                return "当前为本地数据策略（Local），局域网摄像头网关「\(host)」未获明确授权，已阻止访问；请开启局域网授权后再试"
            }
            return "当前为本地数据策略（Local），已阻止访问公网摄像头网关「\(host)」；请改用局域网网关地址"
        }
        return "摄像头网关「\(host)」不符合当前数据策略要求，仅本机/局域网地址允许 HTTP，其他地址须使用 HTTPS"
    }

    /// Throws `Problem.message` if a camera gateway endpoint is disallowed under this policy.
    public func validateCameraGateway(_ endpoint: CameraGatewayEndpoint, allowLAN: Bool = false) throws {
        if let reason = cameraGatewayRejectionReason(endpoint, allowLAN: allowLAN) {
            throw Problem.message(reason)
        }
    }

    /// Evaluates whether an MCP server transport is permitted under this policy.
    ///
    /// - Local stdio subprocesses (`isStdio == true`) are permitted across policies.
    /// - HTTP MCP servers require a valid `http`/`https` URL with a non-empty host.
    /// - In `.local`, non-loopback HTTP MCP endpoints are rejected unless `allowLAN == true`
    ///   and the host is a valid LAN host (RFC1918 IPv4 or `.local` mDNS).
    public func allowsMCPServer(url: URL?, isStdio: Bool, allowLAN: Bool = false) -> Bool {
        mcpRejectionReason(url: url, isStdio: isStdio, allowLAN: allowLAN) == nil
    }

    /// Returns a clear Chinese explanation when an MCP server is blocked, or `nil` when permitted.
    public func mcpRejectionReason(url: URL?, isStdio: Bool, allowLAN: Bool = false) -> String? {
        if isStdio { return nil }
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return "MCP HTTP 服务地址无效，请填写有效的 http:// 或 https:// 地址"
        }
        switch self {
        case .local:
            if Self.isLoopbackHost(host) { return nil }
            if allowLAN, Self.isLANHost(host) { return nil }
            if Self.isLANHost(host) {
                return "当前为本地数据策略（Local），已阻止访问未授权的局域网 MCP 服务「\(host)」；请明确授权局域网访问或切换至混合/原生实时模式"
            }
            return "当前为本地数据策略（Local），已阻止向外部 HTTP MCP 服务「\(host)」发起出网请求；请改用本机回环或 stdio MCP 服务，或切换至混合/原生实时模式"
        case .hybrid, .realtime:
            return nil
        }
    }

    /// Throws `Problem.message` when an MCP server is disallowed under this policy.
    public func validateMCPServer(url: URL?, isStdio: Bool, allowLAN: Bool = false) throws {
        if let reason = mcpRejectionReason(url: url, isStdio: isStdio, allowLAN: allowLAN) {
            throw Problem.message(reason)
        }
    }

    /// Convenience check for `MCPServerConfig`.
    public func allowsMCPServer(_ config: MCPServerConfig, allowLAN: Bool = false) -> Bool {
        switch config.transport {
        case .http(let rawURL, _):
            allowsMCPServer(url: URL(string: rawURL), isStdio: false, allowLAN: allowLAN)
        case .stdio:
            allowsMCPServer(url: nil, isStdio: true, allowLAN: allowLAN)
        }
    }

    /// Convenience throwing validation for `MCPServerConfig`.
    public func validateMCPServer(_ config: MCPServerConfig, allowLAN: Bool = false) throws {
        switch config.transport {
        case .http(let rawURL, _):
            try validateMCPServer(url: URL(string: rawURL), isStdio: false, allowLAN: allowLAN)
        case .stdio:
            try validateMCPServer(url: nil, isStdio: true, allowLAN: allowLAN)
        }
    }

    // MARK: - Deterministic Host Classification

    /// Returns `true` strictly for loopback hosts (`localhost`, `127.0.0.0/8`, `::1`).
    public static func isLoopbackHost(_ host: String) -> Bool {
        guard let normalized = normalizeHost(host) else { return false }
        let withoutTrailingDot = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        if withoutTrailingDot == "localhost" || withoutTrailingDot == "::1" || withoutTrailingDot == "0:0:0:0:0:0:0:1" {
            return true
        }
        if let ipv4 = parseStrictIPv4(withoutTrailingDot) {
            return ipv4.0 == 127
        }
        return false
    }

    /// Returns `true` for loopback hosts, RFC1918 private IPv4 addresses
    /// (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), and `.local` mDNS hostnames.
    /// Never treats arbitrary public domains or CGNAT/Tailscale (`100.64.0.0/10`) as LAN.
    public static func isLANHost(_ host: String) -> Bool {
        guard let normalized = normalizeHost(host) else { return false }
        if isLoopbackHost(normalized) { return true }

        let withoutTrailingDot = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        guard !withoutTrailingDot.isEmpty else { return false }

        if let ipv4 = parseStrictIPv4(withoutTrailingDot) {
            if ipv4.0 == 10 { return true }
            if ipv4.0 == 172 && (16...31).contains(ipv4.1) { return true }
            if ipv4.0 == 192 && ipv4.1 == 168 { return true }
            return false
        }

        return isValidMDNSLocalHostname(withoutTrailingDot)
    }

    /// Returns `true` strictly for user-owned Tailscale private overlay hosts:
    /// CGNAT IPv4 (`100.64.0.0/10`) or Tailscale MagicDNS (`.ts.net`).
    /// Never classifies public domains or cloud AI endpoints as Tailscale hosts.
    public static func isTailscaleRemoteHost(_ host: String) -> Bool {
        guard let normalized = normalizeHost(host) else { return false }
        let withoutTrailingDot = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        guard !withoutTrailingDot.isEmpty else { return false }
        if let ipv4 = parseStrictIPv4(withoutTrailingDot) {
            return ipv4.0 == 100 && (64...127).contains(ipv4.1)
        }
        return isValidTailscaleMagicDNSHostname(withoutTrailingDot)
    }

    private static func isValidTailscaleMagicDNSHostname(_ host: String) -> Bool {
        guard host.hasSuffix(".ts.net"), host.count > ".ts.net".count else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3,
              labels[labels.count - 2] == "ts",
              labels[labels.count - 1] == "net" else { return false }
        for label in labels.dropLast(2) {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            guard label.allSatisfy({ ch in
                ch.isASCII && (ch.isLowercase || ch.isNumber || ch == "-")
            }) else { return false }
        }
        return true
    }

    private static func normalizeHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "?" || $0 == "#" }) else {
            return nil
        }
        if trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
            guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 else { return nil }
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func parseStrictIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets = [UInt8]()
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return nil }
            // Reject ambiguous leading zeros (e.g. "010" or "0127") while allowing "0".
            if part.count > 1, part.first == "0" { return nil }
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt8(part) else { return nil }
            octets.append(value)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }

    private static func isValidMDNSLocalHostname(_ host: String) -> Bool {
        guard host.hasSuffix(".local"), host.count > ".local".count else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.last == "local" else { return false }
        for label in labels.dropLast() {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            guard label.allSatisfy({ ch in
                ch.isASCII && (ch.isLowercase || ch.isNumber || ch == "-")
            }) else { return false }
        }
        return true
    }
}
