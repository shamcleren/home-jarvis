import Foundation

/// Configurable tone presets for the unified Chinese household assistant persona.
public enum PersonaStyle: String, CaseIterable, Codable, Sendable {
    case warmFamily
    case butler
    case concise

    public var label: String {
        switch self {
        case .warmFamily: "温暖家人（默认）"
        case .butler: "礼貌管家"
        case .concise: "干练极简"
        }
    }

    public var summary: String {
        switch self {
        case .warmFamily: "自然亲切，像住在家里的贴心家人，说话轻松接地气。"
        case .butler: "温和周到、礼貌得体，照顾全家日常起居与细节。"
        case .concise: "利落直接、不绕弯子，只给关键结论和动作反馈。"
        }
    }

    public var promptGuidance: String {
        switch self {
        case .warmFamily:
            "语气像住在家里的贴心家人，温暖自然、口语接地气，不生硬、不说套话。"
        case .butler:
            "语气像经验丰富的家庭管家，温和礼貌、细致稳重，称呼得体但不浮夸。"
        case .concise:
            "语气干练利落，直奔主题，省略客套与过渡词，只说重点。"
        }
    }

    public func sampleReply(assistantName: String, userTitle: String) -> String {
        let target = userTitle.isEmpty ? "" : "\(userTitle)，"
        switch self {
        case .warmFamily:
            return "\(target)客厅灯已经调暗到 20% 啦，我是 \(assistantName)，安心看电影吧。"
        case .butler:
            return "\(target)客厅灯已为您调至 20% 亮度，我是 \(assistantName)，祝您观影愉快。"
        case .concise:
            return "\(target)客厅灯已调到 20%，我是 \(assistantName)。"
        }
    }
}

/// Unified, UserDefaults-persisted Chinese assistant persona shared across
/// Local Compatible, Cloud, and OpenAI Realtime models.
/// Zero Keychain access; byte-stable prompt formatting for local LLM KV-cache reuse.
public struct AssistantPersona: Codable, Equatable, Sendable {
    public static let preferenceKey = "jarvis.assistant.persona"
    public static let defaultAssistantName = "Jarvis"
    public static let maxNameLength = 24
    public static let maxUserTitleLength = 24
    public static let maxCustomTraitLength = 80

    public var style: PersonaStyle
    public var assistantName: String
    public var userTitle: String
    public var customTrait: String

    public static let `default` = AssistantPersona()

    public init(
        style: PersonaStyle = .warmFamily,
        assistantName: String = AssistantPersona.defaultAssistantName,
        userTitle: String = "",
        customTrait: String = ""
    ) {
        self.style = style
        self.assistantName = Self.cleanText(assistantName, maxLength: Self.maxNameLength, fallback: Self.defaultAssistantName)
        self.userTitle = Self.cleanText(userTitle, maxLength: Self.maxUserTitleLength, fallback: "")
        self.customTrait = Self.cleanText(customTrait, maxLength: Self.maxCustomTraitLength, fallback: "")
    }

    public var effectiveAssistantName: String {
        let cleaned = Self.cleanText(assistantName, maxLength: Self.maxNameLength, fallback: Self.defaultAssistantName)
        return cleaned.isEmpty ? Self.defaultAssistantName : cleaned
    }

    public var effectiveUserTitle: String {
        Self.cleanText(userTitle, maxLength: Self.maxUserTitleLength, fallback: "")
    }

    public var effectiveCustomTrait: String {
        Self.cleanText(customTrait, maxLength: Self.maxCustomTraitLength, fallback: "")
    }

    public func normalized() -> AssistantPersona {
        AssistantPersona(
            style: style,
            assistantName: effectiveAssistantName,
            userTitle: effectiveUserTitle,
            customTrait: effectiveCustomTrait
        )
    }

    /// Deterministic, byte-stable system prompt prefix shared by Compatible, Cloud, and Realtime models.
    public func systemPrefix() -> String {
        let name = effectiveAssistantName
        let title = effectiveUserTitle
        let trait = effectiveCustomTrait

        var lines = [
            "你是住在家里的中文家庭助手 \(name)。",
            style.promptGuidance
        ]
        if !title.isEmpty {
            lines.append("日常自然地称呼用户为「\(title)」，无需每句硬塞称呼。")
        }
        if !trait.isEmpty {
            lines.append("性格补充：\(trait)。")
        }
        lines.append("表达规范：始终用自然家常的中文口语回复，默认 1 句简短说完（≤25字）；绝不念 Markdown、JSON、代码符号或设备技术编号，也不说工程腔套话。")
        return lines.joined(separator: "\n")
    }

    /// One-sentence spoken preview shown in the Mac Settings UI.
    public func previewLine() -> String {
        style.sampleReply(assistantName: effectiveAssistantName, userTitle: effectiveUserTitle)
    }

    public static func load(from defaults: UserDefaults = .standard) -> AssistantPersona {
        guard let data = defaults.data(forKey: preferenceKey),
              let decoded = try? JSONDecoder().decode(AssistantPersona.self, from: data) else {
            return .default
        }
        return decoded.normalized()
    }

    public func save(to defaults: UserDefaults = .standard) {
        let clean = normalized()
        if let data = try? JSONEncoder().encode(clean) {
            defaults.set(data, forKey: Self.preferenceKey)
        }
    }

    private static func cleanText(_ raw: String, maxLength: Int, fallback: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let collapsed = String(String.UnicodeScalarView(filteredScalars))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return fallback }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength))
    }
}

public typealias PersonaSettings = AssistantPersona
