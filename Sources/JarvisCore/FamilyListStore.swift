import Foundation

/// A single item inside a persisted household list (shopping list, to-do, memo, or custom list).
public struct FamilyListItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var listName: String
    public var title: String
    public var completed: Bool
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        listName: String = FamilyListStore.defaultListName,
        title: String,
        completed: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.listName = listName
        self.title = title
        self.completed = completed
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct FamilyListAddResult: Equatable, Sendable {
    public let listName: String
    public let added: [FamilyListItem]
    public let skippedDuplicates: [String]

    public init(listName: String, added: [FamilyListItem], skippedDuplicates: [String]) {
        self.listName = listName
        self.added = added
        self.skippedDuplicates = skippedDuplicates
    }
}

/// Thread-safe, locally persisted household shopping list & memo store.
/// 100% on-device, zero network requests.
public actor FamilyListStore {
    public static let defaultListName = "采购清单"
    public static let todoListName = "待办"
    public static let memoListName = "备忘"
    public static let builtinListNames = [defaultListName, todoListName, memoListName]

    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("family_lists.json")
    }()

    private let fileURL: URL
    private let maxItems: Int
    private var items: [FamilyListItem] = []
    private var loaded = false

    public init(fileURL: URL = FamilyListStore.defaultURL, maxItems: Int = 500) {
        self.fileURL = fileURL
        self.maxItems = max(20, maxItems)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([FamilyListItem].self, from: data) {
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

    public static func normalizeListName(_ raw: String?) -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return defaultListName }
        let lower = cleaned.lowercased()
        if ["采购", "采购清单", "购物", "购物清单", "买菜", "买菜清单", "超市清单", "shopping"].contains(lower) {
            return defaultListName
        }
        if ["待办", "待办事项", "待办清单", "任务", "todo", "to-do"].contains(lower) {
            return todoListName
        }
        if ["备忘", "备忘录", "记事", "便签", "memo", "notes"].contains(lower) {
            return memoListName
        }
        let filtered = cleaned.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let safe = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? defaultListName : String(safe.prefix(24))
    }

    /// Splits a natural-language list input such as "牛奶、鸡蛋和纸巾" into clean unique item titles.
    public static func splitItems(_ raw: String) -> [String] {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" }
        var normalized = String(String.UnicodeScalarView(filtered))
        for sep in ["以及", "还有", "、", "，", ",", "；", ";", "\n", "和", "跟"] {
            normalized = normalized.replacingOccurrences(of: sep, with: "\u{001F}")
        }
        var seen = Set<String>()
        var result = [String]()
        for piece in normalized.split(separator: "\u{001F}") {
            let trimmed = piece
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "。！!？?·•-"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let clipped = String(trimmed.prefix(60))
            let key = clipped.lowercased()
            if seen.insert(key).inserted {
                result.append(clipped)
            }
        }
        return result
    }

    /// Adds one or more items (automatically split & deduplicated against existing pending entries in the same list).
    @discardableResult
    public func addItems(_ rawText: String, listName: String? = nil) throws -> FamilyListAddResult {
        ensureLoaded()
        let targetList = Self.normalizeListName(listName)
        let titles = Self.splitItems(rawText)
        guard !titles.isEmpty else {
            throw Problem.message("没听清要加什么内容，请再说一遍。")
        }

        let existingPending = Set(
            items
                .filter { $0.listName == targetList && !$0.completed }
                .map { $0.title.lowercased() }
        )
        var added = [FamilyListItem]()
        var skipped = [String]()
        let now = Date()

        for title in titles {
            if existingPending.contains(title.lowercased()) {
                skipped.append(title)
                continue
            }
            let item = FamilyListItem(
                listName: targetList,
                title: title,
                completed: false,
                createdAt: now,
                updatedAt: now
            )
            items.append(item)
            added.append(item)
        }

        if items.count > maxItems {
            let completedSorted = items.filter(\.completed).sorted { $0.updatedAt > $1.updatedAt }
            let pending = items.filter { !$0.completed }
            let allowedCompleted = max(0, maxItems - pending.count)
            items = pending + Array(completedSorted.prefix(allowedCompleted))
        }

        if !added.isEmpty {
            try persist()
        }
        return FamilyListAddResult(listName: targetList, added: added, skippedDuplicates: skipped)
    }

    public func listItems(listName: String? = nil, includeCompleted: Bool = false) -> [FamilyListItem] {
        ensureLoaded()
        let targetList = Self.normalizeListName(listName)
        return items
            .filter { $0.listName == targetList && (includeCompleted || !$0.completed) }
            .sorted { lhs, rhs in
                if lhs.completed != rhs.completed { return !lhs.completed }
                return lhs.createdAt < rhs.createdAt
            }
    }

    public func listAllItems() -> [FamilyListItem] {
        ensureLoaded()
        return items.sorted { lhs, rhs in
            if lhs.listName != rhs.listName {
                return lhs.listName.localizedStandardCompare(rhs.listName) == .orderedAscending
            }
            if lhs.completed != rhs.completed { return !lhs.completed }
            return lhs.createdAt < rhs.createdAt
        }
    }

    public func allListNames() -> [String] {
        ensureLoaded()
        var names = Self.builtinListNames
        let extra = Set(items.map(\.listName)).subtracting(names).sorted()
        names.append(contentsOf: extra)
        return names
    }

    /// Marks matching item(s) completed by ID or name (supports comma/「和」 separated names).
    @discardableResult
    public func complete(itemNameOrID: String, listName: String? = nil) throws -> [FamilyListItem] {
        ensureLoaded()
        let targetList = listName.map { Self.normalizeListName($0) }
        let queries = Self.splitItems(itemNameOrID)
        let rawTrimmed = itemNameOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else {
            throw Problem.message("没听清哪一项完成了，请再说一遍。")
        }
        let needles = queries.isEmpty ? [rawTrimmed] : queries
        var updated = [FamilyListItem]()
        let now = Date()

        for idx in items.indices where !items[idx].completed {
            if let targetList, items[idx].listName != targetList { continue }
            let item = items[idx]
            let matched = needles.contains { needle in
                item.id == needle
                    || item.title.caseInsensitiveCompare(needle) == .orderedSame
                    || item.title.lowercased().contains(needle.lowercased())
                    || needle.lowercased().contains(item.title.lowercased())
            }
            if matched {
                items[idx].completed = true
                items[idx].updatedAt = now
                updated.append(items[idx])
            }
        }

        if !updated.isEmpty {
            try persist()
        }
        return updated
    }

    @discardableResult
    public func toggleCompleted(id: String) throws -> FamilyListItem {
        ensureLoaded()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            throw Problem.message("没找到这一项。")
        }
        items[idx].completed.toggle()
        items[idx].updatedAt = Date()
        let item = items[idx]
        try persist()
        return item
    }

    /// Deletes matching item(s) by ID or title.
    @discardableResult
    public func remove(itemNameOrID: String, listName: String? = nil) throws -> [FamilyListItem] {
        ensureLoaded()
        let targetList = listName.map { Self.normalizeListName($0) }
        let rawTrimmed = itemNameOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else {
            throw Problem.message("没听清要删除哪一项。")
        }
        let queries = Self.splitItems(rawTrimmed)
        let needles = queries.isEmpty ? [rawTrimmed] : queries

        var removed = [FamilyListItem]()
        var kept = [FamilyListItem]()
        for item in items {
            let scopeMatches = (targetList == nil || item.listName == targetList)
            let matched = scopeMatches && needles.contains { needle in
                item.id == needle
                    || item.title.caseInsensitiveCompare(needle) == .orderedSame
                    || item.title.lowercased().contains(needle.lowercased())
            }
            if matched {
                removed.append(item)
            } else {
                kept.append(item)
            }
        }
        if !removed.isEmpty {
            items = kept
            try persist()
        }
        return removed
    }

    /// Removes all completed items from the specified list (or all lists if `listName == nil`).
    @discardableResult
    public func clearCompleted(listName: String? = nil) throws -> Int {
        ensureLoaded()
        let targetList = listName.map { Self.normalizeListName($0) }
        let before = items.count
        items.removeAll { item in
            guard item.completed else { return false }
            if let targetList { return item.listName == targetList }
            return true
        }
        let removedCount = before - items.count
        if removedCount > 0 {
            try persist()
        }
        return removedCount
    }

    public func clearAll() throws {
        ensureLoaded()
        items.removeAll()
        try persist()
    }

    public func pendingCount(listName: String? = nil) -> Int {
        ensureLoaded()
        if let listName {
            let normalized = Self.normalizeListName(listName)
            return items.filter { $0.listName == normalized && !$0.completed }.count
        }
        return items.filter { !$0.completed }.count
    }

    public func formatSpokenList(listName: String? = nil) -> String {
        let targetList = Self.normalizeListName(listName)
        let pending = listItems(listName: targetList, includeCompleted: false)
        guard !pending.isEmpty else {
            return "\(targetList)目前是空的。"
        }
        let preview = pending.prefix(8).map(\.title).joined(separator: "、")
        let suffix = pending.count > 8 ? "等 \(pending.count) 项" : ""
        return "\(targetList)里还有 \(pending.count) 项：\(preview)\(suffix)。"
    }
}
