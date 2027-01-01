import Foundation

/// A single persisted local countdown timer or household reminder.
public struct FamilyTimerItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let durationSeconds: Int
    public let createdAt: Date
    public let fireAt: Date
    public var fired: Bool

    public init(
        id: String = UUID().uuidString,
        label: String,
        durationSeconds: Int,
        createdAt: Date,
        fireAt: Date,
        fired: Bool = false
    ) {
        self.id = id
        self.label = label
        self.durationSeconds = durationSeconds
        self.createdAt = createdAt
        self.fireAt = fireAt
        self.fired = fired
    }

    public func remainingSeconds(at now: Date) -> Int {
        max(0, Int(ceil(fireAt.timeIntervalSince(now))))
    }
}

/// Policy for persisted timers that already passed `fireAt` while the app was closed.
public enum FamilyTimerExpiredPolicy: Sendable {
    /// Emit a catch-up missed-reminder callback and mark them fired.
    case notifyMissed
    /// Quietly clean them up without firing callbacks.
    case cleanup
}

/// Thread-safe, locally persisted timer & reminder store with injectable clock, sleep, and fire callback.
/// 100% on-device, zero network requests.
public actor FamilyTimerStore {
    public typealias Clock = @Sendable () -> Date
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void
    public typealias FireHandler = @Sendable (FamilyTimerItem, Bool) async -> Void

    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("family_timers.json")
    }()

    public static let maxActiveTimers = 32
    public static let maxDurationSeconds = 7 * 24 * 3600

    private let fileURL: URL
    private let now: Clock
    private let sleeper: Sleeper
    private var onFire: FireHandler?
    private var items: [FamilyTimerItem] = []
    private var tasks: [String: Task<Void, Never>] = [:]
    private var loaded = false

    public init(
        fileURL: URL = FamilyTimerStore.defaultURL,
        now: @escaping Clock = { Date() },
        sleeper: @escaping Sleeper = { seconds in
            guard seconds > 0 else { return }
            let ms = max(1, Int((seconds * 1000).rounded(.up)))
            try await Task.sleep(for: .milliseconds(ms))
        },
        onFire: FireHandler? = nil
    ) {
        self.fileURL = fileURL
        self.now = now
        self.sleeper = sleeper
        self.onFire = onFire
    }

    public func setOnFire(_ handler: FireHandler?) {
        self.onFire = handler
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([FamilyTimerItem].self, from: data) {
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

    /// Loads persisted timers on startup, handles already-expired entries according to `expiredPolicy`,
    /// and reschedules all remaining active timers.
    @discardableResult
    public func restoreAndSchedule(
        expiredPolicy: FamilyTimerExpiredPolicy = .notifyMissed
    ) async throws -> (rescheduled: [FamilyTimerItem], expired: [FamilyTimerItem]) {
        ensureLoaded()
        let current = now()
        var expired = [FamilyTimerItem]()
        var rescheduled = [FamilyTimerItem]()
        var mutated = false

        for idx in items.indices where !items[idx].fired {
            if items[idx].fireAt <= current {
                items[idx].fired = true
                expired.append(items[idx])
                mutated = true
            } else {
                rescheduled.append(items[idx])
            }
        }

        if expiredPolicy == .cleanup && !expired.isEmpty {
            let expiredIDs = Set(expired.map(\.id))
            items.removeAll { expiredIDs.contains($0.id) }
            mutated = true
        }

        if mutated {
            try persist()
        }

        for item in rescheduled {
            scheduleTask(for: item)
        }

        if expiredPolicy == .notifyMissed, let handler = onFire {
            for item in expired {
                await handler(item, true)
            }
        }

        return (rescheduled.sorted { $0.fireAt < $1.fireAt }, expired)
    }

    /// Adds a new countdown timer / reminder, persists to disk, and starts scheduling immediately.
    @discardableResult
    public func add(label: String, durationSeconds: Int) throws -> FamilyTimerItem {
        ensureLoaded()
        guard (1...Self.maxDurationSeconds).contains(durationSeconds) else {
            throw Problem.message("提醒时长需要在 1 秒到 7 天之间。")
        }
        let activeCount = items.filter { !$0.fired }.count
        guard activeCount < Self.maxActiveTimers else {
            throw Problem.message("进行中的提醒太多了，先取消几个再设吧。")
        }
        let cleanLabel = Self.cleanLabel(label)
        let created = now()
        let item = FamilyTimerItem(
            label: cleanLabel,
            durationSeconds: durationSeconds,
            createdAt: created,
            fireAt: created.addingTimeInterval(TimeInterval(durationSeconds)),
            fired: false
        )
        items.append(item)
        try persist()
        scheduleTask(for: item)
        return item
    }

    /// Returns all currently active (unfired) timers ordered by soonest fire time.
    public func activeTimers() -> [FamilyTimerItem] {
        ensureLoaded()
        return items
            .filter { !$0.fired }
            .sorted { $0.fireAt < $1.fireAt }
    }

    /// Cancels matching active timers (by id or label substring), or all active timers when `labelOrID` is nil/empty/"all"/"全部".
    @discardableResult
    public func cancel(labelOrID: String? = nil) throws -> [FamilyTimerItem] {
        ensureLoaded()
        let query = (labelOrID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cancelAll = query.isEmpty || ["all", "全部", "所有", "全部提醒", "所有提醒", "全部计时器"].contains(query.lowercased())

        var cancelled = [FamilyTimerItem]()
        var remaining = [FamilyTimerItem]()
        let lowerQuery = query.lowercased()

        for item in items {
            if item.fired {
                remaining.append(item)
                continue
            }
            let matched: Bool
            if cancelAll {
                matched = true
            } else {
                matched = item.id == query
                    || item.label.caseInsensitiveCompare(query) == .orderedSame
                    || item.label.lowercased().contains(lowerQuery)
                    || lowerQuery.contains(item.label.lowercased())
            }
            if matched {
                tasks[item.id]?.cancel()
                tasks.removeValue(forKey: item.id)
                cancelled.append(item)
            } else {
                remaining.append(item)
            }
        }

        if !cancelled.isEmpty {
            items = remaining
            try persist()
        }
        return cancelled
    }

    public func clearAll() throws {
        ensureLoaded()
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
        items.removeAll()
        try persist()
    }

    public func formatActiveSummary() -> String {
        let active = activeTimers()
        guard !active.isEmpty else {
            return "目前没有进行中的计时器或提醒。"
        }
        let current = now()
        if active.count == 1, let first = active.first {
            let rem = Self.formatDuration(first.remainingSeconds(at: current))
            return "目前有 1 个提醒：「\(first.label)」还剩 \(rem)。"
        }
        let details = active.prefix(5).map { item in
            let rem = Self.formatDuration(item.remainingSeconds(at: current))
            return "「\(item.label)」还剩 \(rem)"
        }.joined(separator: "，")
        let suffix = active.count > 5 ? "，另外还有 \(active.count - 5) 个" : ""
        return "目前有 \(active.count) 个提醒：\(details)\(suffix)。"
    }

    // MARK: - Scheduling & Formatting

    private func scheduleTask(for item: FamilyTimerItem) {
        tasks[item.id]?.cancel()
        let itemID = item.id
        let delay = max(0, item.fireAt.timeIntervalSince(now()))
        let sleeper = self.sleeper

        tasks[itemID] = Task { [weak self] in
            do {
                if delay > 0 {
                    try await sleeper(delay)
                }
                guard !Task.isCancelled, let self else { return }
                await self.handleTimerFired(id: itemID)
            } catch {
                // Cancelled or interrupted sleeper; no-op.
            }
        }
    }

    private func handleTimerFired(id: String) async {
        tasks.removeValue(forKey: id)
        guard let idx = items.firstIndex(where: { $0.id == id && !$0.fired }) else { return }
        items[idx].fired = true
        let firedItem = items[idx]
        try? persist()
        if let handler = onFire {
            await handler(firedItem, false)
        }
    }

    private static func cleanLabel(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let collapsed = String(String.UnicodeScalarView(filtered))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.isEmpty { return "倒计时" }
        return String(collapsed.prefix(40))
    }

    public static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped == 0 { return "不到 1 秒" }
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        var parts = [String]()
        if hours > 0 { parts.append("\(hours) 小时") }
        if minutes > 0 { parts.append("\(minutes) 分钟") }
        if secs > 0 && hours == 0 { parts.append("\(secs) 秒") }
        return parts.joined(separator: " ")
    }

    public static func formatSpokenAlert(for item: FamilyTimerItem, missed: Bool = false) -> String {
        if missed {
            return "刚才有个提醒到点了：\(item.label)。"
        }
        return "时间到了，提醒你：\(item.label)。"
    }
}
