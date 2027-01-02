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
    public static let maxAliases = 8
    public static let maxAliasLength = 16
    public static let maxRelationshipLength = 32
    public static let maxPreferences = 12
    public static let maxPreferenceLength = 60
    public static let maxVisualTraitsLength = 120

    public let id: String
    public var name: String
    public var role: FamilyRole
    public var deviceIdentifier: String?
    public var memoryScope: String
    public var createdAt: Date
    /// Optional nicknames / callouts (e.g. "爸爸", "妈妈", "宝宝").
    public var aliases: [String]
    /// Optional household relationship / identity note.
    public var relationship: String?
    /// Daily habits and preferences list.
    public var preferences: [String]
    /// Optional pure-text appearance/clothing traits (NEVER stores face photos or biometric embeddings).
    public var visualTraits: String?
    /// Explicit opt-in allowing `camera_look` (local vision only, owner/member only) to reference `visualTraits`.
    public var visualRecognitionOptIn: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, role, deviceIdentifier, memoryScope, createdAt
        case aliases, relationship, preferences, visualTraits, visualRecognitionOptIn
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        role: FamilyRole = .member,
        deviceIdentifier: String? = nil,
        memoryScope: String? = nil,
        createdAt: Date = Date(),
        aliases: [String] = [],
        relationship: String? = nil,
        preferences: [String] = [],
        visualTraits: String? = nil,
        visualRecognitionOptIn: Bool = false
    ) {
        let cleanName = Self.cleanSingleLine(name, maxLength: 32)
        self.id = id
        self.name = cleanName
        self.role = role
        let cleanDevice = deviceIdentifier.map { Self.cleanSingleLine($0, maxLength: 64) }
        self.deviceIdentifier = (cleanDevice?.isEmpty == false) ? cleanDevice : nil
        let rawScope = memoryScope.map { Self.cleanSingleLine($0, maxLength: 32) } ?? ""
        if rawScope.isEmpty {
            self.memoryScope = cleanName.isEmpty ? "家庭" : cleanName
        } else {
            self.memoryScope = rawScope
        }
        self.createdAt = createdAt
        self.aliases = Self.normalizeStringList(aliases, maxItems: Self.maxAliases, maxLength: Self.maxAliasLength)
        let cleanRel = relationship.map { Self.cleanSingleLine($0, maxLength: Self.maxRelationshipLength) }
        self.relationship = (cleanRel?.isEmpty == false) ? cleanRel : nil
        self.preferences = Self.normalizeStringList(preferences, maxItems: Self.maxPreferences, maxLength: Self.maxPreferenceLength)
        let cleanTraits = visualTraits.map { Self.cleanSingleLine($0, maxLength: Self.maxVisualTraitsLength) }
        self.visualTraits = (cleanTraits?.isEmpty == false) ? cleanTraits : nil
        self.visualRecognitionOptIn = visualRecognitionOptIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        let decodedName = Self.cleanSingleLine(try c.decode(String.self, forKey: .name), maxLength: 32)
        let decodedRole = try c.decodeIfPresent(FamilyRole.self, forKey: .role) ?? .member
        let decodedDevice = try c.decodeIfPresent(String.self, forKey: .deviceIdentifier)
        let decodedScope = try c.decodeIfPresent(String.self, forKey: .memoryScope)
        let decodedCreatedAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        let decodedAliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        let decodedRelationship = try c.decodeIfPresent(String.self, forKey: .relationship)
        let decodedPreferences = try c.decodeIfPresent([String].self, forKey: .preferences) ?? []
        let decodedTraits = try c.decodeIfPresent(String.self, forKey: .visualTraits)
        let decodedOptIn = try c.decodeIfPresent(Bool.self, forKey: .visualRecognitionOptIn) ?? false
        self.init(
            id: decodedID,
            name: decodedName,
            role: decodedRole,
            deviceIdentifier: decodedDevice,
            memoryScope: decodedScope,
            createdAt: decodedCreatedAt,
            aliases: decodedAliases,
            relationship: decodedRelationship,
            preferences: decodedPreferences,
            visualTraits: decodedTraits,
            visualRecognitionOptIn: decodedOptIn
        )
    }

    /// Preferred short callout used in conversation and visual recognition prompts.
    public var preferredCallout: String {
        if let firstAlias = aliases.first, !firstAlias.isEmpty {
            return firstAlias
        }
        return name
    }

    /// Returns `true` when `query` matches either `name` or any configured `aliases` (case-insensitive).
    public func matchesNameOrAlias(_ query: String) -> Bool {
        let clean = Self.cleanSingleLine(query, maxLength: 32)
        guard !clean.isEmpty else { return false }
        if name.caseInsensitiveCompare(clean) == .orderedSame { return true }
        if aliases.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { return true }
        let compact = clean.filter { !$0.isWhitespace }
        if name.filter({ !$0.isWhitespace }).caseInsensitiveCompare(compact) == .orderedSame { return true }
        return aliases.contains { $0.filter({ !$0.isWhitespace }).caseInsensitiveCompare(compact) == .orderedSame }
    }

    /// Compact, sanitized conversation context snippet for the currently active member (strictly bounded).
    public func conversationProfileContext(maxChars: Int = 220) -> String {
        var parts = [String]()
        let calloutPart: String = {
            if aliases.isEmpty {
                return "当前活跃家庭成员：\(name)（\(role.shortLabel)）"
            }
            return "当前活跃家庭成员：\(name)（称呼：\(aliases.prefix(3).joined(separator: "/"))，\(role.shortLabel)）"
        }()
        parts.append(calloutPart)
        if let relationship, !relationship.isEmpty {
            parts.append("关系：\(relationship)")
        }
        if !preferences.isEmpty {
            parts.append("偏好习惯：\(preferences.prefix(4).joined(separator: "；"))")
        }
        let joined = parts.joined(separator: "；")
        let safe = AuditRedactor.redact(joined, maxLength: max(40, maxChars))
        return safe
    }

    /// Builds a minimal, sanitized text-only visual traits table strictly for opted-in members
    /// (`visualRecognitionOptIn == true` and non-empty `visualTraits`). Never includes roles,
    /// device IDs, preferences, or private metadata; strictly bounded to avoid prompt bloat.
    public static func visualRecognitionTable(
        from members: [FamilyMember],
        maxMembers: Int = 8,
        maxChars: Int = 360
    ) -> String? {
        let eligible = members.filter { member in
            member.visualRecognitionOptIn
                && !(member.visualTraits?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        guard !eligible.isEmpty else { return nil }
        let sorted = eligible.sorted { lhs, rhs in
            if lhs.role == .owner && rhs.role != .owner { return true }
            if lhs.role != .owner && rhs.role == .owner { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        var lines = [String]()
        var total = 0
        for member in sorted.prefix(max(1, maxMembers)) {
            guard let traits = member.visualTraits?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !traits.isEmpty else { continue }
            let callout: String = {
                if let alias = member.aliases.first, !alias.isEmpty, alias != member.name {
                    return "\(alias)（\(member.name)）"
                }
                return member.name
            }()
            let safeCallout = AuditRedactor.redact(callout, maxLength: 28)
            let safeTraits = AuditRedactor.redact(traits, maxLength: 96)
            let line = "- \(safeCallout)：\(safeTraits)"
            if total + line.count + (lines.isEmpty ? 0 : 1) > maxChars {
                break
            }
            lines.append(line)
            total += line.count + 1
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    public static func cleanSingleLine(_ raw: String, maxLength: Int) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let collapsed = String(String.UnicodeScalarView(filtered))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength))
    }

    public static func normalizeStringList(_ raw: [String], maxItems: Int, maxLength: Int) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for item in raw {
            let clean = cleanSingleLine(item, maxLength: maxLength)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(clean)
            if result.count >= maxItems { break }
        }
        return result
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

/// Public alias matching household member profile terminology.
public typealias FamilyMemberProfile = FamilyMember

// MARK: - Conversational Family Member Profile Tool Schema & Approval Token

public enum FamilyMemberAction: String, CaseIterable, Codable, Sendable {
    case list
    case upsert
    case switchActive = "switch_active"
    case delete

    public var label: String {
        switch self {
        case .list: "查看家庭成员档案"
        case .upsert: "更新家庭成员档案"
        case .switchActive: "切换当前活跃成员"
        case .delete: "删除家庭成员档案"
        }
    }

    public var isReadOnly: Bool { self == .list }
}

public struct FamilyMemberPayload: Codable, Equatable, Sendable {
    public let action: FamilyMemberAction
    public let name: String?
    public let aliases: [String]?
    public let relationship: String?
    public let role: String?
    public let preferences: [String]?
    public let visualTraits: String?
    public let visualRecognitionOptIn: Bool?

    public init(
        action: FamilyMemberAction,
        name: String? = nil,
        aliases: [String]? = nil,
        relationship: String? = nil,
        role: String? = nil,
        preferences: [String]? = nil,
        visualTraits: String? = nil,
        visualRecognitionOptIn: Bool? = nil
    ) {
        self.action = action
        self.name = name
        self.aliases = aliases
        self.relationship = relationship
        self.role = role
        self.preferences = preferences
        self.visualTraits = visualTraits
        self.visualRecognitionOptIn = visualRecognitionOptIn
    }

    public func encodedText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard let text = String(data: data, encoding: .utf8), text.count <= 600 else {
            throw Problem.message("成员档案参数过长，请精简后再试。")
        }
        return text
    }

    public static func decode(from text: String) throws -> FamilyMemberPayload {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(FamilyMemberPayload.self, from: data) else {
            throw Problem.message("没太听明白要如何管理家庭成员档案，麻烦再说一遍。")
        }
        return decoded
    }
}

/// Compile-time approval token for conversational family member profile actions.
/// Initializer is strictly `internal` so external modules must pass `ExecutionPolicy.evaluateFamilyMember(...)`.
public struct FamilyMemberResolvedAction: Equatable, Sendable {
    public let action: FamilyMemberAction
    public let payload: FamilyMemberPayload
    public let targetMember: FamilyMember?
    public let resolvedRole: FamilyRole?
    public let rawUtterance: String
    public let downgradedFromQuestion: Bool

    init(
        action: FamilyMemberAction,
        payload: FamilyMemberPayload,
        targetMember: FamilyMember? = nil,
        resolvedRole: FamilyRole? = nil,
        rawUtterance: String = "",
        downgradedFromQuestion: Bool = false
    ) {
        self.action = action
        self.payload = payload
        self.targetMember = targetMember
        self.resolvedRole = resolvedRole
        self.rawUtterance = rawUtterance
        self.downgradedFromQuestion = downgradedFromQuestion
    }
}

public enum FamilyMemberDecision: Equatable, Sendable {
    case allow(FamilyMemberResolvedAction)
    case deny(message: String)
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
    public static let defaultURL: URL = JarvisStorage.directory.appendingPathComponent("family-members.json")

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
        memoryScope: String? = nil,
        aliases: [String] = [],
        relationship: String? = nil,
        preferences: [String] = [],
        visualTraits: String? = nil,
        visualRecognitionOptIn: Bool = false
    ) throws -> FamilyMember {
        ensureLoaded()
        let cleanName = FamilyMember.cleanSingleLine(name, maxLength: 32)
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
            memoryScope: memoryScope,
            aliases: aliases,
            relationship: relationship,
            preferences: preferences,
            visualTraits: visualTraits,
            visualRecognitionOptIn: visualRecognitionOptIn
        )
        members.append(member)
        try persist()
        return member
    }

    @discardableResult
    public func upsert(_ member: FamilyMember) throws -> FamilyMember {
        ensureLoaded()
        let cleanName = FamilyMember.cleanSingleLine(member.name, maxLength: 32)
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

    /// Incrementally updates a member profile (aliases, relationship, role, preferences, visualTraits, opt-in).
    @discardableResult
    public func updateProfile(
        id: String,
        name: String? = nil,
        appendAliases: [String]? = nil,
        relationship: String? = nil,
        role: FamilyRole? = nil,
        appendPreferences: [String]? = nil,
        visualTraits: String? = nil,
        visualRecognitionOptIn: Bool? = nil
    ) throws -> FamilyMember {
        ensureLoaded()
        guard let idx = members.firstIndex(where: { $0.id == id }) else {
            throw Problem.message("未找到该家庭成员")
        }
        var target = members[idx]
        if let name {
            let clean = FamilyMember.cleanSingleLine(name, maxLength: 32)
            if !clean.isEmpty { target.name = clean }
        }
        if let appendAliases, !appendAliases.isEmpty {
            target.aliases = FamilyMember.normalizeStringList(
                target.aliases + appendAliases,
                maxItems: FamilyMember.maxAliases,
                maxLength: FamilyMember.maxAliasLength
            )
        }
        if let relationship {
            let clean = FamilyMember.cleanSingleLine(relationship, maxLength: FamilyMember.maxRelationshipLength)
            target.relationship = clean.isEmpty ? nil : clean
        }
        if let role {
            target.role = role
        }
        if let appendPreferences, !appendPreferences.isEmpty {
            target.preferences = FamilyMember.normalizeStringList(
                target.preferences + appendPreferences,
                maxItems: FamilyMember.maxPreferences,
                maxLength: FamilyMember.maxPreferenceLength
            )
        }
        if let visualTraits {
            let clean = FamilyMember.cleanSingleLine(visualTraits, maxLength: FamilyMember.maxVisualTraitsLength)
            target.visualTraits = clean.isEmpty ? nil : clean
        }
        if let visualRecognitionOptIn {
            target.visualRecognitionOptIn = visualRecognitionOptIn
        }
        members[idx] = target
        try persist()
        return target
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

    /// Removes a member while refusing to delete the last remaining `.owner`.
    @discardableResult
    public func removeSafely(id: String) throws -> FamilyMember {
        ensureLoaded()
        guard let idx = members.firstIndex(where: { $0.id == id }) else {
            throw Problem.message("未找到该家庭成员")
        }
        let target = members[idx]
        if target.role == .owner {
            let ownerCount = members.filter { $0.role == .owner }.count
            if ownerCount <= 1 {
                throw Problem.message("至少需要保留一位家长主人，不能删除最后一位主人档案。")
            }
        }
        members.remove(at: idx)
        try persist()
        return target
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

    /// Finds a member by exact name first, then by alias (case-insensitive).
    public func find(nameOrAlias query: String) -> FamilyMember? {
        ensureLoaded()
        let clean = FamilyMember.cleanSingleLine(query, maxLength: 32)
        guard !clean.isEmpty else { return nil }
        if let exact = members.first(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            return exact
        }
        return members.first { $0.matchesNameOrAlias(clean) }
    }

    public func find(deviceIdentifier: String) -> FamilyMember? {
        ensureLoaded()
        let clean = deviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return members.first { $0.deviceIdentifier?.caseInsensitiveCompare(clean) == .orderedSame }
    }

    /// Builds a sanitized, length-bounded text-only visual recognition reference table
    /// strictly for opted-in members.
    public func visualRecognitionPromptTable(maxMembers: Int = 8, maxChars: Int = 360) -> String? {
        ensureLoaded()
        return FamilyMember.visualRecognitionTable(from: members, maxMembers: maxMembers, maxChars: maxChars)
    }

    public func clearAll() throws {
        ensureLoaded()
        members = []
        try persist()
    }
}
