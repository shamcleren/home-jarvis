import Foundation

// MARK: - Household Briefing

public struct HomeDeviceSnapshotItem: Equatable, Sendable {
    public let name: String
    public let isOn: Bool
    public let brightness: Int?

    public init(name: String, isOn: Bool, brightness: Int? = nil) {
        self.name = name
        self.isOn = isOn
        self.brightness = brightness
    }
}

public struct FamilyBriefingSnapshot: Equatable, Sendable {
    public let homeConnected: Bool
    public let totalCheckedDevices: Int
    public let activeDevices: [HomeDeviceSnapshotItem]
    public let activeTimers: [FamilyTimerItem]
    public let shoppingPendingCount: Int
    public let todoPendingCount: Int
    public let otherPendingCount: Int
    public let externalNotes: [String]

    public init(
        homeConnected: Bool,
        totalCheckedDevices: Int,
        activeDevices: [HomeDeviceSnapshotItem],
        activeTimers: [FamilyTimerItem],
        shoppingPendingCount: Int,
        todoPendingCount: Int,
        otherPendingCount: Int,
        externalNotes: [String] = []
    ) {
        self.homeConnected = homeConnected
        self.totalCheckedDevices = totalCheckedDevices
        self.activeDevices = activeDevices
        self.activeTimers = activeTimers
        self.shoppingPendingCount = shoppingPendingCount
        self.todoPendingCount = todoPendingCount
        self.otherPendingCount = otherPendingCount
        self.externalNotes = externalNotes
    }

    public var totalPendingListItems: Int {
        shoppingPendingCount + todoPendingCount + otherPendingCount
    }
}

/// Aggregates household status, active timers, and pending list items into a warm, concise Mandarin spoken briefing.
/// Strictly enforces `DataPolicy.local` (0 public internet requests).
public enum FamilyBriefingService {
    public typealias HomeSnapshotProvider = @Sendable () async -> (connected: Bool, total: Int, active: [HomeDeviceSnapshotItem])
    public typealias ExternalNoteProvider = @Sendable () async -> [String]

    public static func buildBriefing(
        dataPolicy: DataPolicy,
        timerStore: FamilyTimerStore,
        listStore: FamilyListStore,
        homeSnapshotProvider: HomeSnapshotProvider? = nil,
        externalProvider: ExternalNoteProvider? = nil
    ) async -> (snapshot: FamilyBriefingSnapshot, spoken: String) {
        let homeResult: (connected: Bool, total: Int, active: [HomeDeviceSnapshotItem])
        if let homeSnapshotProvider {
            homeResult = await homeSnapshotProvider()
        } else {
            homeResult = (false, 0, [])
        }

        let activeTimers = await timerStore.activeTimers()
        let shoppingCount = await listStore.pendingCount(listName: FamilyListStore.defaultListName)
        let todoCount = await listStore.pendingCount(listName: FamilyListStore.todoListName)
        let totalPending = await listStore.pendingCount(listName: nil)
        let otherCount = max(0, totalPending - shoppingCount - todoCount)

        // Hard DataPolicy gate: NEVER invoke any public external provider in `.local` mode.
        let externalNotes: [String]
        if dataPolicy != .local, let externalProvider {
            externalNotes = await externalProvider()
        } else {
            externalNotes = []
        }

        let snapshot = FamilyBriefingSnapshot(
            homeConnected: homeResult.connected,
            totalCheckedDevices: homeResult.total,
            activeDevices: homeResult.active,
            activeTimers: activeTimers,
            shoppingPendingCount: shoppingCount,
            todoPendingCount: todoCount,
            otherPendingCount: otherCount,
            externalNotes: externalNotes
        )
        return (snapshot, formatSpoken(snapshot))
    }

    public static func formatSpoken(_ snapshot: FamilyBriefingSnapshot) -> String {
        var clauses = [String]()

        if snapshot.homeConnected {
            if snapshot.activeDevices.isEmpty {
                clauses.append("家里已接入的灯光和开关目前都关着")
            } else {
                let preview = snapshot.activeDevices.prefix(3).map(\.name).joined(separator: "、")
                if snapshot.activeDevices.count <= 3 {
                    clauses.append("家里目前开着\(preview)，共 \(snapshot.activeDevices.count) 台设备")
                } else {
                    clauses.append("家里目前开着\(preview)等 \(snapshot.activeDevices.count) 台设备")
                }
            }
        } else {
            clauses.append("智能家居还没连接")
        }

        if snapshot.activeTimers.isEmpty {
            clauses.append("没有进行中的提醒")
        } else if snapshot.activeTimers.count == 1, let only = snapshot.activeTimers.first {
            clauses.append("有 1 个进行中的提醒「\(only.label)」")
        } else {
            clauses.append("有 \(snapshot.activeTimers.count) 个进行中的提醒")
        }

        if snapshot.totalPendingListItems == 0 {
            clauses.append("采购清单和待办都清空了")
        } else {
            var listParts = [String]()
            if snapshot.shoppingPendingCount > 0 {
                listParts.append("采购清单还有 \(snapshot.shoppingPendingCount) 项")
            }
            if snapshot.todoPendingCount > 0 {
                listParts.append("待办还有 \(snapshot.todoPendingCount) 项")
            }
            if snapshot.otherPendingCount > 0 {
                listParts.append("其他备忘还有 \(snapshot.otherPendingCount) 项")
            }
            clauses.append(listParts.joined(separator: "，"))
        }

        let firstSentence = clauses.joined(separator: "；") + "。"
        let cleanedNotes = snapshot.externalNotes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if cleanedNotes.isEmpty {
            return firstSentence
        }
        return firstSentence + cleanedNotes.prefix(2).joined(separator: "，") + "。"
    }
}

// MARK: - Configurable Compound Family Scenes / Routines

public enum FamilySceneAction: Codable, Equatable, Sendable {
    case homeOn(target: String)
    case homeOff(target: String)
    case homeBrightness(target: String, brightness: Int)
    case homeScene(target: String)
    case media(action: String, value: Int = 0)
    case timer(label: String, durationSeconds: Int)
    case macOpenApp(app: String)
    case macDangerous(operation: String, target: String? = nil)

    public var isHomeAction: Bool {
        switch self {
        case .homeOn, .homeOff, .homeBrightness, .homeScene: true
        default: false
        }
    }

    public var displaySummary: String {
        switch self {
        case .homeOn(let target): return "打开\(target)"
        case .homeOff(let target): return "关闭\(target)"
        case .homeBrightness(let target, let brightness): return "\(target)亮度调到 \(brightness)%"
        case .homeScene(let target): return "切换场景「\(target)」"
        case .media(let action, let value):
            switch action {
            case "pause": return "暂停播放"
            case "play": return "继续播放"
            case "mute": return "系统静音"
            case "unmute": return "取消静音"
            case "set_volume": return "音量调到 \(value)%"
            case "adjust_volume": return value >= 0 ? "音量调高 \(value)%" : "音量调低 \(abs(value))%"
            default: return "媒体操作(\(action))"
            }
        case .timer(let label, let durationSeconds):
            return "设提醒「\(label)」(\(FamilyTimerStore.formatDuration(durationSeconds)))"
        case .macOpenApp(let app):
            return "打开应用「\(app)」"
        case .macDangerous(let operation, _):
            let opLabel = MacDangerousOperation(rawValue: operation)?.label ?? operation
            return "高危系统操作「\(opLabel)」"
        }
    }

    public func toToolCall() -> ToolCall? {
        switch self {
        case .homeOn(let target):
            return ToolCall(.homeOn, text: target)
        case .homeOff(let target):
            return ToolCall(.homeOff, text: target)
        case .homeBrightness(let target, let brightness):
            return ToolCall(.homeBrightness, value: brightness, text: target)
        case .homeScene(let target):
            return ToolCall(.homeScene, text: target)
        case .media(let action, let value):
            switch action {
            case "play": return ToolCall(.play)
            case "pause": return ToolCall(.pause)
            case "next": return ToolCall(.nextTrack)
            case "previous": return ToolCall(.previousTrack)
            case "seek": return ToolCall(.seek, value: value)
            case "set_volume": return ToolCall(.systemVolume, value: value)
            case "adjust_volume": return ToolCall(.adjustSystemVolume, value: value)
            case "mute": return ToolCall(.muteSystem)
            case "unmute": return ToolCall(.unmuteSystem)
            default: return nil
            }
        case .timer(let label, let durationSeconds):
            return ToolCall(.familyTimerAdd, value: durationSeconds, text: label)
        case .macOpenApp(let app):
            return ToolCall(.macOpenApp, text: app)
        case .macDangerous(let operation, let target):
            return ToolCall(.macDangerousAction, text: operation, scope: target)
        }
    }
}

public struct FamilyScene: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var triggers: [String]
    public var actions: [FamilySceneAction]
    public var isPresetSkeleton: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        triggers: [String] = [],
        actions: [FamilySceneAction] = [],
        isPresetSkeleton: Bool = false
    ) {
        self.id = id
        self.name = name
        self.triggers = triggers
        self.actions = actions
        self.isPresetSkeleton = isPresetSkeleton
    }

    /// Built-in scene template skeletons with zero hardcoded personal device entities.
    public static let defaultPresets: [FamilyScene] = [
        FamilyScene(
            id: "preset-movie",
            name: "看电影",
            triggers: ["看电影", "观影模式", "电影模式", "我要看电影了"],
            actions: [],
            isPresetSkeleton: true
        ),
        FamilyScene(
            id: "preset-goodnight",
            name: "晚安",
            triggers: ["晚安", "睡觉", "睡前模式", "我要睡了"],
            actions: [],
            isPresetSkeleton: true
        )
    ]
}

/// Thread-safe, locally persisted configurable compound scene store.
/// 100% on-device, zero hardcoded personal entity IDs.
public actor FamilySceneStore {
    public static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
            .appendingPathComponent("family_scenes.json")
    }()

    private let fileURL: URL
    private var scenes: [FamilyScene] = []
    private var loaded = false

    public init(fileURL: URL = FamilySceneStore.defaultURL) {
        self.fileURL = fileURL
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([FamilyScene].self, from: data) {
            scenes = decoded
        } else {
            scenes = FamilyScene.defaultPresets
        }
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(scenes)
        try data.write(to: fileURL, options: .atomic)
    }

    public func list() -> [FamilyScene] {
        ensureLoaded()
        return scenes
    }

    public func find(matching query: String) -> FamilyScene? {
        ensureLoaded()
        let clean = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !clean.isEmpty else { return nil }
        let lower = clean.lowercased()

        if let exact = scenes.first(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            return exact
        }
        if let byTrigger = scenes.first(where: { scene in
            scene.triggers.contains { $0.caseInsensitiveCompare(clean) == .orderedSame }
        }) {
            return byTrigger
        }
        return scenes.first { scene in
            lower.contains(scene.name.lowercased())
                || scene.triggers.contains { !$0.isEmpty && lower.contains($0.lowercased()) }
        }
    }

    @discardableResult
    public func upsert(_ scene: FamilyScene) throws -> FamilyScene {
        ensureLoaded()
        let cleanName = scene.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, cleanName.count <= 32 else {
            throw Problem.message("情景名称需要在 1 到 32 个字之间。")
        }
        let cleanTriggers = Array(Set(
            scene.triggers
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )).sorted()
        var normalized = scene
        normalized.name = cleanName
        normalized.triggers = cleanTriggers.isEmpty ? [cleanName] : cleanTriggers

        if let idx = scenes.firstIndex(where: { $0.id == normalized.id || $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            scenes[idx] = normalized
        } else {
            scenes.append(normalized)
        }
        try persist()
        return normalized
    }

    @discardableResult
    public func remove(idOrName: String) throws -> Bool {
        ensureLoaded()
        let clean = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let before = scenes.count
        scenes.removeAll { $0.id == clean || $0.name.caseInsensitiveCompare(clean) == .orderedSame }
        guard scenes.count != before else { return false }
        try persist()
        return true
    }

    public func resetToDefaults() throws {
        ensureLoaded()
        scenes = FamilyScene.defaultPresets
        try persist()
    }
}

// MARK: - Unified Scene Evaluation & Fail-Fast Execution

public enum FamilySceneEvaluation: Equatable, Sendable {
    case empty(message: String)
    case allow(steps: [FamilySceneAction], resolvedHome: [HomeResolvedStep])
    case requireConfirmation(prompt: String, steps: [FamilySceneAction], resolvedHome: [HomeResolvedStep])
    case deny(message: String)
}

public struct FamilySceneExecutionResult: Equatable, Sendable {
    public let succeeded: Bool
    public let completedDetails: [String]
    public let failedDetail: String?
    public let spokenReply: String

    public init(succeeded: Bool, completedDetails: [String], failedDetail: String? = nil, spokenReply: String) {
        self.succeeded = succeeded
        self.completedDetails = completedDetails
        self.failedDetail = failedDetail
        self.spokenReply = spokenReply
    }
}

public enum FamilySceneRunner {
    /// Expands a `FamilyScene` and validates every action through the unified `ExecutionPolicy`.
    /// Daily reversible actions execute directly in `.autonomous` mode; any sensitive or dangerous step requires confirmation.
    public static func evaluate(
        scene: FamilyScene,
        entry: ExecutionEntry,
        bindings: [HomeBinding],
        discoveredBindings: [HomeBinding] = [],
        rooms: [RoomLighting: String] = [:],
        displayNames: [String: String] = [:],
        desktopEnabled: Bool = false,
        confirmationMode: ExecutionConfirmationMode = .defaultMode,
        restrictToBoundTargets: Bool = false,
        memberRole: FamilyRole = .owner
    ) -> FamilySceneEvaluation {
        if memberRole.isRestricted {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        guard !scene.actions.isEmpty else {
            return .empty(message: "「\(scene.name)」情景还没有配置具体动作，可以在 Mac 设置里的「家庭工具与情景」添加。")
        }

        var homeCalls = [ToolCall]()
        var nonHomeCalls = [ToolCall]()

        for action in scene.actions {
            guard let call = action.toToolCall(), call.valid else {
                return .deny(message: "「\(scene.name)」情景中存在无效动作「\(action.displaySummary)」，已取消执行。")
            }
            if call.action.household {
                homeCalls.append(call)
            } else {
                nonHomeCalls.append(call)
            }
        }

        var resolvedHome = [HomeResolvedStep]()
        var confirmationPrompts = [String]()

        // 1. Evaluate all household steps together so batch/sensitive/scene policies apply consistently.
        if !homeCalls.isEmpty {
            let homeDecision = ExecutionPolicy.evaluate(
                homeCalls,
                entry: entry,
                bindings: bindings,
                discoveredBindings: discoveredBindings,
                rooms: rooms,
                displayNames: displayNames,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: memberRole
            )
            switch homeDecision {
            case .deny(let message):
                return .deny(message: "「\(scene.name)」无法执行：\(message)")
            case .allow(_, let resolved):
                resolvedHome = resolved
            case .requireConfirmation(_, let prompt, let resolved):
                resolvedHome = resolved
                confirmationPrompts.append(prompt)
            }
        }

        // 2. Evaluate each non-household step through ExecutionPolicy as well.
        for call in nonHomeCalls {
            let decision = ExecutionPolicy.evaluate(
                [call],
                entry: entry,
                bindings: bindings,
                discoveredBindings: discoveredBindings,
                rooms: rooms,
                displayNames: displayNames,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: memberRole
            )
            switch decision {
            case .deny(let message):
                return .deny(message: "「\(scene.name)」无法执行：\(message)")
            case .allow:
                break
            case .requireConfirmation(_, let prompt, _):
                confirmationPrompts.append(prompt)
            }
        }

        if let firstPrompt = confirmationPrompts.first {
            let prompt = "情景「\(scene.name)」包含需要确认的操作：\(firstPrompt)"
            return .requireConfirmation(prompt: prompt, steps: scene.actions, resolvedHome: resolvedHome)
        }

        return .allow(steps: scene.actions, resolvedHome: resolvedHome)
    }

    /// Executes an already-authorized scene step by step with strict Fail-Fast behavior.
    public static func execute(
        isolation: isolated (any Actor)? = #isolation,
        scene: FamilyScene,
        steps: [FamilySceneAction],
        resolvedHome: [HomeResolvedStep],
        executeHomeStep: (HomeResolvedStep) async throws -> HomeVerificationResult,
        executeMediaStep: (ToolCall) async throws -> String,
        executeTimerStep: (String, Int) async throws -> FamilyTimerItem,
        executeMacOpenAppStep: (String) async throws -> String,
        executeMacDangerousStep: ((MacDangerousOperation, String?) async throws -> String)? = nil
    ) async -> FamilySceneExecutionResult {
        var homeCursor = 0
        var completedDetails = [String]()

        for action in steps {
            if Task.isCancelled {
                return FamilySceneExecutionResult(
                    succeeded: false,
                    completedDetails: completedDetails,
                    failedDetail: "操作已取消",
                    spokenReply: "「\(scene.name)」已中止。"
                )
            }
            do {
                switch action {
                case .homeOn, .homeOff, .homeBrightness, .homeScene:
                    guard homeCursor < resolvedHome.count else {
                        let fail = "设备解析异常：\(action.displaySummary)"
                        return failFast(scene: scene, completed: completedDetails, failed: fail)
                    }
                    let resolved = resolvedHome[homeCursor]
                    homeCursor += 1
                    let outcome = try await executeHomeStep(resolved)
                    guard outcome.verified else {
                        return failFast(scene: scene, completed: completedDetails, failed: outcome.spokenReply)
                    }
                    completedDetails.append(outcome.detail)

                case .media:
                    guard let call = action.toToolCall() else {
                        return failFast(scene: scene, completed: completedDetails, failed: "不支持的媒体动作")
                    }
                    let detail = try await executeMediaStep(call)
                    completedDetails.append(detail)

                case .timer(let label, let durationSeconds):
                    let item = try await executeTimerStep(label, durationSeconds)
                    completedDetails.append("已设提醒「\(item.label)」(\(FamilyTimerStore.formatDuration(item.durationSeconds)))")

                case .macOpenApp(let app):
                    let detail = try await executeMacOpenAppStep(app)
                    completedDetails.append(detail)

                case .macDangerous(let operation, let target):
                    guard let op = MacDangerousOperation(rawValue: operation) else {
                        return failFast(scene: scene, completed: completedDetails, failed: "不支持的高危操作")
                    }
                    if let executeMacDangerousStep {
                        let detail = try await executeMacDangerousStep(op, target)
                        completedDetails.append(detail)
                    } else {
                        let detail = "出于系统安全保护，「\(op.label)」请在 Mac 本机系统菜单中手动完成。"
                        completedDetails.append(detail)
                    }
                }
            } catch {
                return failFast(scene: scene, completed: completedDetails, failed: error.localizedDescription)
            }
        }

        let spoken = "「\(scene.name)」已执行完成，共处理了 \(completedDetails.count) 步。"
        return FamilySceneExecutionResult(
            succeeded: true,
            completedDetails: completedDetails,
            failedDetail: nil,
            spokenReply: spoken
        )
    }

    private static func failFast(
        scene: FamilyScene,
        completed: [String],
        failed: String
    ) -> FamilySceneExecutionResult {
        let prefix = completed.isEmpty ? "" : "前 \(completed.count) 步已完成，"
        return FamilySceneExecutionResult(
            succeeded: false,
            completedDetails: completed,
            failedDetail: failed,
            spokenReply: "执行「\(scene.name)」时中断了：\(prefix)\(failed) 后续步骤已停止。"
        )
    }
}
