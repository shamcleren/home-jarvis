import Foundation

/// Entry surface invoking the unified execution policy.
public enum ExecutionEntry: String, Equatable, Sendable {
    case standard
    case realtime
    case compatible
}

/// Configurable confirmation policy shared across Standard, Realtime, and Compatible/Local paths.
public enum ExecutionConfirmationMode: String, CaseIterable, Codable, Sendable {
    /// Default: single-device, batch lighting, and regular scenes execute directly without extra confirmation.
    case autonomous
    /// Single-device common controls execute directly; batch writes (2+) and scenes require confirmation.
    case highRiskOnly
    /// All household write operations require explicit confirmation.
    case strict

    public static let preferenceKey = "jarvis.execution.confirmationMode"
    public static let defaultMode: Self = .autonomous

    public var label: String {
        switch self {
        case .autonomous: "免确认（直接执行）"
        case .highRiskOnly: "仅批量与场景确认"
        case .strict: "全部写操作确认"
        }
    }
}

/// Unified risk tier shared across standard, Realtime, and compatible/local entry points.
public enum ExecutionRiskLevel: String, Equatable, Sendable {
    case readOnly
    case lowRisk
    case standardWrite
    case highRiskWrite
    /// Truly irreversible or sensitive system actions (shutdown, restart, sleep, force-quit, delete file, desktop write)
    /// that ALWAYS require explicit user confirmation even in `autonomous` mode.
    case irreversibleOrSensitive

    public var requiresConfirmation: Bool {
        self == .highRiskWrite || self == .irreversibleOrSensitive
    }
}

/// Explicit user confirmation or cancellation intent parsed from a follow-up utterance.
public enum ConfirmationIntent: Equatable, Sendable {
    case confirm
    case cancel
}

/// A validated home action bound to a concrete whitelisted `HomeBinding`.
public struct HomeResolvedStep: Equatable, Sendable {
    public let call: ToolCall
    public let device: HomeBinding
    public let displayName: String
    public let description: String

    public init(call: ToolCall, device: HomeBinding, displayName: String, description: String) {
        self.call = call
        self.device = device
        self.displayName = displayName
        self.description = description
    }
}

/// Outcome of the unified pre-execution safety and permission check.
public enum ExecutionDecision: Equatable, Sendable {
    case allow(risk: ExecutionRiskLevel, resolvedHome: [HomeResolvedStep])
    case requireConfirmation(risk: ExecutionRiskLevel, prompt: String, resolvedHome: [HomeResolvedStep])
    case deny(message: String)
}

/// Unified code-level device scope verification, configurable confirmation policy, and risk tiering
/// shared across Standard (CloudBrain), OpenAI Realtime, and Compatible/Local paths.
public enum ExecutionPolicy {
    public static let restrictToBoundTargetsPreferenceKey = "jarvis.execution.restrictToBoundTargets"

    public static func loadConfirmationMode(in defaults: UserDefaults = .standard) -> ExecutionConfirmationMode {
        guard let raw = defaults.string(forKey: ExecutionConfirmationMode.preferenceKey),
              let mode = ExecutionConfirmationMode(rawValue: raw) else {
            return .defaultMode
        }
        return mode
    }

    public static func saveConfirmationMode(_ mode: ExecutionConfirmationMode, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: ExecutionConfirmationMode.preferenceKey)
    }

    public static func loadRestrictToBoundTargets(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: restrictToBoundTargetsPreferenceKey) as? Bool ?? false
    }

    public static func saveRestrictToBoundTargets(_ restricted: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(restricted, forKey: restrictToBoundTargetsPreferenceKey)
    }

    /// Computes the effective home device pool according to `restrictToBoundTargets`.
    /// - When `true`: strictly returns manually bound whitelist devices (`bound`).
    /// - When `false` (default): merges manually bound devices with HA-discovered real devices,
    ///   preserving manual aliases on conflict and sorting newly discovered devices deterministically for KV cache stability.
    public static func effectiveBindings(
        bound: [HomeBinding],
        discovered: [HomeBinding],
        restrictToBoundTargets: Bool
    ) -> [HomeBinding] {
        if restrictToBoundTargets || discovered.isEmpty {
            return bound
        }
        var seenEntities = Set(bound.map(\.entity))
        var seenNames = Set(bound.map(\.name))
        var extra = [HomeBinding]()
        for item in discovered {
            guard seenEntities.insert(item.entity).inserted,
                  seenNames.insert(item.name).inserted else { continue }
            extra.append(item)
        }
        extra.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return bound + extra
    }

    private static let confirmPhrases: Set<String> = [
        "确认", "确认执行", "好的", "好", "好啊", "好呀", "好吧",
        "执行", "执行吧", "可以", "行", "没问题", "嗯", "嗯嗯",
        "是的", "对", "确定", "同意", "好的确认", "嗯确认", "可以执行"
    ]

    private static let cancelPhrases: Set<String> = [
        "取消", "取消操作", "算了", "算了吧", "还是算了",
        "不用", "不用了", "不要", "不要了", "不需要",
        "别", "别执行", "别执行了", "别动", "不执行", "不确认", "停止"
    ]

    private static let sensitiveDeviceKeywords = [
        "锁", "门锁", "门", "窗", "总闸", "电闸", "断路器",
        "水阀", "燃气", "煤气", "报警", "警戒", "安防", "摄像",
        "电源", "总开关", "插座", "空调", "热水器", "净水", "扫地"
    ]

    /// Parses a standalone confirmation or cancellation reply when a pending action is awaiting approval.
    /// Compound utterances with extra instructions return `nil` so they are never misclassified.
    public static func parseConfirmationIntent(_ raw: String) -> ConfirmationIntent? {
        let compact = raw.filter { !$0.isWhitespace && !$0.isPunctuation }
        guard !compact.isEmpty, compact.count <= 12 else { return nil }
        if confirmPhrases.contains(compact) { return .confirm }
        if cancelPhrases.contains(compact) { return .cancel }
        return nil
    }

    private static let writeSuppressionMarkers = [
        "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一",
        "别打开", "别关闭", "别关掉", "别开启", "别调暗", "别调亮", "别切换",
        "别开", "别关", "别调", "别切", "别动",
        "不要打开", "不要关闭", "不要关掉", "不要开启",
        "不要开", "不要关", "不要调", "不要切", "不要动",
        "不用打开", "不用关闭", "不用关掉",
        "不用开", "不用关", "不用调", "不用切",
        "先别打开", "先别关闭", "先别关掉",
        "先别开", "先别关", "先别调", "先别动",
        "算了", "「", "」", "“", "”", "\""
    ]

    private static let memoryWriteSuppressionMarkers = [
        "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "假设",
        "别记住", "不要记住", "不用记住", "别记下来", "不要记下来", "不用记下来",
        "别记", "不要记", "不用记", "先别记", "先不要记",
        "算了", "「", "」", "“", "”", "\""
    ]

    /// Code-level anti-accidental-write guard for local long-term memory writes:
    /// suppresses hallucinated `remember` calls on negated, retracted, quoted, or hypothetical utterances.
    public static func isMemoryWriteSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        return memoryWriteSuppressionMarkers.contains(where: compact.contains)
    }

    /// Code-level anti-accidental-write guard for household write actions:
    /// even if a model hallucinates a write tool call on a negated, retracted, quoted, or hypothetical utterance,
    /// household writes are suppressed with 0 HA requests.
    public static func isWriteSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if writeSuppressionMarkers.contains(where: compact.contains) {
            return true
        }
        return false
    }

    /// Resolves a user/model-supplied device name strictly against the active device pool.
    /// Never guesses or substitutes an unknown/hallucinated device.
    public static func resolveBinding(
        _ rawName: String,
        in bindings: [HomeBinding],
        rooms: [RoomLighting: String] = [:]
    ) -> HomeBinding? {
        let cleaned = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !cleaned.isEmpty else { return nil }

        if let exact = bindings.first(where: { $0.name == cleaned }) {
            return exact
        }

        let compact = cleaned.filter { !$0.isWhitespace }
        for room in RoomLighting.allCases {
            guard let id = rooms[room], !id.isEmpty,
                  let target = bindings.first(where: { $0.entity == id && !$0.isScene }) else { continue }
            let roomWords: [String] = room == .bedroom
                ? ["卧室", "卧室灯", "主卧", "主卧灯", "房间", "房间灯", "卧室主灯", "主卧主灯"]
                : ["小房间", "小房间灯", "衣帽间", "衣帽间灯", "衣帽间主灯"]
            if roomWords.contains(compact) {
                return target
            }
        }

        // Tolerate a single "的" particle ("客厅的灯" -> "客厅灯") only when it uniquely matches one binding.
        let withoutDe = compact.replacingOccurrences(of: "的", with: "")
        let matches = bindings.filter { $0.name.filter { !$0.isWhitespace } == withoutDe }
        if matches.count == 1 { return matches[0] }
        return nil
    }

    /// Returns true if the bound device is a sensitive non-lighting control (e.g., lock, breaker, alarm).
    public static func isSensitiveDevice(_ device: HomeBinding, rooms: [RoomLighting: String] = [:]) -> Bool {
        if device.isScene { return false }
        if sensitiveDeviceKeywords.contains(where: { device.name.contains($0) }) {
            return true
        }
        if !device.isSwitch { return false }
        if rooms.values.contains(device.entity) { return false }
        if device.name.contains("灯") || device.name.contains("开关") { return false }
        return true
    }

    /// Evaluates a sequence of tool calls against the unified device scope, confirmation mode, member role, and risk-tier policy.
    public static func evaluate(
        _ steps: [ToolCall],
        entry: ExecutionEntry,
        bindings: [HomeBinding],
        discoveredBindings: [HomeBinding] = [],
        rooms: [RoomLighting: String] = [:],
        displayNames: [String: String] = [:],
        desktopEnabled: Bool = false,
        confirmationMode: ExecutionConfirmationMode = .defaultMode,
        restrictToBoundTargets: Bool = false,
        memberRole: FamilyRole = .owner
    ) -> ExecutionDecision {
        guard !steps.isEmpty else {
            return .allow(risk: .readOnly, resolvedHome: [])
        }
        guard steps.allSatisfy(\.valid) else {
            return .deny(message: "刚才没太听明白具体怎么操作，麻烦再说一遍。")
        }

        // 1. High-risk irreversible Mac operations (shutdown/restart/sleep/force-quit/delete-file/desktop-write):
        //    NEVER allowed for restricted roles or in compatible mode; ALWAYS require confirmation elsewhere.
        if steps.contains(where: { $0.action.isMacDangerous }) {
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            if entry == .compatible {
                return .deny(message: "这类高危系统操作当前不会自动执行。")
            }
            guard steps.count == 1, let only = steps.first,
                  let op = MacDangerousOperation(rawValue: only.text) else {
                return .deny(message: "这类高危操作请单独说明。")
            }
            return .requireConfirmation(
                risk: .irreversibleOrSensitive,
                prompt: op.confirmationPrompt(target: only.scope),
                resolvedHome: []
            )
        }

        // 2. Desktop GUI actions: blocked for restricted roles and in compatible mode; gated by desktopEnabled elsewhere.
        if steps.contains(where: { $0.action.desktop }) {
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            if entry == .compatible {
                return .deny(message: "当前暂不支持控制电脑桌面。")
            }
            guard desktopEnabled else {
                return .deny(message: "请先在 Mac 控制台开启「桌面控制」。")
            }
            let hasGuiWrite = steps.contains { [.click, .type, .enter, .orcaMessage].contains($0.action) }
            return .allow(risk: hasGuiWrite ? .irreversibleOrSensitive : .highRiskWrite, resolvedHome: [])
        }

        // 2. Household actions: code-level device scope verification + configurable confirmation policy.
        if steps.contains(where: { $0.action.household }) {
            let allowedPool = effectiveBindings(
                bound: bindings,
                discovered: discoveredBindings,
                restrictToBoundTargets: restrictToBoundTargets
            )
            var resolved = [HomeResolvedStep]()
            resolved.reserveCapacity(steps.count)

            for step in steps {
                guard step.action.household else {
                    return .deny(message: "请把家居控制和其他操作分开说。")
                }
                let rawTarget = step.text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "「", with: "")
                    .replacingOccurrences(of: "」", with: "")
                guard let device = resolveBinding(rawTarget, in: allowedPool, rooms: rooms) else {
                    let label = rawTarget.isEmpty ? "这台设备" : rawTarget
                    if restrictToBoundTargets {
                        return .deny(message: "还没绑定\(label)，暂时没法控制它。")
                    } else {
                        return .deny(message: "家里没找到\(label)，暂时没法控制它。")
                    }
                }
                let normalizedCall = ToolCall(step.action, value: step.value, text: device.name)
                let description: String
                do {
                    description = try device.describe(normalizedCall)
                } catch {
                    return .deny(message: error.localizedDescription)
                }
                let display = displayNames[device.name] ?? device.name
                resolved.append(HomeResolvedStep(
                    call: normalizedCall,
                    device: device,
                    displayName: display,
                    description: description
                ))
            }

            let writeSteps = resolved.filter { $0.call.action != .homeStatus }
            if writeSteps.isEmpty {
                return .allow(risk: .readOnly, resolvedHome: resolved)
            }

            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }

            // Phone shortcut scenes are forwarded to iPhone for explicit user confirmation there.
            if writeSteps.allSatisfy({ $0.device.phoneName != nil }) {
                return .allow(risk: .standardWrite, resolvedHome: resolved)
            }

            let isBatchWrite = writeSteps.count >= 2
            let hasScene = writeSteps.contains { $0.call.action == .homeScene || $0.device.isScene }
            let hasSensitive = writeSteps.contains { isSensitiveDevice($0.device, rooms: rooms) }

            let needsConfirmation: Bool
            switch confirmationMode {
            case .autonomous:
                // Default trusted mode: single-device, batch lighting, and regular scenes execute directly;
                // only truly sensitive non-lighting devices (locks, breakers, alarms) still prompt.
                needsConfirmation = hasSensitive
            case .highRiskOnly:
                needsConfirmation = isBatchWrite || hasScene || hasSensitive
            case .strict:
                needsConfirmation = true
            }

            if needsConfirmation {
                let prompt = confirmationPrompt(for: writeSteps)
                return .requireConfirmation(risk: .highRiskWrite, prompt: prompt, resolvedHome: resolved)
            }

            let risk: ExecutionRiskLevel = (isBatchWrite || hasScene || hasSensitive) ? .highRiskWrite : .standardWrite
            return .allow(risk: risk, resolvedHome: resolved)
        }

        // 3. Low-risk local memory operations (no confirmation required; pure local personal memory).
        if steps.allSatisfy({ $0.action.isMemory }) {
            guard steps.count == 1, let only = steps.first else {
                return .deny(message: "记住或忘掉事情请一次说一条。")
            }
            if memberRole.isRestricted && only.action == .memoryForget {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            return .allow(risk: .lowRisk, resolvedHome: [])
        }

        // 3b. Local family utilities (timers, shopping lists/memos, household briefings) and compound scene dispatch.
        if steps.allSatisfy({ $0.action.isFamilyUtility || $0.action.isFamilyScene }) {
            guard steps.count == 1, let only = steps.first else {
                return .deny(message: "提醒、清单、简报或情景请一次说一条。")
            }
            if memberRole.isRestricted {
                let allowedForRestricted: Set<Tool> = [
                    .familyTimerList, .familyTimerAdd, .familyListRead, .familyBriefing
                ]
                guard allowedForRestricted.contains(only.action) else {
                    return .deny(message: FamilyRole.restrictedActionPrompt)
                }
            }
            let isReadOnly = [.familyTimerList, .familyListRead, .familyBriefing].contains(only.action)
            return .allow(risk: isReadOnly ? .readOnly : .lowRisk, resolvedHome: [])
        }

        // 4. Read-only Mac system health query and NAS/local library search (no confirmation required).
        if steps.allSatisfy({ $0.action == .macSystemStatus || $0.action == .librarySearch }) {
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            guard steps.count == 1 else {
                return .deny(message: "请把查本机状态和搜文件分开说。")
            }
            if let only = steps.first, only.action == .librarySearch,
               LibrarySearchEngine.containsPathTraversal(only.text) {
                return .deny(message: "搜索词包含越界路径字符，已安全拦截。")
            }
            return .allow(risk: .readOnly, resolvedHome: [])
        }

        // 5. Low-risk whitelisted everyday Mac app opening/switching (no confirmation required; strict injection/whitelist check).
        if steps.allSatisfy({ $0.action == .macOpenApp }) {
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            guard steps.count == 1, let only = steps.first else {
                return .deny(message: "一次打开一个应用就好。")
            }
            do {
                _ = try MacAppCatalog.resolve(only.text)
                return .allow(risk: .lowRisk, resolvedHome: [])
            } catch {
                return .deny(message: error.localizedDescription)
            }
        }

        // 6. Low-risk local media playback and system-audio controls.
        if steps.allSatisfy({ $0.action == .systemStatus }) {
            return .allow(risk: .readOnly, resolvedHome: [])
        }
        if steps.allSatisfy({ CompatibleBrain.allowedMediaTools.contains($0.action) || $0.action == .systemStatus }) {
            return .allow(risk: .lowRisk, resolvedHome: [])
        }

        return .deny(message: "这个操作暂时不支持。")
    }

    /// Permission gate for read-only Mac screen inspection:
    /// `child` and `guest` roles are strictly prohibited from triggering Mac screenshots.
    public static func canCaptureMacScreen(memberRole: FamilyRole) -> Bool {
        !memberRole.isRestricted
    }

    /// Generates a concise, natural Mandarin confirmation prompt for pending home writes.
    public static func confirmationPrompt(for writeSteps: [HomeResolvedStep]) -> String {
        guard !writeSteps.isEmpty else { return "确认执行这个操作吗？" }
        if writeSteps.count == 1, let only = writeSteps.first {
            if only.call.action == .homeScene || only.device.isScene {
                return "这会切换到「\(only.displayName)」场景，确认执行吗？"
            }
            return "这会\(only.description)，确认执行吗？"
        }
        let names = writeSteps.map(\.displayName)
        if names.count == 2 {
            return "这会同时调整\(names[0])和\(names[1])，确认执行吗？"
        }
        return "这会同时调整\(names[0])、\(names[1])等 \(names.count) 台设备，确认执行吗？"
    }
}
