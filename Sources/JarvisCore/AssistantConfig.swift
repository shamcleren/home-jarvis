import Foundation

// MARK: - Room Alias Store (Multi-Light Room Grouping Persistence)

/// Persists user-customized room-to-device aliases in `UserDefaults` (zero Keychain access).
/// Enables natural multi-light room grouping such as adding "房间开关左键" into "卧室".
public enum RoomAliasStore {
    public static let preferenceKey = "jarvis.home.roomAliases"

    public static func canonicalRoomKey(_ raw: String) -> String {
        let compact = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace }
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !compact.isEmpty else { return "" }
        if ["卧室", "卧室灯", "主卧", "主卧灯", "房间", "房间灯", "卧室主灯", "主卧主灯"].contains(compact) {
            return "卧室"
        }
        if ["衣帽间", "衣帽间灯", "衣帽间主灯", "小房间", "小房间灯"].contains(compact) {
            return "衣帽间"
        }
        var key = compact
        for suffix in ["里面的灯", "里的灯", "所有灯", "全部灯", "的灯", "开关", "灯"] where key.hasSuffix(suffix) && key.count > suffix.count {
            key.removeLast(suffix.count)
            break
        }
        return key
    }

    public static func load(from defaults: UserDefaults = .standard) -> [String: [String]] {
        guard let data = defaults.data(forKey: preferenceKey),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        return normalize(decoded)
    }

    public static func save(_ aliases: [String: [String]], to defaults: UserDefaults = .standard) {
        let clean = normalize(aliases)
        if let data = try? JSONEncoder().encode(clean) {
            defaults.set(data, forKey: preferenceKey)
        }
    }

    @discardableResult
    public static func add(
        room: String,
        deviceNames: [String],
        in defaults: UserDefaults = .standard
    ) -> [String: [String]] {
        let key = canonicalRoomKey(room)
        guard !key.isEmpty else { return load(from: defaults) }
        var map = load(from: defaults)
        var list = map[key] ?? []
        for raw in deviceNames {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !list.contains(name) {
                list.append(name)
            }
        }
        map[key] = list
        let clean = normalize(map)
        save(clean, to: defaults)
        return clean
    }

    @discardableResult
    public static func remove(
        room: String,
        deviceNames: [String],
        in defaults: UserDefaults = .standard
    ) -> [String: [String]] {
        let key = canonicalRoomKey(room)
        guard !key.isEmpty else { return load(from: defaults) }
        var map = load(from: defaults)
        let toRemove = Set(deviceNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        if var list = map[key] {
            list.removeAll { toRemove.contains($0) }
            if list.isEmpty {
                map.removeValue(forKey: key)
            } else {
                map[key] = list
            }
        }
        let clean = normalize(map)
        save(clean, to: defaults)
        return clean
    }

    private static func normalize(_ raw: [String: [String]]) -> [String: [String]] {
        var result = [String: [String]]()
        for (room, devices) in raw {
            let key = canonicalRoomKey(room)
            guard !key.isEmpty else { continue }
            var merged = result[key] ?? []
            for item in devices {
                let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !merged.contains(clean) {
                    merged.append(clean)
                }
            }
            if !merged.isEmpty {
                result[key] = merged
            }
        }
        return result
    }
}

// MARK: - Conversational Configuration Tool (`assistant_config`)

public enum AssistantConfigAction: String, CaseIterable, Codable, Sendable {
    case setPersona = "set_persona"
    case manageMember = "manage_member"
    case bindRoomAlias = "bind_room_alias"
    case setPolicy = "set_policy"
    case saveRoutine = "save_routine"

    public var label: String {
        switch self {
        case .setPersona: "修改助手人设"
        case .manageMember: "管理家庭成员"
        case .bindRoomAlias: "绑定房间灯具别名"
        case .setPolicy: "修改安全与唤醒策略"
        case .saveRoutine: "保存复合情景"
        }
    }

    /// True when only the household owner (`FamilyRole.owner`) may perform this configuration action.
    public var requiresOwnerRole: Bool {
        self == .setPolicy || self == .manageMember
    }
}

public struct AssistantConfigRoutineAction: Codable, Equatable, Sendable {
    public let type: String
    public let target: String?
    public let value: Int?

    public init(type: String, target: String? = nil, value: Int? = nil) {
        self.type = type
        self.target = target
        self.value = value
    }
}

public struct AssistantConfigPayload: Codable, Equatable, Sendable {
    public let action: AssistantConfigAction

    // set_persona
    public let userTitle: String?
    public let assistantName: String?
    public let style: String?
    public let customTrait: String?

    // manage_member
    public let memberName: String?
    public let role: String?
    public let bindCurrentDevice: Bool?

    // bind_room_alias
    public let room: String?
    public let deviceName: String?
    public let deviceNames: [String]?
    public let aliasMode: String?

    // set_policy
    public let confirmationMode: String?
    public let wakeWordEnabled: Bool?
    public let wakeWords: [String]?

    // save_routine
    public let routineName: String?
    public let triggers: [String]?
    public let routineActions: [AssistantConfigRoutineAction]?
    public let description: String?

    public init(
        action: AssistantConfigAction,
        userTitle: String? = nil,
        assistantName: String? = nil,
        style: String? = nil,
        customTrait: String? = nil,
        memberName: String? = nil,
        role: String? = nil,
        bindCurrentDevice: Bool? = nil,
        room: String? = nil,
        deviceName: String? = nil,
        deviceNames: [String]? = nil,
        aliasMode: String? = nil,
        confirmationMode: String? = nil,
        wakeWordEnabled: Bool? = nil,
        wakeWords: [String]? = nil,
        routineName: String? = nil,
        triggers: [String]? = nil,
        routineActions: [AssistantConfigRoutineAction]? = nil,
        description: String? = nil
    ) {
        self.action = action
        self.userTitle = userTitle
        self.assistantName = assistantName
        self.style = style
        self.customTrait = customTrait
        self.memberName = memberName
        self.role = role
        self.bindCurrentDevice = bindCurrentDevice
        self.room = room
        self.deviceName = deviceName
        self.deviceNames = deviceNames
        self.aliasMode = aliasMode
        self.confirmationMode = confirmationMode
        self.wakeWordEnabled = wakeWordEnabled
        self.wakeWords = wakeWords
        self.routineName = routineName
        self.triggers = triggers
        self.routineActions = routineActions
        self.description = description
    }

    public func encodedText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard let text = String(data: data, encoding: .utf8), text.count <= 600 else {
            throw Problem.message("配置参数过长，请分次设置。")
        }
        return text
    }

    public static func decode(from text: String) throws -> AssistantConfigPayload {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AssistantConfigPayload.self, from: data) else {
            throw Problem.message("没太听明白这项配置要求，麻烦再说一遍。")
        }
        return decoded
    }

    public static func parsePersonaStyle(_ raw: String?) -> PersonaStyle? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "warmfamily", "warm", "温暖", "温暖家人", "家人", "亲切":
            return .warmFamily
        case "butler", "管家", "礼貌", "礼貌管家", "正式":
            return .butler
        case "concise", "简洁", "干练", "极简", "干练极简", "简短", "直接":
            return .concise
        default:
            if clean.contains("简洁") || clean.contains("简短") || clean.contains("干练") { return .concise }
            if clean.contains("管家") || clean.contains("礼貌") { return .butler }
            if clean.contains("温暖") || clean.contains("亲切") || clean.contains("家人") { return .warmFamily }
            return nil
        }
    }

    public static func parseFamilyRole(_ raw: String?) -> FamilyRole? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "owner", "家长", "主人", "家长/主人":
            return .owner
        case "member", "adult", "成人", "成员", "成人成员", "家人":
            return .member
        case "child", "kid", "儿童", "孩子", "小孩", "小朋友":
            return .child
        case "guest", "visitor", "访客", "客人":
            return .guest
        default:
            if clean.contains("家长") || clean.contains("主人") { return .owner }
            if clean.contains("儿童") || clean.contains("孩子") || clean.contains("小孩") { return .child }
            if clean.contains("访客") || clean.contains("客人") { return .guest }
            if clean.contains("成人") || clean.contains("成员") { return .member }
            return nil
        }
    }

    public static func parseConfirmationMode(_ raw: String?) -> ExecutionConfirmationMode? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "autonomous", "免确认", "直接执行", "自动":
            return .autonomous
        case "highriskonly", "high_risk_only", "highrisk", "高风险", "仅高风险", "仅批量与场景确认":
            return .highRiskOnly
        case "strict", "严格", "全部确认", "全部写操作确认":
            return .strict
        default:
            if clean.contains("免确认") || clean.contains("直接") { return .autonomous }
            if clean.contains("高风险") || clean.contains("批量") { return .highRiskOnly }
            if clean.contains("严格") || clean.contains("全部") { return .strict }
            return nil
        }
    }
}

// MARK: - Ack-First Async Voice Policy

public enum AckIntentCategory: String, Equatable, Sendable {
    case homeStatus
    case homeControl
    case configOrUtility
    case general
}

/// Provides ultra-short, natural, non-repetitive spoken acknowledgements for async local voice turns.
/// Hard safety rule: NEVER claims completion ("已打开/已关闭/已执行") and NEVER enters conversation memory.
public final class AckFirstVoicePolicy: @unchecked Sendable {
    public static let defaultDelayMs: Int = 350

    public static let phrasesByCategory: [AckIntentCategory: [String]] = [
        .homeStatus: [
            "好，我帮你看一下。",
            "稍等，我查一下。",
            "好，我这就看看。"
        ],
        .homeControl: [
            "好，马上帮你弄。",
            "行，我这就处理。",
            "好，马上给你办。"
        ],
        .configOrUtility: [
            "好，我来帮你处理一下。",
            "稍等，我这就记一下。",
            "行，我来帮你弄一下。"
        ],
        .general: [
            "嗯，我想一下。",
            "稍等，我想想。",
            "嗯，我看看。"
        ]
    ]

    /// Forbidden completion words that MUST never appear in any ack phrase.
    public static let forbiddenCompletionMarkers = [
        "已打开", "已关闭", "已经打开", "已经关闭", "已执行", "已完成", "关好了", "开好了"
    ]

    private let lock = NSLock()
    private var lastPhrase: String?
    private var cursor: Int = 0

    public init() {}

    /// Classifies an utterance into the best ack tone category without making network calls.
    public static func classify(_ transcript: String, bindings: [HomeBinding]) -> AckIntentCategory {
        if let intent = CompatibleResponseGuard.detectActionIntent(transcript, bindings: bindings) {
            switch intent {
            case .homeStatusQuery: return .homeStatus
            case .homeControl: return .homeControl
            case .macOpenApp: return .configOrUtility
            }
        }
        let compact = transcript.filter { !$0.isWhitespace }
        let configMarkers = [
            "以后叫我", "改名", "称呼", "说话简洁", "说话风格", "人设",
            "家庭成员", "设为", "算作", "归到", "唤醒词", "确认模式",
            "晚安模式", "观影模式", "看电影模式", "情景", "提醒我", "倒计时", "采购清单", "待办", "备忘"
        ]
        if configMarkers.contains(where: compact.contains) {
            return .configOrUtility
        }
        return .general
    }

    /// Picks the next ultra-short ack phrase for `category`, guaranteed never to repeat `lastPhrase` consecutively.
    public func nextPhrase(for category: AckIntentCategory) -> String {
        let pool = Self.phrasesByCategory[category] ?? Self.phrasesByCategory[.general]!
        return lock.withLock {
            let candidates = pool.filter { $0 != lastPhrase }
            let usable = candidates.isEmpty ? pool : candidates
            let chosen = usable[cursor % usable.count]
            cursor &+= 1
            lastPhrase = chosen
            return chosen
        }
    }
}
