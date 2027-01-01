import Foundation

// MARK: - Persistent Local Memory Store

public enum MemoryScope: Codable, Hashable, Sendable {
    case shared
    case personal(String)

    public var label: String {
        switch self {
        case .shared: "家庭共享"
        case .personal(let member): "个人(\(member))"
        }
    }

    public var shortLabel: String {
        switch self {
        case .shared: "家庭"
        case .personal(let member): member
        }
    }

    public static func parse(_ raw: String?, member: String?) -> MemoryScope {
        let clean = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = clean.lowercased()
        if clean.isEmpty || ["shared", "family", "home", "家庭", "家庭共享", "全家"].contains(lower) {
            return .shared
        }
        if ["personal", "private", "self", "me", "个人", "我", "自己"].contains(lower) {
            if let m = member?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                return .personal(m)
            }
            return .shared
        }
        return .personal(String(clean.prefix(24)))
    }
}

public struct MemoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let key: String
    public var value: String
    public var scope: MemoryScope
    public var tags: [String]
    public var updatedAt: Date

    /// Canonical fact text stored in this memory entry.
    public var fact: String { value }

    /// Concise human-readable fact line without duplicating key when key == value.
    public var displayFact: String {
        if key == value || value.hasPrefix(key + "：") || value.hasPrefix(key + ":") {
            return value
        }
        return "\(key)：\(value)"
    }

    public init(
        id: String = UUID().uuidString,
        key: String,
        value: String,
        scope: MemoryScope = .shared,
        tags: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.key = key
        self.value = value
        self.scope = scope
        self.tags = tags
        self.updatedAt = updatedAt
    }
}

/// Local atomic JSON store for long-term shared & per-member memories.
/// Zero cloud lock-in, zero hardcoded user data.
public actor MemoryStore {
    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("memory.json")
    }()

    private let fileURL: URL
    private let maxItems: Int
    private var items: [MemoryItem] = []
    private var loaded = false

    public init(fileURL: URL = MemoryStore.defaultURL, maxItems: Int = 200) {
        self.fileURL = fileURL
        self.maxItems = max(10, maxItems)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([MemoryItem].self, from: data) {
            items = decoded
        }
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }

    @discardableResult
    public func remember(
        key: String,
        value: String,
        scope: MemoryScope = .shared,
        tags: [String] = []
    ) throws -> MemoryItem {
        ensureLoaded()
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty, !cleanValue.isEmpty else {
            throw Problem.message("记忆的键和内容不能为空")
        }
        let cleanTags = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let now = Date()

        if let idx = items.firstIndex(where: { $0.scope == scope && $0.key.caseInsensitiveCompare(cleanKey) == .orderedSame }) {
            items[idx].value = cleanValue
            if !cleanTags.isEmpty { items[idx].tags = cleanTags }
            items[idx].updatedAt = now
            let updated = items[idx]
            try persist()
            return updated
        }

        let item = MemoryItem(key: cleanKey, value: cleanValue, scope: scope, tags: cleanTags, updatedAt: now)
        items.append(item)
        if items.count > maxItems {
            items.sort { $0.updatedAt > $1.updatedAt }
            items = Array(items.prefix(maxItems))
        }
        try persist()
        return item
    }

    @discardableResult
    public func rememberFact(
        _ fact: String,
        scope: MemoryScope = .shared,
        tags: [String] = []
    ) throws -> MemoryItem {
        let cleanFact = Self.cleanSingleLine(fact, maxLength: 160)
        guard !cleanFact.isEmpty else {
            throw Problem.message("还没听清要记住的内容，请再说一遍。")
        }
        let key = Self.deriveKey(from: cleanFact)
        return try remember(key: key, value: cleanFact, scope: scope, tags: tags)
    }

    @discardableResult
    public func update(
        id: String,
        key: String? = nil,
        fact: String,
        scope: MemoryScope,
        tags: [String] = []
    ) throws -> MemoryItem {
        ensureLoaded()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            throw Problem.message("没找到这条记忆。")
        }
        let cleanFact = Self.cleanSingleLine(fact, maxLength: 160)
        guard !cleanFact.isEmpty else {
            throw Problem.message("记忆内容不能为空。")
        }
        let cleanKey = (key.map { Self.cleanSingleLine($0, maxLength: 48) }).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.deriveKey(from: cleanFact)
        let cleanTags = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let updated = MemoryItem(
            id: items[idx].id,
            key: cleanKey,
            value: cleanFact,
            scope: scope,
            tags: cleanTags,
            updatedAt: Date()
        )
        items[idx] = updated
        try persist()
        return updated
    }

    public func list(member: String? = nil) -> [MemoryItem] {
        ensureLoaded()
        return items
            .filter { isVisible($0, to: member) }
            .sorted(by: Self.recentSort)
    }

    /// Returns all persisted memory items across all scopes for local governance UI.
    public func listAll() -> [MemoryItem] {
        ensureLoaded()
        return items.sorted(by: Self.recentSort)
    }

    public func search(query: String, member: String? = nil, limit: Int = 8) -> [MemoryItem] {
        ensureLoaded()
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let visible = items.filter { isVisible($0, to: member) }
        guard !cleanQuery.isEmpty else {
            return Array(visible.sorted(by: Self.recentSort).prefix(max(1, limit)))
        }
        let tokens = Self.extractSearchTokens(cleanQuery)
        let scored: [(MemoryItem, Int)] = visible.compactMap { item in
            let score = Self.matchScore(item: item, rawQuery: cleanQuery, tokens: tokens)
            return score > 0 ? (item, score) : nil
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return Self.recentSort(lhs.0, rhs.0)
            }
            .prefix(max(1, limit))
            .map(\.0)
    }

    @discardableResult
    public func forgetByID(_ id: String) throws -> Bool {
        ensureLoaded()
        let target = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        let before = items.count
        items.removeAll { $0.id == target }
        guard items.count != before else { return false }
        try persist()
        return true
    }

    @discardableResult
    public func forget(keyOrID: String, member: String? = nil) throws -> Bool {
        ensureLoaded()
        let target = keyOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        let before = items.count
        items.removeAll { item in
            guard isVisible(item, to: member) else { return false }
            return item.id == target || item.key.caseInsensitiveCompare(target) == .orderedSame
        }
        if items.count != before {
            try persist()
            return true
        }
        // Fallback: natural-language keyword match against visible memories (remove top-scoring match).
        let cleanQuery = target.lowercased()
        let tokens = Self.extractSearchTokens(cleanQuery)
        let best = items
            .filter { isVisible($0, to: member) }
            .compactMap { item -> (MemoryItem, Int)? in
                let score = Self.matchScore(item: item, rawQuery: cleanQuery, tokens: tokens)
                return score > 0 ? (item, score) : nil
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return Self.recentSort(lhs.0, rhs.0)
            }
            .first?.0
        guard let best else { return false }
        items.removeAll { $0.id == best.id }
        try persist()
        return true
    }

    public func clearAll() throws {
        ensureLoaded()
        items = []
        try persist()
    }

    /// Compact summary injected into system prompt, strictly bounded in item count and character budget.
    /// Deterministic ordering preserves local LLM KV-cache prefix stability across turns.
    public func promptContext(
        member: String? = nil,
        query: String? = nil,
        maxItems: Int = 8,
        maxChars: Int = 380
    ) -> String {
        let visible = list(member: member)
        guard !visible.isEmpty, maxItems > 0, maxChars > 40 else { return "" }

        let selected: [MemoryItem]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let relevant = search(query: query, member: member, limit: maxItems)
            let pickedIDs = Set(relevant.map(\.id))
            let remainder = visible.filter { !pickedIDs.contains($0.id) }
            selected = Array((relevant + remainder).prefix(maxItems))
        } else {
            selected = Array(visible.prefix(maxItems))
        }

        // Sort deterministically by (scope, key, id) so identical memory snapshots produce byte-identical prefixes.
        let ordered = selected.sorted(by: Self.stablePromptSort)

        var lines = [String]()
        var used = 0
        for item in ordered {
            let prefix = "[\(item.scope.shortLabel)]"
            let rawLine = "- \(prefix) \(item.displayFact)"
            let separator = lines.isEmpty ? 0 : 1
            let remaining = maxChars - used - separator
            guard remaining > 12 else { break }
            let line: String
            if rawLine.count <= remaining {
                line = rawLine
            } else {
                line = String(rawLine.prefix(remaining - 1)) + "…"
            }
            lines.append(line)
            used += separator + line.count
            if used >= maxChars { break }
        }
        return lines.joined(separator: "\n")
    }

    private static func recentSort(_ lhs: MemoryItem, _ rhs: MemoryItem) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.key != rhs.key { return lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func stablePromptSort(_ lhs: MemoryItem, _ rhs: MemoryItem) -> Bool {
        let lRank = lhs.scope == .shared ? 0 : 1
        let rRank = rhs.scope == .shared ? 0 : 1
        if lRank != rRank { return lRank < rRank }
        if lhs.scope.shortLabel != rhs.scope.shortLabel {
            return lhs.scope.shortLabel.localizedStandardCompare(rhs.scope.shortLabel) == .orderedAscending
        }
        if lhs.key != rhs.key { return lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func cleanSingleLine(_ raw: String, maxLength: Int) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let collapsed = String(String.UnicodeScalarView(filtered))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength))
    }

    private static func deriveKey(from fact: String) -> String {
        if fact.count <= 24 { return fact }
        return String(fact.prefix(24))
    }

    private static func extractSearchTokens(_ lowerQuery: String) -> [String] {
        let rawParts = lowerQuery
            .split { $0.isWhitespace || $0.isPunctuation }
            .map(String.init)
            .filter { !$0.isEmpty }
        var tokens = Set<String>(rawParts)
        // Add CJK 2-gram tokens so natural Chinese queries without spaces (e.g. "喜欢20%亮度") match accurately.
        for part in rawParts where part.count >= 4 {
            let chars = Array(part)
            for i in 0..<(chars.count - 1) {
                let bigram = String(chars[i...(i + 1)])
                if !["我的", "那个", "这条", "那条", "一下", "什么", "关于", "喜欢"].contains(bigram) {
                    tokens.insert(bigram)
                }
            }
        }
        return Array(tokens)
    }

    private static func matchScore(item: MemoryItem, rawQuery: String, tokens: [String]) -> Int {
        let hayKey = item.key.lowercased()
        let hayVal = item.value.lowercased()
        let hayTags = item.tags.joined(separator: " ").lowercased()
        var score = 0
        if hayKey.contains(rawQuery) { score += 6 }
        if hayVal.contains(rawQuery) { score += 5 }
        for token in tokens {
            if hayKey.contains(token) { score += 3 }
            if hayTags.contains(token) { score += 2 }
            if hayVal.contains(token) { score += 1 }
        }
        return score
    }

    private func isVisible(_ item: MemoryItem, to member: String?) -> Bool {
        switch item.scope {
        case .shared:
            return true
        case .personal(let owner):
            guard let member, !member.isEmpty else { return false }
            return owner.caseInsensitiveCompare(member) == .orderedSame
        }
    }
}

// MARK: - Generic Local Markdown / Obsidian Knowledge Vault Adapter

public struct KnowledgeVaultConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var rootPath: String
    /// Explicit relative subdirectories allowed for read-only search/read. Empty = deny all reads.
    public var allowedReadSubdirs: [String]
    /// Optional relative subdirectory allowed for append-only inbox quick notes. Empty = read-only.
    public var inboxSubdir: String
    /// Optional user-defined extra deny tokens (matched against path components / filenames).
    public var deniedPatterns: [String]

    public init(
        enabled: Bool = false,
        rootPath: String = "",
        allowedReadSubdirs: [String] = [],
        inboxSubdir: String = "",
        deniedPatterns: [String] = []
    ) {
        self.enabled = enabled
        self.rootPath = rootPath
        self.allowedReadSubdirs = allowedReadSubdirs
        self.inboxSubdir = inboxSubdir
        self.deniedPatterns = deniedPatterns
    }

    public static let defaultsKey = "jarvis.knowledgeVaultConfig"

    public static func load(from defaults: UserDefaults = .standard) -> KnowledgeVaultConfig {
        guard let data = defaults.data(forKey: defaultsKey),
              let cfg = try? JSONDecoder().decode(KnowledgeVaultConfig.self, from: data) else {
            return KnowledgeVaultConfig()
        }
        return cfg
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

public struct VaultSearchHit: Equatable, Sendable {
    public let relativePath: String
    public let title: String
    public let snippet: String
    public let score: Int

    public init(relativePath: String, title: String, snippet: String, score: Int) {
        self.relativePath = relativePath
        self.title = title
        self.snippet = snippet
        self.score = score
    }
}

/// Safe, opt-in local Markdown/Obsidian vault reader + append-only inbox writer.
/// Enforces allowlist-by-default, symlink containment, and hard-coded secret/encryption blocklists.
public actor LocalKnowledgeVault {
    private var config: KnowledgeVaultConfig

    /// Non-overridable security blocklist for directories and file extensions.
    private static let hardDeniedPathComponents: Set<String> = [
        ".git", ".obsidian", ".trash", ".ssh", ".gnupg", "node_modules",
        "credentials", "secrets", "vault-secrets", "private-keys"
    ]
    private static let hardDeniedExtensions: Set<String> = [
        "key", "pem", "p12", "pfx", "env", "kdbx", "age", "gpg", "asc", "secret"
    ]
    private static let allowedTextExtensions: Set<String> = ["md", "markdown", "txt"]
    private static let hardDeniedContentMarkers: [String] = [
        "credential_status: encrypted-body",
        "credential_status:encrypted-body",
        "jarvis_ignore: true",
        "jarvis_ignore:true",
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    ]

    public init(config: KnowledgeVaultConfig = .init()) {
        self.config = config
    }

    public func updateConfig(_ config: KnowledgeVaultConfig) {
        self.config = config
    }

    public func currentConfig() -> KnowledgeVaultConfig {
        config
    }

    public func isReadable() -> Bool {
        config.enabled && resolvedRootURL() != nil && !normalizedReadSubdirs().isEmpty
    }

    public func isWritable() -> Bool {
        config.enabled && resolvedRootURL() != nil && normalizedInboxSubdir() != nil
    }

    public func search(query: String, limit: Int = 5) throws -> [VaultSearchHit] {
        guard config.enabled else { throw Problem.message("未启用本机知识库挂载") }
        guard let root = resolvedRootURL() else { throw Problem.message("本机知识库目录不存在或未配置") }
        let readDirs = normalizedReadSubdirs()
        guard !readDirs.isEmpty else { throw Problem.message("未配置允许读取的白名单目录（默认拒绝全部读取）") }

        let tokens = query
            .lowercased()
            .split { $0.isWhitespace || $0.isPunctuation }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { throw Problem.message("请提供搜索关键词") }

        var hits = [VaultSearchHit]()
        var seen = Set<String>()
        let fm = FileManager.default

        for subdir in readDirs {
            guard let dirURL = resolveContainedURL(relativePath: subdir, root: root),
                  isDirectory(dirURL) else { continue }
            guard let enumerator = fm.enumerator(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let next = enumerator.nextObject() as? URL {
                guard let resolved = resolveContainedURL(fileURL: next, root: root) else { continue }
                let rel = relativePath(of: resolved, under: root)
                if seen.contains(rel) { continue }
                if isPathDenied(relativePath: rel) {
                    if isDirectory(resolved) { enumerator.skipDescendants() }
                    continue
                }
                guard !isDirectory(resolved) else { continue }
                let ext = resolved.pathExtension.lowercased()
                guard Self.allowedTextExtensions.contains(ext) else { continue }
                if let size = (try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 512_000 {
                    continue
                }
                guard let text = try? String(contentsOf: resolved, encoding: .utf8) else { continue }
                if isContentDenied(text) { continue }

                seen.insert(rel)
                let title = extractTitle(from: text, fallback: resolved.deletingPathExtension().lastPathComponent)
                let lowerTitle = title.lowercased()
                let lowerPath = rel.lowercased()
                let lowerBody = text.lowercased()

                var score = 0
                for token in tokens {
                    if lowerTitle.contains(token) { score += 4 }
                    if lowerPath.contains(token) { score += 2 }
                    if lowerBody.contains(token) { score += 1 }
                }
                guard score > 0 else { continue }

                let snippet = makeSnippet(from: text, matching: tokens, maxChars: 240)
                hits.append(VaultSearchHit(relativePath: rel, title: title, snippet: snippet, score: score))
            }
        }

        return hits
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.relativePath < rhs.relativePath
            }
            .prefix(max(1, min(limit, 10)))
            .map { $0 }
    }

    public func readNote(relativePath relPath: String, maxChars: Int = 1600) throws -> String {
        guard config.enabled else { throw Problem.message("未启用本机知识库挂载") }
        guard let root = resolvedRootURL() else { throw Problem.message("本机知识库目录不存在或未配置") }
        let readDirs = normalizedReadSubdirs()
        guard !readDirs.isEmpty else { throw Problem.message("未配置允许读取的白名单目录") }

        guard let target = resolveContainedURL(relativePath: relPath, root: root) else {
            throw Problem.message("路径超出知识库根目录，已拒绝访问")
        }
        let cleanRel = relativePath(of: target, under: root)
        guard isAllowedForRead(relativePath: cleanRel, allowedSubdirs: readDirs) else {
            throw Problem.message("该文件不在允许读取的白名单目录内")
        }
        guard !isPathDenied(relativePath: cleanRel) else {
            throw Problem.message("该文件命中高敏黑名单，已禁止访问")
        }
        let ext = target.pathExtension.lowercased()
        guard Self.allowedTextExtensions.contains(ext) else {
            throw Problem.message("仅支持读取 Markdown / 纯文本笔记")
        }
        let text = try String(contentsOf: target, encoding: .utf8)
        guard !isContentDenied(text) else {
            throw Problem.message("该笔记标记为加密或禁止读取，已拦截")
        }
        if text.count <= maxChars { return text }
        return String(text.prefix(maxChars)) + "\n…（已截断）"
    }

    /// Appends a timestamped quick note inside `inboxSubdir`. Never overwrites existing notes.
    public func appendInboxNote(title: String, content: String, tags: [String] = []) throws -> String {
        guard config.enabled else { throw Problem.message("未启用本机知识库挂载") }
        guard let root = resolvedRootURL() else { throw Problem.message("本机知识库目录不存在或未配置") }
        guard let inbox = normalizedInboxSubdir() else {
            throw Problem.message("未配置允许写入的收件箱目录（当前为只读模式）")
        }
        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanContent.isEmpty else { throw Problem.message("写入内容不能为空") }

        guard let inboxURL = resolveContainedURL(relativePath: inbox, root: root, allowMissingLeaf: true) else {
            throw Problem.message("收件箱目录超出知识库根目录，已拒绝写入")
        }
        let inboxRel = relativePath(of: inboxURL, under: root)
        guard !isPathDenied(relativePath: inboxRel) else {
            throw Problem.message("收件箱目录命中安全黑名单，已拒绝写入")
        }
        try FileManager.default.createDirectory(at: inboxURL, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: Date())
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: Date())

        let fileURL = inboxURL.appendingPathComponent("jarvis-inbox-\(day).md")
        guard resolveContainedURL(fileURL: fileURL, root: root, allowMissingLeaf: true) != nil else {
            throw Problem.message("目标路径校验失败")
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = cleanTitle.isEmpty ? "### \(time) 速记" : "### \(time) \(cleanTitle)"
        let tagLine = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("#") ? $0 : "#\($0)" }
            .joined(separator: " ")
        let entry = "\n\(heading)\n" + (tagLine.isEmpty ? "" : "\(tagLine)\n") + "\(cleanContent)\n"

        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(entry.utf8))
        } else {
            let header = "# Jarvis 速记 · \(day)\n" + entry
            try Data(header.utf8).write(to: fileURL, options: .atomic)
        }

        return relativePath(of: fileURL.resolvingSymlinksInPath().standardizedFileURL, under: root)
    }

    // MARK: - Path & Content Safety Helpers

    private func resolvedRootURL() -> URL? {
        let trimmed = config.rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        return isDirectory(url) ? url : nil
    }

    private func normalizedReadSubdirs() -> [String] {
        config.allowedReadSubdirs
            .map { normalizeRelativeSubdir($0) }
            .filter { !$0.isEmpty }
    }

    private func normalizedInboxSubdir() -> String? {
        let clean = normalizeRelativeSubdir(config.inboxSubdir)
        guard !clean.isEmpty, clean != "." else { return nil }
        return clean
    }

    private func normalizeRelativeSubdir(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "." { return "." }
        let parts = trimmed.split(separator: "/").map(String.init)
        if parts.contains("..") || parts.contains("") { return "" }
        return parts.joined(separator: "/")
    }

    private func resolveContainedURL(relativePath rel: String, root: URL, allowMissingLeaf: Bool = false) -> URL? {
        let cleaned = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.hasPrefix("/") else { return nil }
        let candidate = cleaned == "." ? root : root.appendingPathComponent(cleaned)
        return resolveContainedURL(fileURL: candidate, root: root, allowMissingLeaf: allowMissingLeaf)
    }

    private func resolveContainedURL(fileURL: URL, root: URL, allowMissingLeaf: Bool = false) -> URL? {
        let standardized = fileURL.standardizedFileURL
        let resolved: URL
        if FileManager.default.fileExists(atPath: standardized.path) {
            resolved = standardized.resolvingSymlinksInPath().standardizedFileURL
        } else if allowMissingLeaf {
            // Resolve deepest existing ancestor to prevent symlink escape on creation
            var ancestor = standardized.deletingLastPathComponent()
            var tail = [standardized.lastPathComponent]
            while !FileManager.default.fileExists(atPath: ancestor.path) && ancestor.path != "/" {
                tail.insert(ancestor.lastPathComponent, at: 0)
                ancestor = ancestor.deletingLastPathComponent()
            }
            var rebuilt = ancestor.resolvingSymlinksInPath().standardizedFileURL
            for part in tail {
                rebuilt = rebuilt.appendingPathComponent(part)
            }
            resolved = rebuilt.standardizedFileURL
        } else {
            return nil
        }

        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolved.path == root.path || resolved.path.hasPrefix(rootPath) else { return nil }
        return resolved
    }

    private func relativePath(of url: URL, under root: URL) -> String {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if url.path == root.path { return "." }
        if url.path.hasPrefix(rootPath) { return String(url.path.dropFirst(rootPath.count)) }
        return url.lastPathComponent
    }

    private func isAllowedForRead(relativePath rel: String, allowedSubdirs: [String]) -> Bool {
        for dir in allowedSubdirs {
            if dir == "." { return true }
            if rel == dir || rel.hasPrefix(dir + "/") { return true }
        }
        return false
    }

    private func isPathDenied(relativePath rel: String) -> Bool {
        let parts = rel.split(separator: "/").map { $0.lowercased() }
        for part in parts {
            if Self.hardDeniedPathComponents.contains(part) { return true }
            if part.hasPrefix(".") && part != "." { return true }
            if part.hasPrefix(".env") { return true }
        }
        if let last = parts.last, let dot = last.lastIndex(of: ".") {
            let ext = String(last[last.index(after: dot)...])
            if Self.hardDeniedExtensions.contains(ext) { return true }
        }
        let extra = config.deniedPatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let lowerRel = rel.lowercased()
        for pat in extra where lowerRel.contains(pat) {
            return true
        }
        return false
    }

    private func isContentDenied(_ text: String) -> Bool {
        // Check header/frontmatter + full text for strict markers
        let head = String(text.prefix(4096)).lowercased()
        for marker in Self.hardDeniedContentMarkers {
            if head.contains(marker.lowercased()) { return true }
        }
        return false
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func extractTitle(from text: String, fallback: String) -> String {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).prefix(20) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
        }
        return fallback
    }

    private func makeSnippet(from text: String, matching tokens: [String], maxChars: Int) -> String {
        let lines = text.components(separatedBy: .newlines)
        var picked = [String]()
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespaces)
            if clean.isEmpty || clean == "---" { continue }
            let lower = clean.lowercased()
            if tokens.contains(where: { lower.contains($0) }) {
                picked.append(clean)
                if picked.joined(separator: " ").count >= maxChars { break }
            }
        }
        let raw = picked.isEmpty ? lines.prefix(4).joined(separator: " ") : picked.joined(separator: " / ")
        let compact = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count <= maxChars { return compact }
        return String(compact.prefix(maxChars)) + "…"
    }
}
