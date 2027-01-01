import Foundation

// MARK: - Transparent Data & Action Audit Ledger

public enum AuditSource: String, Codable, CaseIterable, Sendable {
    case mac
    case iphone

    public var label: String {
        switch self {
        case .mac: "Mac"
        case .iphone: "iPhone"
        }
    }
}

public enum AuditRoute: String, Codable, CaseIterable, Sendable {
    case fastPath
    case localLLM
    case cloud
    case realtime

    public var label: String {
        switch self {
        case .fastPath: "本地快通道"
        case .localLLM: "本地模型"
        case .cloud: "云端规划"
        case .realtime: "云端实时语音"
        }
    }
}

public enum AuditOutbound: String, Codable, CaseIterable, Sendable {
    case none
    case lanHomeAssistant
    case cloud

    public var label: String {
        switch self {
        case .none: "零外连（本机）"
        case .lanHomeAssistant: "仅局域网（Home Assistant）"
        case .cloud: "云端"
        }
    }
}

public enum AuditFilter: String, CaseIterable, Sendable {
    case all
    case localOnly
    case cloud
    case deviceChanges

    public var label: String {
        switch self {
        case .all: "全部"
        case .localOnly: "仅本地"
        case .cloud: "云端"
        case .deviceChanges: "有设备改动"
        }
    }
}

// MARK: - Automatic Secret Redaction

public enum AuditRedactor {
    private static let patterns: [NSRegularExpression] = {
        let rawPatterns = [
            // OpenAI / compatible API keys (e.g. sk-..., sk-proj-...)
            #"sk-[A-Za-z0-9_\-]{8,}"#,
            // Google / Gemini API keys
            #"AIza[A-Za-z0-9_\-]{12,}"#,
            // GitHub PATs
            #"gh[pousr]_[A-Za-z0-9]{12,}"#,
            // Bearer tokens
            #"(?i)Bearer\s+[A-Za-z0-9._\-+/=]{6,}"#,
            // JWTs
            #"eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#,
            // Key-value secrets / tokens / keychain values
            #"(?i)(api[_-]?key|access[_-]?token|refresh[_-]?token|token|secret|password|passwd|authorization|keychain)\s*[:=]\s*[^\s,;'"）)]+"#,
            // Inline base64 data URIs (never leak raw image payloads into audit logs)
            #"(?i)data:image/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=]+"#
        ]
        return rawPatterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    public static func redact(_ raw: String, maxLength: Int = 180) -> String {
        var text = raw
        for regex in patterns {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "[REDACTED]")
        }
        let filtered = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let collapsed = String(String.UnicodeScalarView(filtered))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }
}

// MARK: - Audit Entry & Summary Stats

public struct AuditLogEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let timestamp: Date
    public let memberName: String
    public let source: AuditSource
    public let route: AuditRoute
    public let outbound: AuditOutbound
    public let summary: String
    public let actionsExecuted: [String]
    public let verified: Bool
    public let latencyMs: Int
    public let canceled: Bool

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        memberName: String = "默认成员",
        source: AuditSource,
        route: AuditRoute,
        outbound: AuditOutbound,
        summary: String,
        actionsExecuted: [String] = [],
        verified: Bool = true,
        latencyMs: Int = 0,
        canceled: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        let cleanMember = AuditRedactor.redact(memberName, maxLength: 32)
        self.memberName = cleanMember.isEmpty ? "默认成员" : cleanMember
        self.source = source
        self.route = route
        self.outbound = outbound
        self.summary = AuditRedactor.redact(summary, maxLength: 180)
        self.actionsExecuted = actionsExecuted.prefix(12).map { AuditRedactor.redact($0, maxLength: 120) }
        self.verified = verified
        self.latencyMs = max(0, latencyMs)
        self.canceled = canceled
    }

    public var hasDeviceChange: Bool {
        if outbound == .lanHomeAssistant { return true }
        return actionsExecuted.contains { action in
            action.contains("已打开") || action.contains("已关闭") || action.contains("亮度")
                || action.contains("场景") || action.contains("设备")
        }
    }

    public func matches(_ filter: AuditFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .localOnly:
            return outbound != .cloud
        case .cloud:
            return outbound == .cloud
        case .deviceChanges:
            return hasDeviceChange
        }
    }

    public func redacted() -> AuditLogEntry {
        AuditLogEntry(
            id: id,
            timestamp: timestamp,
            memberName: memberName,
            source: source,
            route: route,
            outbound: outbound,
            summary: summary,
            actionsExecuted: actionsExecuted,
            verified: verified,
            latencyMs: latencyMs,
            canceled: canceled
        )
    }

    /// Unified audit verification rule:
    /// - Any warning or cancellation is unverified (`false`).
    /// - Any turn whose user intent required tool execution (home query/control/app launch) MUST have
    ///   at least one real action in `actionsExecuted` to be marked `verified == true`.
    public static func resolveVerified(
        actionsExecuted: [String],
        warning: Bool,
        canceled: Bool,
        requiresActionExecution: Bool
    ) -> Bool {
        if warning || canceled { return false }
        if requiresActionExecution && actionsExecuted.isEmpty { return false }
        return true
    }
}

public struct AuditSummaryStats: Equatable, Sendable {
    public let total: Int
    public let cloudOutboundCount: Int
    public let localOnlyCount: Int
    public let deviceChangeCount: Int

    public init(total: Int, cloudOutboundCount: Int, localOnlyCount: Int, deviceChangeCount: Int) {
        self.total = total
        self.cloudOutboundCount = cloudOutboundCount
        self.localOnlyCount = localOnlyCount
        self.deviceChangeCount = deviceChangeCount
    }

    public var headline: String {
        "最近 \(total) 条中云端外连 \(cloudOutboundCount) 次"
    }
}

// MARK: - Bounded Local JSONL Audit Store

/// Local bounded JSONL audit store (default 500 entries) with automatic secret redaction.
/// Never performs network I/O and never persists API keys or tokens.
public actor AuditLogStore {
    public static let defaultMaxEntries = 500

    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("audit-log.jsonl")
    }()

    private let fileURL: URL
    private let maxEntries: Int
    private var entries: [AuditLogEntry] = []
    private var loaded = false

    public init(fileURL: URL = AuditLogStore.defaultURL, maxEntries: Int = AuditLogStore.defaultMaxEntries) {
        self.fileURL = fileURL
        self.maxEntries = max(1, maxEntries)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8), !raw.isEmpty else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var parsed = [AuditLogEntry]()
        for line in raw.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let item = try? decoder.decode(AuditLogEntry.self, from: data) else { continue }
            parsed.append(item.redacted())
        }
        if parsed.count > maxEntries {
            parsed = Array(parsed.suffix(maxEntries))
        }
        entries = parsed
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var lines = [String]()
        lines.reserveCapacity(entries.count)
        for item in entries {
            let data = try encoder.encode(item)
            if let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let body = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        try Data(body.utf8).write(to: fileURL, options: .atomic)
    }

    @discardableResult
    public func record(_ entry: AuditLogEntry) -> AuditLogEntry {
        ensureLoaded()
        let safe = entry.redacted()
        entries.append(safe)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        try? persist()
        return safe
    }

    public func list(filter: AuditFilter = .all, limit: Int = 100) -> [AuditLogEntry] {
        ensureLoaded()
        let capped = max(1, limit)
        return entries
            .reversed()
            .filter { $0.matches(filter) }
            .prefix(capped)
            .map { $0 }
    }

    public func stats(recentCount: Int = 100) -> AuditSummaryStats {
        ensureLoaded()
        let slice = Array(entries.suffix(max(1, recentCount)))
        let cloudCount = slice.filter { $0.outbound == .cloud }.count
        let localCount = slice.count - cloudCount
        let deviceCount = slice.filter(\.hasDeviceChange).count
        return AuditSummaryStats(
            total: slice.count,
            cloudOutboundCount: cloudCount,
            localOnlyCount: localCount,
            deviceChangeCount: deviceCount
        )
    }

    public func count() -> Int {
        ensureLoaded()
        return entries.count
    }

    public func clearAll() throws {
        ensureLoaded()
        entries = []
        try persist()
    }
}
