import Foundation

/// Classification of indexed files in read-only NAS / local library roots.
public enum LibraryFileCategory: String, CaseIterable, Codable, Sendable {
    case media
    case document
    case other

    public var label: String {
        switch self {
        case .media: "影音"
        case .document: "文档"
        case .other: "文件"
        }
    }

    public static func parseFilter(_ raw: String?) -> LibraryFileCategory? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "media", "video", "audio", "影音", "电影", "视频", "音乐":
            return .media
        case "document", "doc", "docs", "文档", "资料", "笔记":
            return .document
        default:
            return nil
        }
    }
}

/// Accessibility / mount status for a user-configured read-only search root.
public struct LibraryRootStatus: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let accessible: Bool

    public init(path: String, displayName: String, accessible: Bool) {
        self.path = path
        self.displayName = displayName
        self.accessible = accessible
    }
}

/// UserDefaults persistence for generic, zero-hardcoded read-only NAS / local document roots.
public enum LibrarySearchSettings {
    public static let rootsPreferenceKey = "jarvis.librarySearch.roots"

    public static func loadRoots(from defaults: UserDefaults = .standard) -> [String] {
        guard let raw = defaults.stringArray(forKey: rootsPreferenceKey) else {
            return []
        }
        return normalizeRoots(raw)
    }

    public static func saveRoots(_ roots: [String], to defaults: UserDefaults = .standard) {
        defaults.set(normalizeRoots(roots), forKey: rootsPreferenceKey)
    }

    public static func normalizeRoots(_ roots: [String]) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for item in roots {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                continue
            }
            let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            if seen.insert(standardized).inserted {
                result.append(standardized)
            }
        }
        return result
    }

    public static func rootStatuses(
        for roots: [String],
        fileManager: FileManager = .default
    ) -> [LibraryRootStatus] {
        normalizeRoots(roots).map { path in
            var isDir: ObjCBool = false
            let exists = fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            let readable = exists && fileManager.isReadableFile(atPath: path)
            let name = URL(fileURLWithPath: path).lastPathComponent
            return LibraryRootStatus(
                path: path,
                displayName: name.isEmpty ? path : name,
                accessible: readable
            )
        }
    }
}

/// A single read-only search match from a configured NAS or local library root.
public struct LibrarySearchHit: Equatable, Sendable {
    public let rootName: String
    public let relativePath: String
    public let fileName: String
    public let category: LibraryFileCategory
    public let snippet: String?
    public let score: Int

    public init(
        rootName: String,
        relativePath: String,
        fileName: String,
        category: LibraryFileCategory,
        snippet: String? = nil,
        score: Int
    ) {
        self.rootName = rootName
        self.relativePath = relativePath
        self.fileName = fileName
        self.category = category
        self.snippet = snippet
        self.score = score
    }
}

/// Structured outcome of a read-only library search, with concise Mandarin spoken replies.
public enum LibrarySearchOutcome: Equatable, Sendable {
    case notConfigured
    case rootsUnavailable
    case blocked(reason: String)
    case empty(query: String)
    case matches([LibrarySearchHit], truncated: Bool)

    public var hits: [LibrarySearchHit] {
        if case .matches(let items, _) = self { return items }
        return []
    }

    public var spokenSummary: String {
        switch self {
        case .notConfigured:
            return "还没在设置里添加 NAS 或文档目录，可以在 Mac 大脑设置里先加一个只读目录。"
        case .rootsUnavailable:
            return "设置里添加的 NAS 或文档目录目前还没挂载或没法访问，暂时搜不到。"
        case .blocked(let reason):
            return reason
        case .empty(let query):
            return "在已添加的目录里没找到和「\(query)」相关的文件。"
        case .matches(let items, let truncated):
            let top = items.prefix(3).map { hit in
                "[\(hit.category.label)] \(hit.fileName)（\(hit.relativePath)）"
            }.joined(separator: "；")
            let suffix = truncated ? "，结果较多仅展示前几条" : ""
            if items.count == 1 {
                return "找到 1 个文件：\(top)。"
            }
            return "找到 \(items.count) 个相关文件：\(top)\(suffix)。"
        }
    }
}

/// Pure native, strictly read-only NAS & local family document search engine.
/// Enforces canonical symlink containment, `..` traversal hard blocking,
/// secret/key/hidden-system-directory blocking, and depth/result caps.
public struct LibrarySearchEngine: Sendable {
    public let maxDepth: Int
    public let maxResults: Int
    public let maxScannedEntries: Int
    public let maxTextReadBytes: Int

    public init(
        maxDepth: Int = 5,
        maxResults: Int = 10,
        maxScannedEntries: Int = 2_000,
        maxTextReadBytes: Int = 65_536
    ) {
        self.maxDepth = max(1, min(maxDepth, 12))
        self.maxResults = max(1, min(maxResults, 50))
        self.maxScannedEntries = max(50, min(maxScannedEntries, 10_000))
        self.maxTextReadBytes = max(4_096, min(maxTextReadBytes, 262_144))
    }

    // MARK: - Hard Security Blocklists (Non-overridable)

    private static let deniedDirectoryNames: Set<String> = [
        ".ssh", ".git", ".gnupg", ".obsidian", ".trash", ".trashes",
        ".spotlight-v100", ".fseventsd", ".temporaryitems", ".documentrevisions-v100",
        "@eadir", "#recycle", "node_modules", "keychain", "keychains",
        "credentials", "secrets", "vault-secrets", "private-keys"
    ]

    private static let deniedExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "env", "kdbx", "age", "gpg", "asc",
        "secret", "keystore", "jks", "keychain", "keychain-db", "ppk", "der", "crt"
    ]

    private static let deniedNameSubstrings: [String] = [
        "secret", "token", "password", "passwd", "credential",
        "private_key", "privatekey", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        "authorized_keys", "known_hosts", "keychain", ".env"
    ]

    private static let deniedContentMarkers: [String] = [
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "-----BEGIN EC PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    ]

    private static let mediaExtensions: Set<String> = [
        "mp4", "mkv", "mov", "avi", "m4v", "ts", "flv", "wmv", "webm", "iso",
        "mp3", "flac", "m4a", "aac", "wav", "alac", "ogg", "ape",
        "srt", "ass", "vtt"
    ]

    private static let documentExtensions: Set<String> = [
        "md", "markdown", "txt", "pdf", "doc", "docx", "xls", "xlsx",
        "ppt", "pptx", "pages", "numbers", "key", "rtf", "csv", "epub"
    ]

    private static let textSearchExtensions: Set<String> = [
        "md", "markdown", "txt"
    ]

    // MARK: - Path Safety Helpers

    /// Rejects `..` path traversal tokens in queries or relative paths.
    public static func containsPathTraversal(_ raw: String) -> Bool {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        if normalized == ".." || normalized.hasPrefix("../") || normalized.hasSuffix("/..") || normalized.contains("/../") {
            return true
        }
        return normalized.split(separator: "/").contains("..")
    }

    /// Resolves `candidateURL` with `resolvingSymlinksInPath()` and verifies strict containment inside `canonicalRoot`.
    public static func isContained(_ candidateURL: URL, insideCanonicalRoot canonicalRoot: URL) -> Bool {
        let rootPath = canonicalRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let candidatePath = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
        if candidatePath == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    /// Validates a user/caller-supplied relative path under a configured root against traversal, symlink escape, and secret blocklists.
    public static func validateRelativePath(_ relativePath: String, under rootPath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !containsPathTraversal(trimmed) else {
            throw Problem.message("路径包含越界访问，已安全拦截。")
        }
        let canonicalRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.resolvingSymlinksInPath()
        let candidate = canonicalRoot.appendingPathComponent(trimmed)
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        guard isContained(resolved, insideCanonicalRoot: canonicalRoot) else {
            throw Problem.message("目标链接指向允许目录之外，已安全拦截。")
        }
        let relComponents = trimmed.split(separator: "/").map(String.init)
        for comp in relComponents {
            if isSensitiveOrHiddenComponent(comp, isDirectory: false) {
                throw Problem.message("涉及隐藏或密钥敏感文件，已安全拦截。")
            }
        }
        if isSensitiveFile(resolved) {
            throw Problem.message("涉及隐藏或密钥敏感文件，已安全拦截。")
        }
        return resolved
    }

    public static func isSensitiveOrHiddenComponent(_ name: String, isDirectory: Bool) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix(".") { return true }
        if deniedDirectoryNames.contains(lower) { return true }
        if deniedNameSubstrings.contains(where: { lower.contains($0) }) { return true }
        if !isDirectory {
            let ext = URL(fileURLWithPath: lower).pathExtension
            if !ext.isEmpty && deniedExtensions.contains(ext) { return true }
        }
        return false
    }

    public static func isSensitiveFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if isSensitiveOrHiddenComponent(name, isDirectory: false) { return true }
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && deniedExtensions.contains(ext) { return true }
        return false
    }

    public static func classify(_ url: URL) -> LibraryFileCategory {
        let ext = url.pathExtension.lowercased()
        if mediaExtensions.contains(ext) { return .media }
        if documentExtensions.contains(ext) { return .document }
        return .other
    }

    // MARK: - Read-Only Search Execution

    public func search(
        query rawQuery: String,
        roots rawRoots: [String],
        category filterCategory: LibraryFileCategory? = nil
    ) -> LibrarySearchOutcome {
        let roots = LibrarySearchSettings.normalizeRoots(rawRoots)
        guard !roots.isEmpty else {
            return .notConfigured
        }

        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .blocked(reason: "请告诉我你要找什么电影或文档。")
        }
        if Self.containsPathTraversal(query) {
            return .blocked(reason: "搜索词包含路径穿越字符，已安全拦截。")
        }

        let fm = FileManager.default
        let lowerQuery = query.lowercased()
        let tokens = extractTokens(lowerQuery)

        var accessibleRoots = 0
        var scannedEntries = 0
        var truncated = false
        var hits = [LibrarySearchHit]()

        for rootPath in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rootPath, isDirectory: &isDir),
                  isDir.boolValue,
                  fm.isReadableFile(atPath: rootPath) else {
                continue
            }
            accessibleRoots += 1
            let canonicalRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.resolvingSymlinksInPath()
            let rootName = canonicalRoot.lastPathComponent.isEmpty ? rootPath : canonicalRoot.lastPathComponent

            // Iterative BFS traversal with explicit depth tracking and symlink containment checks.
            var queue: [(url: URL, relPath: String, depth: Int)] = [(canonicalRoot, "", 0)]
            var head = 0
            var visitedCanonicalDirs = Set<String>([canonicalRoot.path])

            while head < queue.count {
                if scannedEntries >= maxScannedEntries {
                    truncated = true
                    break
                }
                let current = queue[head]
                head += 1
                guard current.depth < maxDepth else { continue }

                guard let children = try? fm.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
                    options: []
                ) else {
                    continue
                }

                // Deterministic order for reproducible tests and output.
                let sortedChildren = children.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }

                for child in sortedChildren {
                    if scannedEntries >= maxScannedEntries {
                        truncated = true
                        break
                    }
                    scannedEntries += 1

                    let name = child.lastPathComponent
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                    let isSymlink = values?.isSymbolicLink == true

                    // Always resolve symlinks and enforce strict root containment.
                    let resolved = child.standardizedFileURL.resolvingSymlinksInPath()
                    guard Self.isContained(resolved, insideCanonicalRoot: canonicalRoot) else {
                        continue
                    }

                    // Re-check resolved target type when following an in-bounds symlink.
                    var targetIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: resolved.path, isDirectory: &targetIsDir) else {
                        continue
                    }
                    let isDirectory = targetIsDir.boolValue

                    // Hard-block hidden/system/sensitive components on BOTH link name and resolved target name.
                    if Self.isSensitiveOrHiddenComponent(name, isDirectory: isDirectory)
                        || (isSymlink && Self.isSensitiveOrHiddenComponent(resolved.lastPathComponent, isDirectory: isDirectory)) {
                        continue
                    }

                    let relPath = current.relPath.isEmpty ? name : "\(current.relPath)/\(name)"

                    if isDirectory {
                        if current.depth + 1 < maxDepth, visitedCanonicalDirs.insert(resolved.path).inserted {
                            queue.append((resolved, relPath, current.depth + 1))
                        }
                        continue
                    }

                    if Self.isSensitiveFile(child) || Self.isSensitiveFile(resolved) {
                        continue
                    }

                    let category = Self.classify(resolved)
                    if let filterCategory, category != filterCategory {
                        continue
                    }

                    let nameLower = name.lowercased()
                    let relLower = relPath.lowercased()
                    var score = scoreText(nameLower: nameLower, relLower: relLower, rawQuery: lowerQuery, tokens: tokens)
                    var snippet: String?

                    if Self.textSearchExtensions.contains(resolved.pathExtension.lowercased()) {
                        let contentResult = readAndMatchText(resolved, rawQuery: lowerQuery, tokens: tokens)
                        if contentResult.blockedSecret {
                            continue
                        }
                        if contentResult.score > 0 {
                            score += contentResult.score
                            snippet = contentResult.snippet
                        }
                    }

                    if score > 0 {
                        hits.append(LibrarySearchHit(
                            rootName: rootName,
                            relativePath: relPath,
                            fileName: name,
                            category: category,
                            snippet: snippet,
                            score: score
                        ))
                    }
                }
            }
        }

        if accessibleRoots == 0 {
            return .rootsUnavailable
        }
        guard !hits.isEmpty else {
            return .empty(query: query)
        }

        hits.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.relativePath != rhs.relativePath {
                return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
            }
            return lhs.fileName < rhs.fileName
        }

        let limited = Array(hits.prefix(maxResults))
        let didTruncate = truncated || hits.count > maxResults
        return .matches(limited, truncated: didTruncate)
    }

    // MARK: - Scoring & Lightweight Snippet Extraction

    private func extractTokens(_ lowerQuery: String) -> [String] {
        let parts = lowerQuery
            .split { $0.isWhitespace || $0.isPunctuation }
            .map(String.init)
            .filter { !$0.isEmpty }
        var tokens = Set(parts)
        for part in parts where part.count >= 4 {
            let chars = Array(part)
            for i in 0..<(chars.count - 1) {
                tokens.insert(String(chars[i...(i + 1)]))
            }
        }
        return Array(tokens)
    }

    private func scoreText(nameLower: String, relLower: String, rawQuery: String, tokens: [String]) -> Int {
        var score = 0
        if nameLower.contains(rawQuery) { score += 10 }
        else if relLower.contains(rawQuery) { score += 6 }
        for token in tokens {
            if nameLower.contains(token) { score += 3 }
            else if relLower.contains(token) { score += 1 }
        }
        return score
    }

    private func readAndMatchText(
        _ url: URL,
        rawQuery: String,
        tokens: [String]
    ) -> (score: Int, snippet: String?, blockedSecret: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return (0, nil, false)
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxTextReadBytes),
              !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else {
            return (0, nil, false)
        }
        for marker in Self.deniedContentMarkers where text.contains(marker) {
            return (0, nil, true)
        }
        let lower = text.lowercased()
        var score = 0
        if lower.contains(rawQuery) { score += 5 }
        for token in tokens where lower.contains(token) {
            score += 2
        }
        guard score > 0 else { return (0, nil, false) }

        let lines = text.components(separatedBy: .newlines)
        let matchedLine = lines.first { line in
            let l = line.lowercased()
            return l.contains(rawQuery) || tokens.contains(where: l.contains)
        }
        let cleanSnippet = matchedLine?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(80)
            .description
        return (score, cleanSnippet, false)
    }
}
