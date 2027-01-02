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
    case getSummary = "get_summary"
    case setPersona = "set_persona"
    case manageMember = "manage_member"
    case bindRoomAlias = "bind_room_alias"
    case setPolicy = "set_policy"
    case setVoice = "set_voice"
    case saveRoutine = "save_routine"
    case manageCamera = "manage_camera"
    case setAnnouncementSpeaker = "set_announcement_speaker"
    case setImageConfig = "set_image_config"
    case setCanvasMode = "set_canvas_mode"

    public var label: String {
        switch self {
        case .getSummary: "查看当前配置"
        case .setPersona: "修改助手人设"
        case .manageMember: "管理家庭成员"
        case .bindRoomAlias: "绑定房间灯具别名"
        case .setPolicy: "修改运行与安全策略"
        case .setVoice: "调整语音与音色"
        case .saveRoutine: "保存复合情景"
        case .manageCamera: "管理摄像头隐私区"
        case .setAnnouncementSpeaker: "切换默认播报音箱"
        case .setImageConfig: "调整图像生成配置"
        case .setCanvasMode: "切换 Mac 画板默认模式"
        }
    }

    /// True when the action only reads sanitized configuration state without mutating anything.
    public var isReadOnly: Bool {
        self == .getSummary
    }

    /// True when only the household owner (`FamilyRole.owner`) may perform this configuration action.
    public var requiresOwnerRole: Bool {
        self == .setPolicy || self == .manageMember || self == .manageCamera || self == .setAnnouncementSpeaker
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
    public let dataPolicy: String?
    public let allowLAN: Bool?
    public let allowRemoteInLocal: Bool?
    public let confirmationMode: String?
    public let wakeWordEnabled: Bool?
    public let wakeWords: [String]?

    // set_voice
    public let voicePreset: String?
    public let ttsEnabled: Bool?

    // save_routine
    public let routineName: String?
    public let triggers: [String]?
    public let routineActions: [AssistantConfigRoutineAction]?
    public let description: String?

    // manage_camera / set_announcement_speaker
    public let cameraName: String?
    public let privacyZone: Bool?
    public let speakerName: String?

    // set_image_config
    public let imageModel: String?
    public let imageSize: String?
    public let imageQuality: String?

    // set_canvas_mode
    public let canvasMode: String?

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
        dataPolicy: String? = nil,
        allowLAN: Bool? = nil,
        allowRemoteInLocal: Bool? = nil,
        confirmationMode: String? = nil,
        wakeWordEnabled: Bool? = nil,
        wakeWords: [String]? = nil,
        voicePreset: String? = nil,
        ttsEnabled: Bool? = nil,
        routineName: String? = nil,
        triggers: [String]? = nil,
        routineActions: [AssistantConfigRoutineAction]? = nil,
        description: String? = nil,
        cameraName: String? = nil,
        privacyZone: Bool? = nil,
        speakerName: String? = nil,
        imageModel: String? = nil,
        imageSize: String? = nil,
        imageQuality: String? = nil,
        canvasMode: String? = nil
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
        self.dataPolicy = dataPolicy
        self.allowLAN = allowLAN
        self.allowRemoteInLocal = allowRemoteInLocal
        self.confirmationMode = confirmationMode
        self.wakeWordEnabled = wakeWordEnabled
        self.wakeWords = wakeWords
        self.voicePreset = voicePreset
        self.ttsEnabled = ttsEnabled
        self.routineName = routineName
        self.triggers = triggers
        self.routineActions = routineActions
        self.description = description
        self.cameraName = cameraName
        self.privacyZone = privacyZone
        self.speakerName = speakerName
        self.imageModel = imageModel
        self.imageSize = imageSize
        self.imageQuality = imageQuality
        self.canvasMode = canvasMode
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
        case "butler", "管家", "礼貌", "礼貌管家", "温柔管家", "正式":
            return .butler
        case "concise", "简洁", "干练", "极简", "干练极简", "简短", "直接":
            return .concise
        default:
            if clean.contains("简洁") || clean.contains("简短") || clean.contains("干练") || clean.contains("极简") { return .concise }
            if clean.contains("管家") || clean.contains("礼貌") { return .butler }
            if clean.contains("温暖") || clean.contains("亲切") || clean.contains("家人") || clean.contains("温柔") { return .warmFamily }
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
        case "autonomous", "免确认", "直接执行", "自动", "自主执行":
            return .autonomous
        case "highriskonly", "high_risk_only", "highrisk", "高风险", "仅高风险", "仅批量与场景确认":
            return .highRiskOnly
        case "strict", "严格", "严格确认", "全部确认", "全部写操作确认":
            return .strict
        default:
            if clean.contains("免确认") || clean.contains("直接") || clean.contains("自主") { return .autonomous }
            if clean.contains("高风险") || clean.contains("批量") { return .highRiskOnly }
            if clean.contains("严格") || clean.contains("全部") || clean.contains("每次") { return .strict }
            return nil
        }
    }

    public static func parseDataPolicy(_ raw: String?) -> DataPolicy? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "local", "纯本地", "仅本地", "本地", "离线", "本地模式", "纯本地模式", "仅本地模式":
            return .local
        case "hybrid", "混合", "混合模式", "云端文字", "云端":
            return .hybrid
        case "realtime", "实时", "实时语音", "原生实时", "实时模式", "实时语音模式":
            return .realtime
        default:
            if clean.contains("实时") || clean.contains("realtime") { return .realtime }
            if clean.contains("混合") || clean.contains("hybrid") || clean.contains("云端") { return .hybrid }
            if clean.contains("本地") || clean.contains("离线") || clean.contains("local") { return .local }
            return nil
        }
    }

    public static func parseVoicePreset(_ raw: String?) -> LocalTTSPreset? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        if let exact = LocalTTSPreset.all.first(where: { $0.id.lowercased() == clean || $0.voice.lowercased() == clean }) {
            return exact
        }
        if clean.contains("apple") || clean.contains("苹果") || clean.contains("系统语音") || clean == "系统" {
            return .appleSystem
        }
        if clean.contains("yunxi") || clean.contains("云希") || clean.contains("男声") || clean.contains("男音") {
            return .kokoroYunxi
        }
        if clean.contains("cosy") || clean.contains("口语") || clean.contains("自然女声") {
            return .cosyVoice2
        }
        if clean.contains("qwen") || clean.contains("mlx") {
            return .qwen3TTSMLX
        }
        if clean.contains("xiaoxiao") || clean.contains("xiaobei") || clean.contains("晓晓") || clean.contains("晓北") || clean.contains("女声") || clean.contains("女音") || clean.contains("kokoro") {
            return .kokoroXiaoxiao
        }
        return nil
    }

    public static func parseRealtimeVoice(_ raw: String?) -> RealtimeVoice? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        return RealtimeVoice.allCases.first { $0.rawValue.lowercased() == clean }
    }

    /// Returns true if the requested policy change widens outbound network exposure or relaxes execution confirmation.
    public static func isPolicyRelaxation(
        currentPolicy: DataPolicy,
        requestedPolicy: DataPolicy?,
        currentAllowLAN: Bool,
        requestedAllowLAN: Bool?,
        currentAllowRemoteInLocal: Bool = false,
        requestedAllowRemoteInLocal: Bool? = nil,
        currentConfirm: ExecutionConfirmationMode,
        requestedConfirm: ExecutionConfirmationMode?
    ) -> Bool {
        func policyRank(_ p: DataPolicy) -> Int {
            switch p {
            case .local: 0
            case .hybrid: 1
            case .realtime: 2
            }
        }
        func confirmStrictness(_ m: ExecutionConfirmationMode) -> Int {
            switch m {
            case .autonomous: 0
            case .highRiskOnly: 1
            case .strict: 2
            }
        }
        if let requestedPolicy, policyRank(requestedPolicy) > policyRank(currentPolicy) {
            return true
        }
        if let requestedAllowLAN, requestedAllowLAN && !currentAllowLAN {
            return true
        }
        if let requestedAllowRemoteInLocal, requestedAllowRemoteInLocal && !currentAllowRemoteInLocal {
            return true
        }
        if let requestedConfirm, confirmStrictness(requestedConfirm) < confirmStrictness(currentConfirm) {
            return true
        }
        return false
    }

    /// Ensures policy relaxation only occurs when the user's utterance states explicit change intent without hedging or negation.
    public static func hasExplicitRelaxationIntent(_ sentence: String) -> Bool {
        let compact = sentence.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        let hedgingOrNegation = ["如果", "假如", "要是", "万一", "能不能", "可以吗", "会不会", "不要", "别", "先不", "取消", "算了", "?", "？"]
        if hedgingOrNegation.contains(where: compact.contains) {
            return false
        }
        let explicitVerbs = ["切", "改", "换", "开", "启用", "允许", "设", "放宽", "调", "用", "免确认", "直接执行", "混合", "实时"]
        return explicitVerbs.contains(where: compact.contains)
    }
}

// MARK: - Sanitized Configuration Summary

public struct AssistantConfigSummary: Equatable, Sendable {
    public let dataPolicy: DataPolicy
    public let allowLAN: Bool
    public let allowRemoteInLocal: Bool
    public let remoteHostConfigured: Bool
    public let activeBrainLabel: String
    public let voiceSummary: String
    public let persona: AssistantPersona
    public let confirmationMode: ExecutionConfirmationMode
    public let wakeWordEnabled: Bool
    public let wakeWords: [String]
    public let roomAliasCount: Int
    public let routineCount: Int
    public let memberLabel: String
    public let cameraCount: Int
    public let defaultSpeakerName: String?
    public let imageGenerationLabel: String?
    public let canvasDisplayMode: MacCanvasDisplayMode?

    public init(
        dataPolicy: DataPolicy,
        allowLAN: Bool,
        allowRemoteInLocal: Bool = false,
        remoteHostConfigured: Bool = false,
        activeBrainLabel: String,
        voiceSummary: String,
        persona: AssistantPersona,
        confirmationMode: ExecutionConfirmationMode,
        wakeWordEnabled: Bool,
        wakeWords: [String],
        roomAliasCount: Int,
        routineCount: Int,
        memberLabel: String,
        cameraCount: Int = 0,
        defaultSpeakerName: String? = nil,
        imageGenerationLabel: String? = nil,
        canvasDisplayMode: MacCanvasDisplayMode? = nil
    ) {
        self.dataPolicy = dataPolicy
        self.allowLAN = allowLAN
        self.allowRemoteInLocal = allowRemoteInLocal
        self.remoteHostConfigured = remoteHostConfigured
        self.activeBrainLabel = activeBrainLabel
        self.voiceSummary = voiceSummary
        self.persona = persona
        self.confirmationMode = confirmationMode
        self.wakeWordEnabled = wakeWordEnabled
        self.wakeWords = wakeWords
        self.roomAliasCount = roomAliasCount
        self.routineCount = routineCount
        self.memberLabel = memberLabel
        self.cameraCount = max(0, cameraCount)
        let cleanSpeaker = defaultSpeakerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultSpeakerName = (cleanSpeaker?.isEmpty == false) ? cleanSpeaker : nil
        let cleanImage = imageGenerationLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.imageGenerationLabel = (cleanImage?.isEmpty == false) ? cleanImage : nil
        self.canvasDisplayMode = canvasDisplayMode
    }

    public func formattedSummary() -> String {
        let modeText: String = switch dataPolicy {
        case .local:
            if allowLAN && allowRemoteInLocal {
                "仅本地（允许局域网 · 允许 Tailscale 远程连回家）"
            } else if allowLAN {
                "仅本地（允许局域网）"
            } else if allowRemoteInLocal {
                "仅本地（允许 Tailscale 远程连回家，零云端出网）"
            } else {
                "仅本地"
            }
        case .hybrid: "混合模式"
        case .realtime: "实时语音模式"
        }
        let remoteStatus: String = {
            if dataPolicy == .local {
                if allowRemoteInLocal {
                    return remoteHostConfigured ? "已开启（Tailscale 内网直连，零云端大模型出网）" : "已允许（待填入 Tailscale 地址）"
                }
                return "已关闭（仅局域网）"
            }
            return remoteHostConfigured ? "已配置远程备选" : "未配置远程地址"
        }()
        let wakeText = wakeWordEnabled
            ? "已开启（\(wakeWords.isEmpty ? "贾维斯" : wakeWords.joined(separator: "、"))）"
            : "已关闭"
        let titlePart = persona.userTitle.isEmpty ? "未指定" : persona.userTitle
        var parts = [
            "运行模式：\(modeText)",
            "离家远程：\(remoteStatus)",
            "当前大脑：\(Self.redactSensitive(activeBrainLabel))",
            "语音：\(Self.redactSensitive(voiceSummary))",
            "人设：\(persona.assistantName)（称呼你「\(titlePart)」，\(persona.style.label)）",
            "执行确认：\(confirmationMode.label)",
            "唤醒词：\(wakeText)",
            "房间归属 \(roomAliasCount) 组 · 情景 \(routineCount) 个",
            "当前身份：\(memberLabel)"
        ]
        if cameraCount > 0 || defaultSpeakerName != nil {
            var ext = [String]()
            if cameraCount > 0 { ext.append("摄像头 \(cameraCount) 台") }
            if let speaker = defaultSpeakerName { ext.append("默认播报音箱「\(speaker)」") }
            parts.append(ext.joined(separator: "；"))
        }
        if let imageGenerationLabel {
            parts.append("图像生成：\(Self.redactSensitive(imageGenerationLabel))")
        }
        if let canvasDisplayMode {
            parts.append("Mac 画板默认模式：\(canvasDisplayMode.label)")
        }
        parts = parts.map { Self.redactSensitive($0) }
        return parts.joined(separator: "；") + "。"
    }

    /// Strips any accidental secret-like token pattern so summaries can never leak API keys or credentials.
    public static func redactSensitive(_ text: String) -> String {
        let patterns = [
            #"sk-[A-Za-z0-9_\-]{8,}"#,
            #"AIza[0-9A-Za-z_\-]{12,}"#,
            #"(?i)bearer\s+[A-Za-z0-9._\-]{8,}"#,
            #"(?i)(?:https?|rtsp|rtsps)://\S+"#,
            #"(?i)(api[_-]?key|token|secret|password)\s*[:=]\s*\S+"#
        ]
        var output = text
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "[已隐藏]")
            }
        }
        return output
    }
}

// MARK: - Deterministic Conversational Config Parser (Offline-Ready)

/// Parses common natural Chinese settings commands into structured `AssistantConfigPayload`
/// without requiring an active LLM, while keeping complex utterances eligible for LLM planning.
public enum ConversationalConfigParser {
    private static let generalNegationOrHedging = [
        "如果", "假如", "要是", "万一", "刚才说", "他说", "她说",
        "先别改", "不要改", "别改", "先不要", "算了"
    ]

    public static func parse(_ rawText: String) -> AssistantConfigPayload? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return nil }
        let compact = trimmed
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!？?，,"))
        guard !compact.isEmpty else { return nil }
        if generalNegationOrHedging.contains(where: compact.contains) {
            return nil
        }

        // 1. Read-only configuration summary queries
        let summaryPhrases = [
            "查看当前配置", "当前配置", "查看配置", "看看配置", "配置摘要",
            "查看当前设置", "当前设置", "查看设置", "看看设置", "我的设置",
            "现在是什么模式", "现在什么模式", "现在什么设置", "当前什么模式",
            "现在是什么配置", "现在用的什么模型", "当前状态摘要",
            "查看生图模型", "生图用的什么模型", "画图用的什么模型", "现在生图模型",
            "查看生图画质", "生图画质是什么", "画图画质是什么", "现在生图画质",
            "远程连接状态", "tailscale开了吗", "tailscale远程开了吗", "离家远程开了吗"
        ]
        let lowerCompact = compact.lowercased()
        if summaryPhrases.contains(where: lowerCompact.contains) {
            return AssistantConfigPayload(action: .getSummary)
        }

        // 1.1. Mac floating canvas default display mode ("以后画板默认用全局透明模式" / "切回卡片画板")
        let mentionsCanvas = compact.contains("画板") || compact.contains("涂鸦板") || compact.contains("屏幕批注")
        if mentionsCanvas && !compact.contains("不要") && !compact.contains("别切") && !compact.contains("别换") {
            let canvasSwitchVerbs = ["切", "改", "换", "设", "用", "默认", "恢复", "开启", "打开"]
            if canvasSwitchVerbs.contains(where: { compact.contains($0) }) {
                if compact.contains("全局透明") || compact.contains("透明叠加") || compact.contains("透明模式")
                    || compact.contains("透明画板") || compact.contains("屏幕批注") || compact.contains("全局置顶透明")
                    || lowerCompact.contains("transparent") || lowerCompact.contains("overlay") {
                    return AssistantConfigPayload(
                        action: .setCanvasMode,
                        canvasMode: MacCanvasDisplayMode.transparentOverlay.rawValue
                    )
                }
                if compact.contains("卡片画板") || compact.contains("卡片模式") || compact.contains("浮动卡片")
                    || compact.contains("普通画板") || compact.contains("窗口画板")
                    || lowerCompact.contains("card") {
                    return AssistantConfigPayload(
                        action: .setCanvasMode,
                        canvasMode: MacCanvasDisplayMode.card.rawValue
                    )
                }
            }
        }

        // 1.2. Image generation model, quality & default size configuration
        // e.g. "把生图模型改成 gpt-image-2.6-sunburst，画质改成 high，生图尺寸改成 1536x1024"
        let imageConfigMarkers = [
            "生图模型", "画图模型", "图像模型",
            "生图尺寸", "画图尺寸", "图像尺寸", "出图尺寸", "生图大小",
            "生图画质", "画图画质", "图像画质", "出图画质",
            "生图质量", "画图质量", "图像质量", "出图质量",
            "画质档位", "生图档位"
        ]
        let imageContextSwitch = (lowerCompact.contains("生图") || lowerCompact.contains("画图") || lowerCompact.contains("出图") || lowerCompact.contains("图像"))
            && ["切", "改", "换", "设", "调"].contains(where: { lowerCompact.contains($0) })
        if imageConfigMarkers.contains(where: { lowerCompact.contains($0) }) || imageContextSwitch {
            var matchedModel: String?
            // Match longer/more-specific model IDs first so `gpt-image-2.6-sunburst` wins over `gpt-image-2`.
            let orderedModels = [
                "gpt-image-2.6-sunburst", "gpt-image-2.6-flare",
                "gpt-image-2.5-sunburst", "gpt-image-2.5-flare",
                "gpt-image-2",
                "gpt-image-1-mini", "gpt-image-1.5", "gpt-image-1",
                "dall-e-3", "dall-e-2"
            ]
            for candidate in orderedModels {
                if lowerCompact.contains(candidate) {
                    matchedModel = candidate
                    break
                }
            }
            if matchedModel == nil {
                if lowerCompact.contains("2.5-sunburst") || lowerCompact.contains("2.5sunburst") {
                    matchedModel = "gpt-image-2.5-sunburst"
                } else if lowerCompact.contains("2.5-flare") || lowerCompact.contains("2.5flare") {
                    matchedModel = "gpt-image-2.5-flare"
                } else if lowerCompact.contains("sunburst") {
                    matchedModel = "gpt-image-2.6-sunburst"
                } else if lowerCompact.contains("flare") {
                    matchedModel = "gpt-image-2.6-flare"
                } else if lowerCompact.contains("dalle3") || lowerCompact.contains("dalle-3") {
                    matchedModel = "dall-e-3"
                }
            }

            let hasQualityCue = ["画质", "质量", "档位"].contains(where: { lowerCompact.contains($0) })
            let hasSizeCue = ["尺寸", "大小", "分辨率", "横屏", "横图", "宽屏", "竖屏", "竖图", "方图", "正方形"].contains(where: { lowerCompact.contains($0) })

            var matchedSize: String?
            for size in ["1024x1536", "1536x1024", "1024x1024"] {
                if lowerCompact.contains(size) {
                    matchedSize = size
                    break
                }
            }
            if matchedSize == nil {
                if lowerCompact.contains("横屏") || lowerCompact.contains("横图") || lowerCompact.contains("宽屏") {
                    matchedSize = "1536x1024"
                } else if lowerCompact.contains("竖屏") || lowerCompact.contains("竖图") {
                    matchedSize = "1024x1536"
                } else if lowerCompact.contains("方图") || lowerCompact.contains("正方形") {
                    matchedSize = "1024x1024"
                } else if (hasSizeCue && lowerCompact.contains("auto")) || lowerCompact.contains("自动尺寸") || lowerCompact.contains("尺寸自动") || lowerCompact.contains("默认自动") {
                    matchedSize = "auto"
                }
            }

            var matchedQuality: String?
            if lowerCompact.contains("high") {
                matchedQuality = "high"
            } else if lowerCompact.contains("medium") {
                matchedQuality = "medium"
            } else if lowerCompact.contains("low") {
                matchedQuality = "low"
            } else if hasQualityCue && (lowerCompact.contains("auto") || lowerCompact.contains("自动")) {
                matchedQuality = "auto"
            } else if hasQualityCue {
                if ["精细", "高清", "高画质", "高质量", "最高", "高档", "改成高", "改为高", "设为高", "调成高", "调高", "切到高", "换成高", "高一点"].contains(where: { lowerCompact.contains($0) }) {
                    matchedQuality = "high"
                } else if ["标准", "均衡", "中等", "中画质", "中档", "改成中", "改为中", "设为中", "调成中", "切到中", "换成中"].contains(where: { lowerCompact.contains($0) }) {
                    matchedQuality = "medium"
                } else if ["极速", "省钱", "省流", "快速", "低画质", "低质量", "低档", "改成低", "改为低", "设为低", "调成低", "调低", "切到低", "换成低"].contains(where: { lowerCompact.contains($0) }) {
                    matchedQuality = "low"
                }
            }

            if matchedModel != nil || matchedSize != nil || matchedQuality != nil {
                return AssistantConfigPayload(
                    action: .setImageConfig,
                    imageModel: matchedModel,
                    imageSize: matchedSize,
                    imageQuality: matchedQuality
                )
            }
        }

        // 1.5. Tailscale / remote-to-home connection toggles (zero cloud AI egress)
        if lowerCompact.contains("tailscale") || lowerCompact.contains("远程连接") || lowerCompact.contains("远程连回家") || lowerCompact.contains("离家远程") || lowerCompact.contains("连回家") {
            let disableRemoteMarkers = ["关闭", "关掉", "停用", "禁止", "取消", "禁用", "别开", "不要开", "不允许"]
            let enableRemoteMarkers = ["开启", "打开", "启用", "允许", "连回家"]
            if disableRemoteMarkers.contains(where: compact.contains) {
                return AssistantConfigPayload(action: .setPolicy, allowRemoteInLocal: false)
            }
            if enableRemoteMarkers.contains(where: compact.contains) {
                return AssistantConfigPayload(action: .setPolicy, allowRemoteInLocal: true)
            }
        }

        // 2. Wake word toggles & custom wake words
        if compact.contains("唤醒词") || compact.contains("唤醒") {
            let disableMarkers = ["静音", "关闭", "关掉", "停用", "取消", "禁用", "别开", "不要开"]
            let enableMarkers = ["开启", "打开", "启用", "恢复"]
            if let custom = extractAfterMarkers(compact, markers: ["唤醒词改成", "唤醒词改为", "唤醒词设为", "唤醒词换成"]) {
                let words = custom
                    .split(whereSeparator: { $0 == "、" || $0 == "，" || $0 == "," || $0 == "和" })
                    .map { cleanQuotes(String($0)) }
                    .filter { !$0.isEmpty && $0.count <= 16 }
                if !words.isEmpty {
                    return AssistantConfigPayload(action: .setPolicy, wakeWordEnabled: true, wakeWords: Array(words.prefix(6)))
                }
            }
            if disableMarkers.contains(where: compact.contains) {
                return AssistantConfigPayload(action: .setPolicy, wakeWordEnabled: false)
            }
            if enableMarkers.contains(where: compact.contains) {
                return AssistantConfigPayload(action: .setPolicy, wakeWordEnabled: true)
            }
        }

        // 3. Data policy / running mode switches
        let modeIntentMarkers = ["切", "改", "换", "设", "用", "开", "进入", "模式", "局域网"]
        if modeIntentMarkers.contains(where: compact.contains) {
            if compact.contains("允许局域网") || compact.contains("开启局域网") {
                return AssistantConfigPayload(action: .setPolicy, allowLAN: true)
            }
            if compact.contains("关闭局域网") || compact.contains("禁止局域网") || compact.contains("仅本机回环") {
                return AssistantConfigPayload(action: .setPolicy, allowLAN: false)
            }
            if (compact.contains("纯本地") || compact.contains("仅本地") || compact.contains("离线模式") || compact.contains("本地模式"))
                && !compact.contains("不要") && !compact.contains("别切") {
                return AssistantConfigPayload(action: .setPolicy, dataPolicy: DataPolicy.local.rawValue)
            }
            if (compact.contains("混合模式") || compact.contains("切到混合") || compact.contains("换成混合") || compact.contains("改为混合"))
                && !compact.contains("不要") && !compact.contains("别切") {
                return AssistantConfigPayload(action: .setPolicy, dataPolicy: DataPolicy.hybrid.rawValue)
            }
            if (compact.contains("实时语音模式") || compact.contains("切到实时") || compact.contains("换成实时") || compact.contains("改为实时") || compact.contains("原生实时"))
                && !compact.contains("不要") && !compact.contains("别切") {
                return AssistantConfigPayload(action: .setPolicy, dataPolicy: DataPolicy.realtime.rawValue)
            }
        }

        // 4. Execution confirmation mode
        if compact.contains("确认") || compact.contains("直接执行") || compact.contains("自主执行") {
            if compact.contains("免确认") || compact.contains("直接执行") || compact.contains("自主执行") {
                if !compact.contains("不要") && !compact.contains("别") {
                    return AssistantConfigPayload(action: .setPolicy, confirmationMode: ExecutionConfirmationMode.autonomous.rawValue)
                }
            }
            if compact.contains("仅高风险") || compact.contains("高风险确认") || compact.contains("仅批量") {
                return AssistantConfigPayload(action: .setPolicy, confirmationMode: ExecutionConfirmationMode.highRiskOnly.rawValue)
            }
            if compact.contains("严格确认") || compact.contains("严格模式") || compact.contains("全部确认") || compact.contains("每次都确认") {
                return AssistantConfigPayload(action: .setPolicy, confirmationMode: ExecutionConfirmationMode.strict.rawValue)
            }
        }

        // 5. Voice preset / local TTS
        let voiceMarkers = ["音色", "声音", "语音", "播报", "朗读", "晓晓", "云希", "女声", "男声", "cosyvoice", "qwen3"]
        if voiceMarkers.contains(where: { compact.lowercased().contains($0) }) {
            if compact.contains("关闭本机朗读") || compact.contains("关掉本机朗读") || compact.contains("关闭朗读") || compact.contains("静音播报") {
                return AssistantConfigPayload(action: .setVoice, ttsEnabled: false)
            }
            if compact.contains("开启本机朗读") || compact.contains("打开本机朗读") || compact.contains("开启朗读") {
                return AssistantConfigPayload(action: .setVoice, ttsEnabled: true)
            }
            if let preset = AssistantConfigPayload.parseVoicePreset(compact) {
                return AssistantConfigPayload(action: .setVoice, voicePreset: preset.id)
            }
        }

        // 6. Persona (user title / assistant name / style)
        var userTitle: String?
        var assistantName: String?
        var style: PersonaStyle?
        if let rawTitle = extractAfterMarkers(compact, markers: ["以后叫我", "称呼改为", "称呼改成", "把我叫作", "叫我"]) {
            let cut = rawTitle.components(separatedBy: CharacterSet(charactersIn: "，,并且然后说话")).first ?? rawTitle
            let clean = cleanQuotes(cut)
            if !clean.isEmpty && clean.count <= AssistantPersona.maxUserTitleLength && !["什么", "啥", "谁"].contains(clean) {
                userTitle = clean
            }
        }
        if let rawName = extractAfterMarkers(compact, markers: ["助手名字改为", "助手名字改成", "你以后叫", "改名叫", "给你改名叫"]) {
            let cut = rawName.components(separatedBy: CharacterSet(charactersIn: "，,并且然后")).first ?? rawName
            let clean = cleanQuotes(cut)
            if !clean.isEmpty && clean.count <= AssistantPersona.maxNameLength {
                assistantName = clean
            }
        }
        if compact.contains("管家") || compact.contains("礼貌") {
            style = .butler
        } else if compact.contains("简洁") || compact.contains("干练") || compact.contains("极简") || compact.contains("简短") {
            style = .concise
        } else if compact.contains("温暖") || compact.contains("亲切") || compact.contains("家人") || compact.contains("温柔") {
            style = .warmFamily
        }
        if userTitle != nil || assistantName != nil || style != nil {
            return AssistantConfigPayload(
                action: .setPersona,
                userTitle: userTitle,
                assistantName: assistantName,
                style: style?.rawValue
            )
        }

        // 6.5. Camera privacy-zone toggle ("把客厅摄像头设为隐私区" / "取消客厅摄像头隐私区")
        if compact.contains("隐私区") && (compact.contains("摄像头") || compact.contains("摄像机")) {
            let disablePrivacy = compact.contains("取消") || compact.contains("关闭") || compact.contains("移除") || compact.contains("不是")
            var target = compact
            for prefix in ["请把", "帮我把", "把", "取消", "关闭", "设置", "设为"] where target.hasPrefix(prefix) {
                target = String(target.dropFirst(prefix.count))
            }
            for cut in ["设为隐私区", "设置为隐私区", "改成隐私区", "改为隐私区", "的隐私区", "隐私区"] {
                if let range = target.range(of: cut) {
                    target = String(target[..<range.lowerBound])
                    break
                }
            }
            let cleanCam = cleanQuotes(target)
            if !cleanCam.isEmpty {
                return AssistantConfigPayload(
                    action: .manageCamera,
                    cameraName: cleanCam,
                    privacyZone: !disablePrivacy
                )
            }
        }

        // 6.6. Default announcement speaker ("默认播报音箱设为客厅音箱" / "把客厅音箱设为默认播报音箱")
        if compact.contains("播报音箱") || compact.contains("默认音箱") || compact.contains("广播音箱") {
            if let after = extractAfterMarkers(compact, markers: [
                "默认播报音箱设为", "默认播报音箱改为", "默认播报音箱改成", "默认播报音箱换成",
                "播报音箱设为", "播报音箱改为", "播报音箱改成", "播报音箱换成",
                "默认音箱设为", "默认音箱改为", "默认音箱改成", "默认音箱换成"
            ]) {
                let cleanSpeaker = cleanQuotes(after)
                if !cleanSpeaker.isEmpty && cleanSpeaker.count <= 32 {
                    return AssistantConfigPayload(action: .setAnnouncementSpeaker, speakerName: cleanSpeaker)
                }
            }
            if compact.hasPrefix("把"),
               let range = compact.range(of: "设为默认") ?? compact.range(of: "改为默认") ?? compact.range(of: "设为播报") {
                let rawSpeaker = String(compact[compact.index(after: compact.startIndex)..<range.lowerBound])
                let cleanSpeaker = cleanQuotes(rawSpeaker)
                if !cleanSpeaker.isEmpty && cleanSpeaker.count <= 32 {
                    return AssistantConfigPayload(action: .setAnnouncementSpeaker, speakerName: cleanSpeaker)
                }
            }
        }

        // 7. Room alias binding ("把XX归到YY灯" / "把XX算作YY灯" / "把XX移出YY灯")
        if compact.hasPrefix("把"),
           let (device, room, isRemove) = parseRoomAliasSentence(compact) {
            return AssistantConfigPayload(
                action: .bindRoomAlias,
                room: room,
                deviceName: device,
                aliasMode: isRemove ? "remove" : "add"
            )
        }

        return nil
    }

    private static func extractAfterMarkers(_ text: String, markers: [String]) -> String? {
        for marker in markers {
            if let range = text.range(of: marker) {
                let tail = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { return tail }
            }
        }
        return nil
    }

    private static func cleanQuotes(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "「」『』“”\"'‘’：: "))
    }

    private static func parseRoomAliasSentence(_ compact: String) -> (device: String, room: String, isRemove: Bool)? {
        let body = String(compact.dropFirst()) // drop leading "把"
        let addSplits = ["也算作", "算作", "归到", "归入", "加到", "加入"]
        for sep in addSplits {
            if let range = body.range(of: sep) {
                let dev = cleanQuotes(String(body[..<range.lowerBound]))
                var room = cleanQuotes(String(body[range.upperBound...]))
                for tail in ["里", "里面", "中"] where room.hasSuffix(tail) && room.count > tail.count {
                    room.removeLast(tail.count)
                }
                if !dev.isEmpty && !room.isEmpty {
                    return (dev, room, false)
                }
            }
        }
        let removeSplits = ["移出", "移除出", "从"]
        for sep in removeSplits where sep != "从" {
            if let range = body.range(of: sep) {
                let dev = cleanQuotes(String(body[..<range.lowerBound]))
                var room = cleanQuotes(String(body[range.upperBound...]))
                for tail in ["里", "里面", "中"] where room.hasSuffix(tail) && room.count > tail.count {
                    room.removeLast(tail.count)
                }
                if !dev.isEmpty && !room.isEmpty {
                    return (dev, room, true)
                }
            }
        }
        return nil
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
    public static let defaultDelayMs: Int = 500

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

    /// 4 core ultra-short ack phrases (one per category) eligible for background serial pre-synthesis
    /// into `LocalTTSAudioCache` so live LLM turns never compete for MPS GPU with Ollama.
    public static let corePrewarmPhrases: [String] = [
        "嗯，我想一下。",
        "好，我帮你看一下。",
        "好，马上帮你弄。",
        "好，我来帮你处理一下。"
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
            case .homeStatusQuery, .inspectRequest: return .homeStatus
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

    /// Picks a cached ack phrase for `category` (preferring non-repeating phrases in the same category,
    /// then any cached core phrase). Returns `nil` when nothing is cached so callers skip issuing a new
    /// TTS HTTP request while Ollama is occupying GPU memory.
    public func nextCachedPhrase(for category: AckIntentCategory, isCached: (String) -> Bool) -> String? {
        let categoryPool = (Self.phrasesByCategory[category] ?? Self.phrasesByCategory[.general]!).filter(isCached)
        let pool = categoryPool.isEmpty ? Self.corePrewarmPhrases.filter(isCached) : categoryPool
        guard !pool.isEmpty else { return nil }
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
