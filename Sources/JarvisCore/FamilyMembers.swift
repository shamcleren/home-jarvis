import Foundation
import JarvisLink

// MARK: - Multi-Member Family Roles & Profiles

public enum FamilyRole: String, CaseIterable, Codable, Sendable {
    case owner
    case member
    case child
    case guest

    public var label: String {
        switch self {
        case .owner: "家长 / 主人"
        case .member: "成人成员"
        case .child: "儿童"
        case .guest: "访客"
        }
    }

    public var shortLabel: String {
        switch self {
        case .owner: "家长"
        case .member: "成员"
        case .child: "儿童"
        case .guest: "访客"
        }
    }

    /// True for roles that operate under gentle household safety guardrails.
    public var isRestricted: Bool {
        self == .child || self == .guest
    }

    public var permissionSummary: String {
        switch self {
        case .owner, .member:
            return "日常可逆控制免确认，真高危与敏感设备需确认"
        case .child, .guest:
            return "仅允许只读状态查询、问答聊天、基础媒体、普通计时器与查看清单；敏感写操作、Mac 控制与清空记忆自动拦截"
        }
    }

    /// Gentle spoken Mandarin guardrail prompt when a restricted member attempts a protected action.
    public static let restrictedActionPrompt = "这个操作需要家里大人来确认哦。"
}

public struct FamilyMember: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var role: FamilyRole
    public var deviceIdentifier: String?
    public var memoryScope: String
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        role: FamilyRole = .member,
        deviceIdentifier: String? = nil,
        memoryScope: String? = nil,
        createdAt: Date = Date()
    ) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.name = cleanName
        self.role = role
        let cleanDevice = deviceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceIdentifier = (cleanDevice?.isEmpty == false) ? cleanDevice : nil
        let rawScope = memoryScope?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawScope.isEmpty {
            self.memoryScope = cleanName.isEmpty ? "家庭" : cleanName
        } else {
            self.memoryScope = rawScope
        }
        self.createdAt = createdAt
    }

    /// Resolves the effective `MemoryScope` for memory reads/writes.
    /// Restricted roles (`child` / `guest`) are always isolated to their own personal scope
    /// so they never overwrite shared family memory or another member's private memory.
    public func effectiveMemoryScope() -> MemoryScope {
        if role.isRestricted {
            let scopeName = memoryScope.trimmingCharacters(in: .whitespacesAndNewlines)
            if !scopeName.isEmpty && scopeName != "家庭" && scopeName != "家庭共享" {
                return .personal(scopeName)
            }
            let fallback = name.isEmpty ? "成员" : name
            return .personal(fallback)
        }
        return MemoryScope.parse(memoryScope, member: name.isEmpty ? nil : name)
    }

    /// Member identifier used when filtering `MemoryStore` visibility.
    public var memoryMemberKey: String? {
        switch effectiveMemoryScope() {
        case .shared:
            return name.isEmpty ? nil : name
        case .personal(let owner):
            return owner
        }
    }
}

// MARK: - Safe Family QR Pairing Payload (Zero Cloud Keys)

/// Safe QR pairing payload for sharing one Mac mini hub across multiple family iPhones.
/// Strictly contains only LAN/Tailnet hub address, TLS-PSK pairing key, and member identity/role.
/// Cloud API keys (OpenAI / Gemini / etc.) are NEVER included.
public struct FamilyPairingPayload: Codable, Equatable, Sendable {
    public let version: Int
    public let hubHost: String
    public let hubPort: UInt16
    public let remoteHost: String?
    public let memberID: String
    public let memberName: String
    public let role: FamilyRole
    public let pairingKeyBase64: String

    public init(
        version: Int = 1,
        hubHost: String,
        hubPort: UInt16,
        remoteHost: String? = nil,
        memberID: String,
        memberName: String,
        role: FamilyRole,
        pairingKeyBase64: String
    ) {
        self.version = version
        self.hubHost = hubHost
        self.hubPort = hubPort
        let trimmedRemote = remoteHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remoteHost = (trimmedRemote?.isEmpty == false) ? trimmedRemote : nil
        self.memberID = memberID
        self.memberName = memberName
        self.role = role
        self.pairingKeyBase64 = pairingKeyBase64
    }

    public static func make(pairing: Pairing, member: FamilyMember) -> FamilyPairingPayload {
        FamilyPairingPayload(
            hubHost: pairing.host,
            hubPort: pairing.port,
            remoteHost: pairing.remoteHost,
            memberID: member.id,
            memberName: member.name,
            role: member.role,
            pairingKeyBase64: pairing.key.base64EncodedString()
        )
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public var summaryLine: String {
        let remotePart = remoteHost.map { " · 远程 \($0)" } ?? ""
        return "中枢 \(hubHost):\(hubPort)\(remotePart) · \(memberName)（\(role.shortLabel)）· 不含云端 API Key"
    }
}

// MARK: - Local JSON Family Member Store

public actor FamilyMemberStore {
    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("family-members.json")
    }()

    private let fileURL: URL
    private var members: [FamilyMember] = []
    private var loaded = false

    public init(fileURL: URL = FamilyMemberStore.defaultURL) {
        self.fileURL = fileURL
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([FamilyMember].self, from: data) {
            members = decoded
        }
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(members)
        try data.write(to: fileURL, options: .atomic)
    }

    public func list() -> [FamilyMember] {
        ensureLoaded()
        return members.sorted { lhs, rhs in
            if lhs.role == .owner && rhs.role != .owner { return true }
            if lhs.role != .owner && rhs.role == .owner { return false }
            return lhs.createdAt < rhs.createdAt
        }
    }

    @discardableResult
    public func add(
        name: String,
        role: FamilyRole = .member,
        deviceIdentifier: String? = nil,
        memoryScope: String? = nil
    ) throws -> FamilyMember {
        ensureLoaded()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw Problem.message("成员名称不能为空")
        }
        if members.contains(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            throw Problem.message("家庭成员「\(cleanName)」已存在")
        }
        let member = FamilyMember(
            name: cleanName,
            role: role,
            deviceIdentifier: deviceIdentifier,
            memoryScope: memoryScope
        )
        members.append(member)
        try persist()
        return member
    }

    @discardableResult
    public func upsert(_ member: FamilyMember) throws -> FamilyMember {
        ensureLoaded()
        let cleanName = member.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw Problem.message("成员名称不能为空")
        }
        var updated = member
        updated.name = cleanName
        if let idx = members.firstIndex(where: { $0.id == member.id }) {
            members[idx] = updated
        } else {
            members.append(updated)
        }
        try persist()
        return updated
    }

    @discardableResult
    public func updateRole(id: String, role: FamilyRole) throws -> FamilyMember {
        ensureLoaded()
        guard let idx = members.firstIndex(where: { $0.id == id }) else {
            throw Problem.message("未找到该家庭成员")
        }
        members[idx].role = role
        let updated = members[idx]
        try persist()
        return updated
    }

    @discardableResult
    public func remove(id: String) throws -> Bool {
        ensureLoaded()
        let before = members.count
        members.removeAll { $0.id == id }
        guard members.count != before else { return false }
        try persist()
        return true
    }

    public func find(id: String) -> FamilyMember? {
        ensureLoaded()
        return members.first { $0.id == id }
    }

    public func find(name: String) -> FamilyMember? {
        ensureLoaded()
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return members.first { $0.name.caseInsensitiveCompare(clean) == .orderedSame }
    }

    public func find(deviceIdentifier: String) -> FamilyMember? {
        ensureLoaded()
        let clean = deviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return members.first { $0.deviceIdentifier?.caseInsensitiveCompare(clean) == .orderedSame }
    }

    public func clearAll() throws {
        ensureLoaded()
        members = []
        try persist()
    }
}
