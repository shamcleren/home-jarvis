import Foundation

/// Ultra-conservative deterministic fast path for compatible-mode local voice turns.
///
/// Only handles two strictly safe, single-intent classes without touching the 7B LLM:
/// 1. Read-only home status queries whose mentioned fixtures all exactly match bound read-only devices.
/// 2. Unambiguous low-risk local media playback and system-volume commands.
///
/// Any quoted/reported speech, conditional/negated/compound phrasing, write verb, or unbound device
/// returns `nil` and seamlessly falls back to `CompatibleBrain`.
public enum CompatibleFastPath {
    public enum Match: Equatable, Sendable {
        case homeStatus([ToolCall])
        case media(ToolCall)
    }

    private static let maxHomeTargets = 6

    private static let quoteOrHypotheticalMarkers = [
        "他说", "她说", "刚才说", "刚说", "说",
        "如果", "假如", "要是", "万一",
        "帮我记住", "记住", "记得", "记录", "忘掉", "忘记", "别记", "提醒",
        "发送", "发给", "告诉", "翻译", "搜索", "搜一下", "复制", "输入", "打字", "写",
        "「", "」", "“", "”", "\"", "‘", "’", "『", "』"
    ]

    private static let writeOrControlMarkers = [
        "打开", "开启", "点亮", "关闭", "关掉", "关上", "熄灭",
        "调暗", "调亮", "亮度", "切换", "设置",
        "帮我开", "帮我关", "给我开", "给我关", "替我开", "替我关",
        "开一下", "关一下", "开灯", "关灯",
        "把", "将", "模式", "场景"
    ]

    private static let negationOrCompoundMarkers = [
        "别", "不要", "不用", "不必", "不想", "不能",
        "算了", "但是", "但", "不过", "然后", "接着", "再", "顺便", "同时", "并且", "就"
    ]

    private static let homeVocabulary = [
        "灯", "开关", "房间", "卧室", "主卧", "客厅", "厨房", "过道", "衣帽间", "小房间", "家电", "米家"
    ]

    private static let politePrefixes = ["请", "麻烦", "帮我", "给我"]

    private static let queryPrefixes = ["查询一下", "查一下", "查询", "查查", "看一下", "看看"]

    private static let statusSuffixes = [
        "开着没有", "亮着没有", "关着没有",
        "是什么状态", "状态怎么样",
        "开着吗", "亮着吗", "关着吗",
        "开着没", "亮着没", "关着没",
        "开了吗", "关了吗", "亮了吗",
        "开没开", "关没关", "亮没亮",
        "在线吗", "的状态", "状态"
    ]

    private static let preSuffixModifiers = ["是不是", "现在", "目前", "是否", "还"]

    private static let mediaTable: [String: ToolCall] = [
        "暂停": ToolCall(.pause),
        "暂停一下": ToolCall(.pause),
        "停一下": ToolCall(.pause),
        "先暂停": ToolCall(.pause),
        "暂停电影": ToolCall(.pause),
        "暂停视频": ToolCall(.pause),
        "暂停播放": ToolCall(.pause),
        "暂停音乐": ToolCall(.pause),
        "继续播放": ToolCall(.play),
        "恢复播放": ToolCall(.play),
        "播放": ToolCall(.play),
        "继续看": ToolCall(.play),
        "下一首": ToolCall(.nextTrack),
        "下一曲": ToolCall(.nextTrack),
        "下一集": ToolCall(.nextTrack),
        "上一首": ToolCall(.previousTrack),
        "上一曲": ToolCall(.previousTrack),
        "上一集": ToolCall(.previousTrack),
        "调大音量": ToolCall(.adjustSystemVolume, value: 10),
        "音量调大": ToolCall(.adjustSystemVolume, value: 10),
        "声音调大": ToolCall(.adjustSystemVolume, value: 10),
        "调高音量": ToolCall(.adjustSystemVolume, value: 10),
        "音量调高": ToolCall(.adjustSystemVolume, value: 10),
        "加大音量": ToolCall(.adjustSystemVolume, value: 10),
        "大声一点": ToolCall(.adjustSystemVolume, value: 10),
        "大声点": ToolCall(.adjustSystemVolume, value: 10),
        "声音大一点": ToolCall(.adjustSystemVolume, value: 10),
        "音量大一点": ToolCall(.adjustSystemVolume, value: 10),
        "调小音量": ToolCall(.adjustSystemVolume, value: -10),
        "音量调小": ToolCall(.adjustSystemVolume, value: -10),
        "声音调小": ToolCall(.adjustSystemVolume, value: -10),
        "调低音量": ToolCall(.adjustSystemVolume, value: -10),
        "音量调低": ToolCall(.adjustSystemVolume, value: -10),
        "减小音量": ToolCall(.adjustSystemVolume, value: -10),
        "小声一点": ToolCall(.adjustSystemVolume, value: -10),
        "小声点": ToolCall(.adjustSystemVolume, value: -10),
        "声音小一点": ToolCall(.adjustSystemVolume, value: -10),
        "音量小一点": ToolCall(.adjustSystemVolume, value: -10),
        "静音": ToolCall(.muteSystem),
        "设为静音": ToolCall(.muteSystem),
        "静音一下": ToolCall(.muteSystem),
        "取消静音": ToolCall(.unmuteSystem),
        "解除静音": ToolCall(.unmuteSystem)
    ]

    public static func match(
        _ sentence: String,
        targets: HomeTargets,
        bindings: [HomeBinding]
    ) -> Match? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }

        // Global hard safety gate on both raw utterance and normalized target text.
        guard passesSafetyGate(trimmed), passesSafetyGate(targets.current) else {
            return nil
        }

        // 1. Unambiguous low-risk local media/volume control (never contains home words/devices).
        if let mediaCall = matchMedia(trimmed, bindings: bindings) {
            return .media(mediaCall)
        }

        // 2. Single-intent read-only home status query with 100% exact bound device match.
        let readOnlyBindings = bindings.filter { !$0.isScene && $0.phoneName == nil }
        if !readOnlyBindings.isEmpty,
           let statusCalls = matchHomeStatus(targets.current, targets: targets, readOnlyBindings: readOnlyBindings) {
            return .homeStatus(statusCalls)
        }

        return nil
    }

    private static func passesSafetyGate(_ text: String) -> Bool {
        if quoteOrHypotheticalMarkers.contains(where: text.contains) { return false }
        if writeOrControlMarkers.contains(where: text.contains) { return false }
        if negationOrCompoundMarkers.contains(where: text.contains) { return false }
        // Reject any "取消" other than exact "取消静音"
        if text.contains("取消") && !text.contains("取消静音") { return false }
        return true
    }

    private static func matchMedia(_ raw: String, bindings: [HomeBinding]) -> ToolCall? {
        guard !raw.contains("?"), !raw.contains("？"),
              !raw.contains("，"), !raw.contains(","),
              !raw.contains("；"), !raw.contains(";") else {
            return nil
        }
        guard !homeVocabulary.contains(where: raw.contains),
              !bindings.contains(where: { !$0.name.isEmpty && raw.contains($0.name) }) else {
            return nil
        }
        if let command = Command.parse(raw) {
            return command.call
        }
        var compact = raw.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        guard !compact.isEmpty else { return nil }
        if let direct = mediaTable[compact] {
            return direct
        }
        for prefix in politePrefixes where compact.hasPrefix(prefix) {
            compact.removeFirst(prefix.count)
            break
        }
        return mediaTable[compact]
    }

    private static func matchHomeStatus(
        _ normalized: String,
        targets: HomeTargets,
        readOnlyBindings: [HomeBinding]
    ) -> [ToolCall]? {
        var compact = normalized.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "？?。.!！"))
        guard !compact.isEmpty else { return nil }
        // Reject multi-clause utterances with internal clause punctuation.
        guard !compact.contains(where: { "，,；;。.!！?？".contains($0) }) else { return nil }

        // Strip optional polite prefix once.
        for prefix in politePrefixes where compact.hasPrefix(prefix) {
            compact.removeFirst(prefix.count)
            break
        }

        // Strip optional explicit query prefix.
        var hadQueryPrefix = false
        for prefix in queryPrefixes where compact.hasPrefix(prefix) {
            compact.removeFirst(prefix.count)
            hadQueryPrefix = true
            break
        }

        // Strip explicit read-only status suffix.
        var hadStatusSuffix = false
        for suffix in statusSuffixes where compact.hasSuffix(suffix) {
            compact.removeLast(suffix.count)
            hadStatusSuffix = true
            break
        }

        // Must be clearly framed as a status query (not a bare device name).
        guard hadStatusSuffix || hadQueryPrefix else { return nil }

        // Strip optional pre-suffix modifiers like "现在", "目前", "还", "是不是", "是否".
        var stripped = true
        while stripped {
            stripped = false
            for modifier in preSuffixModifiers where compact.hasSuffix(modifier) {
                compact.removeLast(modifier.count)
                stripped = true
                break
            }
        }
        if compact.hasSuffix("的") {
            compact.removeLast()
        }
        guard !compact.isEmpty else { return nil }

        // Build exact unambiguous lookup table from displayName and physical binding name.
        var lookup = [String: HomeBinding]()
        var ambiguous = Set<String>()
        func register(_ key: String, device: HomeBinding) {
            let cleanKey = key.filter { !$0.isWhitespace }
            guard !cleanKey.isEmpty else { return }
            if let existing = lookup[cleanKey], existing.entity != device.entity {
                ambiguous.insert(cleanKey)
                lookup.removeValue(forKey: cleanKey)
            } else if !ambiguous.contains(cleanKey) {
                lookup[cleanKey] = device
            }
        }
        for device in readOnlyBindings {
            register(device.name, device: device)
            let display = targets.displayName(device)
            if display != device.name {
                register(display, device: device)
            }
        }

        // Split coordinated subjects like "客厅和厨房灯" or "客厅灯、厨房灯".
        let rawParts = splitCoordinatedParts(compact)
        guard (1...maxHomeTargets).contains(rawParts.count) else { return nil }

        let sharedLightSuffix: Bool = {
            guard rawParts.count > 1, let last = rawParts.last else { return false }
            let cleanLast = normalizeFixturePhrase(last)
            return cleanLast.hasSuffix("灯") && cleanLast.count > 1
        }()

        var matched = [HomeBinding]()
        var seenEntities = Set<String>()
        for part in rawParts {
            guard !part.isEmpty else { return nil }
            let normalizedPart = normalizeFixturePhrase(part)
            let device: HomeBinding?
            if let exact = lookup[normalizedPart] {
                device = exact
            } else if sharedLightSuffix && !normalizedPart.hasSuffix("灯"),
                      let expanded = lookup[normalizedPart + "灯"] {
                device = expanded
            } else {
                device = nil
            }
            guard let resolved = device, seenEntities.insert(resolved.entity).inserted else {
                return nil
            }
            matched.append(resolved)
        }

        return matched.map { ToolCall(.homeStatus, text: $0.name) }
    }

    private static func splitCoordinatedParts(_ subject: String) -> [String] {
        // Replace multi-char coordinator first, then single-char coordinators.
        let tokenized = subject
            .replacingOccurrences(of: "以及", with: "\u{001F}")
            .replacingOccurrences(of: "和", with: "\u{001F}")
            .replacingOccurrences(of: "跟", with: "\u{001F}")
            .replacingOccurrences(of: "与", with: "\u{001F}")
            .replacingOccurrences(of: "、", with: "\u{001F}")
        return tokenized.split(separator: "\u{001F}", omittingEmptySubsequences: false).map(String.init)
    }

    private static func normalizeFixturePhrase(_ raw: String) -> String {
        var s = raw
        if s.hasSuffix("里面的灯") {
            s = String(s.dropLast("里面的灯".count)) + "灯"
        } else if s.hasSuffix("里的灯") {
            s = String(s.dropLast("里的灯".count)) + "灯"
        } else if s.hasSuffix("的灯") {
            s = String(s.dropLast("的灯".count)) + "灯"
        }
        return s
    }
}
