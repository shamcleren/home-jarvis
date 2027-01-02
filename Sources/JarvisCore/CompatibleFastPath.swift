import Foundation

/// Shared deterministic normalizer for Mandarin spoken disfluencies and high-frequency Whisper ASR homophones.
///
/// Used ONLY for intent detection and target resolution; original transcripts are preserved verbatim for audit logs.
public enum SpokenChineseNormalizer {
    private static let literalProtectionMarkers = [
        "他说", "她说", "刚才说", "刚说", "转述", "引用", "翻译",
        "「", "」", "“", "”", "\""
    ]

    private static let stutterReplacements: [(String, String)] = [
        ("帮我把我把", "帮我把"),
        ("给我把我把", "给我把"),
        ("替我把我把", "替我把"),
        ("你把我把", "你把"),
        ("把我把", "把"),
        ("把你把", "把"),
        ("把把", "把"),
        ("将将", "将"),
        ("帮我帮我", "帮我"),
        ("给我给我", "给我"),
        ("替我替我", "替我"),
        ("请你请你", "请你")
    ]

    private static let homophoneReplacements: [(String, String)] = [
        ("流染器", "浏览器"),
        ("留览器", "浏览器"),
        ("刘览器", "浏览器"),
        ("流览器", "浏览器"),
        ("柳览器", "浏览器"),
        ("溜览器", "浏览器"),
        ("确定宽了吗", "确定关了吗"),
        ("确定宽了没", "确定关了没"),
        ("确定宽着吗", "确定关着吗"),
        ("确认宽了吗", "确认关了吗"),
        ("确认宽了没", "确认关了没"),
        ("默认音响", "默认音箱"),
        ("音响博宝", "音箱播报"),
        ("音箱博宝", "音箱播报"),
        ("博宝开饭", "播报开饭")
    ]

    private static let regexRules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // Spoken filler "把那个<fixture>关了" / "把这个<fixture>打开" -> "把<fixture>关了"
            (#"把(?:那个|这个|那盏|这盏)(?=[^，,。？！?!]{1,16}(?:灯|开关|关|开|调))"#, "把"),
            // Whisper homophone "灯头关掉/灯偷关了/灯兜关" -> "灯都关掉/灯都关了/灯都关"
            // Note: "床头灯/台灯/门头灯" has "头灯" (NOT "灯头"), so it is never altered.
            (#"灯[头偷兜](?=(?:全|全部|一起|一块|一并|一下|都)?(?:关|开|熄|灭|亮|调))"#, "灯都"),
            // Whisper homophone "宽了(吗/没)" / "宽掉" in explicit lighting/room context (never alters "宽带/宽度/宽敞").
            (#"((?:灯|开关|卧室|主卧|客厅|厨房|房间|全屋)[^，,。？！?!]{0,4})宽了(吗|没)"#, "$1关了$2"),
            (#"((?:灯|开关|卧室|主卧|客厅|厨房|房间|全屋)[^，,。？！?!]{0,4})宽(掉|上)"#, "$1关$2"),
            // Whisper homophone "关调" -> "关掉" in explicit lighting/room context.
            (#"((?:灯|开关|卧室|主卧|客厅|厨房|房间|全屋)[^，,。？！?!]{0,6})关调"#, "$1关掉"),
            // Whisper homophone "查几上/查几那/茶机上" -> "茶几上/茶几那" (never alters "查几个"/"查几天").
            (#"(?:查几|茶机|擦几)(?=[上里边旁那这])"#, "茶几"),
            // Whisper homophone "博宝/波报/播包" in speaker announcement context -> "播报".
            (#"((?:音箱|音响|喇叭|全屋|默认)[^，,。？！?!]{0,4})(?:博宝|波报|播包)"#, "$1播报"),
            // Realtime/Whisper ASR homophones "Bank Mini" / "麦克米尼" paired with Mac power/system intents -> "Mac mini".
            (#"(?i)(?:bank\s*mini|back\s*mini|mack\s*mini|mac\s*mimi|麦克米尼|麦米尼|迈克米尼|马克米尼|麦\s*mini|麦克\s*mini)(?=[^，,。？！?!]{0,8}(?:关机|关掉|重启|重新启动|睡眠|休眠|状态|内存|磁盘|硬盘))"#, "Mac mini"),
            (#"(?i)((?:关机|重启|重新启动|睡眠|休眠)[^，,。？！?!]{0,4})(?:bank\s*mini|back\s*mini|mack\s*mini|mac\s*mimi|麦克米尼|麦米尼|迈克米尼|马克米尼|麦\s*mini|麦克\s*mini)"#, "$1Mac mini")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if literalProtectionMarkers.contains(where: trimmed.contains) {
            return trimmed
        }

        var text = trimmed
        for (source, target) in stutterReplacements where text.contains(source) {
            text = text.replacingOccurrences(of: source, with: target)
        }
        for (source, target) in homophoneReplacements where text.contains(source) {
            text = text.replacingOccurrences(of: source, with: target)
        }
        for (regex, template) in regexRules {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
        }
        return text
    }
}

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

    public enum DeterministicHomeControl: Equatable, Sendable {
        case control([ToolCall])
        case unbound(deviceName: String, action: Tool)
    }

    private static let maxHomeTargets = HomeHub.maxBatchQueryTargets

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

    private static let mediaForbiddenControlMarkers = [
        "打开", "开启", "点亮", "关闭", "关掉", "关上", "熄灭",
        "调暗", "调亮", "亮度", "切换", "设置",
        "帮我开", "帮我关", "给我开", "给我关", "替我开", "替我关",
        "开一下", "关一下", "开灯", "关灯", "模式", "场景"
    ]

    private static let negationOrCompoundMarkers = [
        "别", "不要", "不用", "不必", "不想", "不能",
        "算了", "但是", "但", "不过", "然后", "接着", "再", "顺便", "同时", "并且", "就"
    ]

    private static let mediaNegationOrCompoundMarkers = [
        "别", "不要", "不用", "不必", "不想", "不能", "不暂停", "不播放", "不静音",
        "算了", "但是", "但", "不过", "然后", "接着", "顺便", "同时", "并且", "还有", "以及"
    ]

    private static let homeVocabulary = [
        "灯", "开关", "房间", "卧室", "主卧", "客厅", "厨房", "过道", "衣帽间", "小房间", "家电", "米家",
        "空调", "暖气", "窗帘", "卷帘", "风扇", "净化器", "温度", "湿度", "门锁", "安防"
    ]

    private static let politePrefixes = ["请你", "请", "麻烦你", "麻烦", "帮我", "给我", "你帮我", "你给我", "你"]

    private static let queryPrefixes = ["查询一下", "查一下", "查询", "查查", "看一下", "看看"]

    private static let statusSuffixes = [
        "开着没有", "亮着没有", "关着没有",
        "是什么状态", "状态怎么样", "是什么情况", "什么情况",
        "开着吗", "亮着吗", "关着吗",
        "开着没", "亮着没", "关着没",
        "开了吗", "关了吗", "亮了吗",
        "开没开", "关没关", "亮没亮",
        "是多少度", "是多少", "多少度", "几度", "多少",
        "在线吗", "的状态", "状态"
    ]

    private static let preSuffixModifiers = ["是不是", "现在", "目前", "是否", "全部", "全", "还", "都"]

    private static let strictPreLLMRetractionMarkers = [
        "不对", "不是", "改成", "换成", "还是", "或者", "不如", "先别", "别先", "取消", "没有", "没", "的话"
    ]

    private static let strictPreLLMQuestionMarkers = [
        "吗", "呢", "嘛", "么", "？", "?", "有没有", "是不是", "开没开", "关没关", "亮没亮", "什么", "怎么", "为什么", "哪些", "哪几", "哪"
    ]

    private static let strictPreLLMSecondaryIntentMarkers = [
        "电影", "视频", "音乐", "歌", "播", "看", "搜索", "搜", "查", "提醒", "倒计时", "闹钟", "天气", "屏幕", "文件", "音量", "声音", "静音", "暂停", "播放"
    ]

    private static let strictPreLLMAppForbiddenMarkers = [
        "电影", "视频", "音乐", "歌", "播", "看", "搜索", "搜", "查", "提醒", "倒计时", "闹钟", "天气", "屏幕", "文件", "音量", "声音", "静音", "暂停", "播放"
    ]

    private static let wholeHomeStatusExactPhrases: Set<String> = [
        "家里现在是什么情况", "家里现在什么情况", "家里是什么情况", "家里什么情况",
        "现在家里是什么情况", "现在家里什么情况", "家里现在怎么样", "家里什么状态",
        "家里现在什么状态", "家里情况怎么样",
        "现在家里的灯是什么情况", "家里的灯现在是什么情况", "家里的灯是什么情况",
        "家里的灯什么情况", "现在家里灯是什么情况", "家里灯是什么情况", "家里灯什么情况",
        "家里的灯现在什么状态", "家里的灯是什么状态", "家里的灯什么状态",
        "现在家里的灯什么状态", "家里的灯怎么样",
        "家里有哪些灯开着", "有哪些灯开着", "哪几盏灯开着", "哪些灯开着",
        "有哪些灯亮着", "哪些灯亮着", "家里还有灯开着吗", "还有灯开着吗",
        "家里有灯开着吗", "有灯开着吗", "家里灯都关了吗", "家里的灯都关了吗",
        "所有灯都关了吗", "所有灯开着吗", "全屋灯什么状态", "全屋灯开着吗",
        "家里的灯开着吗", "家里灯开着吗", "查一下家里的灯", "看看家里的灯",
        "看看家里现在什么情况", "查一下家里现在什么情况"
    ]

    private static let appOpenVerbs = ["打开一下", "打开", "开启", "启动", "切换到", "切到"]
    private static let appOpenForbiddenMarkers = ["搜", "搜索", "找", "看", "播放", "点", "点击", "输入", "发给"]
    private static let appOpenTrailingNoise = ["应用", "软件", "app", "App", "APP", "一下", "下", "吧", "啊", "呀"]

    private static let mediaTable: [String: ToolCall] = [
        "暂停": ToolCall(.pause),
        "暂停一下": ToolCall(.pause),
        "停一下": ToolCall(.pause),
        "先停一下": ToolCall(.pause),
        "先暂停": ToolCall(.pause),
        "先暂停一下": ToolCall(.pause),
        "暂停电影": ToolCall(.pause),
        "暂停视频": ToolCall(.pause),
        "暂停播放": ToolCall(.pause),
        "暂停音乐": ToolCall(.pause),
        "暂停一下电影": ToolCall(.pause),
        "暂停一下视频": ToolCall(.pause),
        "暂停一下音乐": ToolCall(.pause),
        "把电影暂停": ToolCall(.pause),
        "把电影暂停一下": ToolCall(.pause),
        "把电影停一下": ToolCall(.pause),
        "先把电影停一下": ToolCall(.pause),
        "把视频暂停": ToolCall(.pause),
        "把视频暂停一下": ToolCall(.pause),
        "把视频停一下": ToolCall(.pause),
        "先把视频停一下": ToolCall(.pause),
        "先把视频暂停一下": ToolCall(.pause),
        "把音乐暂停": ToolCall(.pause),
        "把音乐停一下": ToolCall(.pause),
        "继续播放": ToolCall(.play),
        "继续播放视频": ToolCall(.play),
        "继续播放电影": ToolCall(.play),
        "继续播放音乐": ToolCall(.play),
        "继续播": ToolCall(.play),
        "继续播视频": ToolCall(.play),
        "继续播电影": ToolCall(.play),
        "恢复播放": ToolCall(.play),
        "恢复播放视频": ToolCall(.play),
        "恢复播放电影": ToolCall(.play),
        "恢复播放音乐": ToolCall(.play),
        "开始播放": ToolCall(.play),
        "播放": ToolCall(.play),
        "继续看": ToolCall(.play),
        "继续看视频": ToolCall(.play),
        "继续看电影": ToolCall(.play),
        "把视频继续播放": ToolCall(.play),
        "把电影继续播放": ToolCall(.play),
        "下一首": ToolCall(.nextTrack),
        "下一曲": ToolCall(.nextTrack),
        "下一集": ToolCall(.nextTrack),
        "换下一首": ToolCall(.nextTrack),
        "换下一集": ToolCall(.nextTrack),
        "上一首": ToolCall(.previousTrack),
        "上一曲": ToolCall(.previousTrack),
        "上一集": ToolCall(.previousTrack),
        "调大音量": ToolCall(.adjustSystemVolume, value: 10),
        "调大一点音量": ToolCall(.adjustSystemVolume, value: 10),
        "音量调大": ToolCall(.adjustSystemVolume, value: 10),
        "音量调大一点": ToolCall(.adjustSystemVolume, value: 10),
        "音量调大点": ToolCall(.adjustSystemVolume, value: 10),
        "把音量调大": ToolCall(.adjustSystemVolume, value: 10),
        "把音量调大一点": ToolCall(.adjustSystemVolume, value: 10),
        "把声音调大": ToolCall(.adjustSystemVolume, value: 10),
        "把声音调大一点": ToolCall(.adjustSystemVolume, value: 10),
        "声音调大": ToolCall(.adjustSystemVolume, value: 10),
        "声音调大一点": ToolCall(.adjustSystemVolume, value: 10),
        "调高音量": ToolCall(.adjustSystemVolume, value: 10),
        "音量调高": ToolCall(.adjustSystemVolume, value: 10),
        "音量调高一点": ToolCall(.adjustSystemVolume, value: 10),
        "声音调高": ToolCall(.adjustSystemVolume, value: 10),
        "声音调高一点": ToolCall(.adjustSystemVolume, value: 10),
        "加大音量": ToolCall(.adjustSystemVolume, value: 10),
        "大声一点": ToolCall(.adjustSystemVolume, value: 10),
        "大声点": ToolCall(.adjustSystemVolume, value: 10),
        "声音大一点": ToolCall(.adjustSystemVolume, value: 10),
        "声音稍微大一点": ToolCall(.adjustSystemVolume, value: 10),
        "音量大一点": ToolCall(.adjustSystemVolume, value: 10),
        "音量稍微大一点": ToolCall(.adjustSystemVolume, value: 10),
        "音量再大一点": ToolCall(.adjustSystemVolume, value: 10),
        "声音再大一点": ToolCall(.adjustSystemVolume, value: 10),
        "调小音量": ToolCall(.adjustSystemVolume, value: -10),
        "调小一点音量": ToolCall(.adjustSystemVolume, value: -10),
        "音量调小": ToolCall(.adjustSystemVolume, value: -10),
        "音量调小一点": ToolCall(.adjustSystemVolume, value: -10),
        "音量调小点": ToolCall(.adjustSystemVolume, value: -10),
        "把音量调小": ToolCall(.adjustSystemVolume, value: -10),
        "把音量调小一点": ToolCall(.adjustSystemVolume, value: -10),
        "把声音调小": ToolCall(.adjustSystemVolume, value: -10),
        "把声音调小一点": ToolCall(.adjustSystemVolume, value: -10),
        "声音调小": ToolCall(.adjustSystemVolume, value: -10),
        "声音调小一点": ToolCall(.adjustSystemVolume, value: -10),
        "调低音量": ToolCall(.adjustSystemVolume, value: -10),
        "音量调低": ToolCall(.adjustSystemVolume, value: -10),
        "音量调低一点": ToolCall(.adjustSystemVolume, value: -10),
        "声音调低": ToolCall(.adjustSystemVolume, value: -10),
        "声音调低一点": ToolCall(.adjustSystemVolume, value: -10),
        "减小音量": ToolCall(.adjustSystemVolume, value: -10),
        "小声一点": ToolCall(.adjustSystemVolume, value: -10),
        "小声点": ToolCall(.adjustSystemVolume, value: -10),
        "声音小一点": ToolCall(.adjustSystemVolume, value: -10),
        "声音稍微小一点": ToolCall(.adjustSystemVolume, value: -10),
        "音量小一点": ToolCall(.adjustSystemVolume, value: -10),
        "音量稍微小一点": ToolCall(.adjustSystemVolume, value: -10),
        "音量再小一点": ToolCall(.adjustSystemVolume, value: -10),
        "声音再小一点": ToolCall(.adjustSystemVolume, value: -10),
        "静音": ToolCall(.muteSystem),
        "设为静音": ToolCall(.muteSystem),
        "静音一下": ToolCall(.muteSystem),
        "先静音": ToolCall(.muteSystem),
        "把声音静音": ToolCall(.muteSystem),
        "取消静音": ToolCall(.unmuteSystem),
        "解除静音": ToolCall(.unmuteSystem)
    ]

    public static func match(
        _ sentence: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String] = [:],
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) -> Match? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }

        // 1. Unambiguous low-risk local media/volume control (strict media safety gate:
        //    allows natural phrasing like "先把视频停一下" or "暂停电影，我现在看的腾讯视频"
        //    while blocking negations, quotes, hypotheticals, compound actions, and home words/devices).
        if passesMediaSafetyGate(trimmed), passesMediaSafetyGate(targets.current),
           let mediaCall = matchMedia(trimmed, bindings: bindings) {
            return .media(mediaCall)
        }

        // Global hard safety gate for read-only home status queries.
        guard passesSafetyGate(trimmed), passesSafetyGate(targets.current) else {
            return nil
        }

        // 2. Single-intent read-only home status query (whole-home colloquial or exact/room bound device match).
        let readOnlyBindings = bindings.filter { !$0.isScene && $0.phoneName == nil }
        if !readOnlyBindings.isEmpty {
            if let wholeHomeCalls = matchWholeHomeStatus(trimmed, readOnlyBindings: readOnlyBindings) {
                return .homeStatus(wholeHomeCalls)
            }
            if let statusCalls = matchHomeStatus(
                rawSentence: trimmed,
                targets: targets,
                readOnlyBindings: readOnlyBindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            ) {
                return .homeStatus(statusCalls)
            }
        }

        return nil
    }

    private static func matchWholeHomeStatus(
        _ raw: String,
        readOnlyBindings: [HomeBinding]
    ) -> [ToolCall]? {
        var compact = raw.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "？?。.!！"))
        guard !compact.isEmpty else { return nil }
        guard !compact.contains(where: { "，,；;。.!！?？".contains($0) }) else { return nil }
        for prefix in politePrefixes where compact.hasPrefix(prefix) {
            compact.removeFirst(prefix.count)
            break
        }
        guard wholeHomeStatusExactPhrases.contains(compact) else { return nil }
        let selected = Array(readOnlyBindings.prefix(maxHomeTargets))
        guard !selected.isEmpty else { return nil }
        return selected.map { ToolCall(.homeStatus, text: $0.name) }
    }

    /// Ultra-strict Pre-LLM fast-path matcher for unambiguous, single-clause household control
    /// (turn on/off, room multi-light batch, whole-home, exclusion, dim/brighten/set brightness).
    ///
    /// Rejects EVERY negation, cancellation, retraction, quoted/reported speech, conditional,
    /// multi-clause utterance, compound secondary intent, or status question so ambiguous turns
    /// fall through safely to `CompatibleBrain` (or read-only status query).
    public static func matchStrictPreLLMHomeControl(
        _ sentence: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String] = [:],
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) -> DeterministicHomeControl? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        let normalizedSentence = SpokenChineseNormalizer.normalize(trimmed)
        let compactForExactScene = normalizedSentence
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        if bindings.contains(where: { ($0.isScene || $0.phoneName != nil) && $0.name == compactForExactScene }) {
            return nil
        }
        guard !hasMultiClausePunctuation(trimmed), !hasMultiClausePunctuation(normalizedSentence) else {
            return nil
        }
        guard !hasMultiClauseChineseSpaceSplit(trimmed), !hasMultiClauseChineseSpaceSplit(normalizedSentence) else {
            return nil
        }

        for candidateText in [trimmed, normalizedSentence] {
            guard !ExecutionPolicy.isWriteSuppressedByUtterance(candidateText) else { return nil }
            if quoteOrHypotheticalMarkers.contains(where: candidateText.contains) { return nil }
            if negationOrCompoundMarkers.contains(where: candidateText.contains) { return nil }
            if strictPreLLMRetractionMarkers.contains(where: candidateText.contains) { return nil }
            if strictPreLLMQuestionMarkers.contains(where: candidateText.contains) { return nil }
            if strictPreLLMSecondaryIntentMarkers.contains(where: candidateText.contains) { return nil }
            if statusSuffixes.contains(where: { $0 != "的状态" && $0 != "状态" && candidateText.contains($0) }) { return nil }
        }
        if let intent = CompatibleResponseGuard.detectActionIntent(trimmed, bindings: bindings),
           intent == .homeStatusQuery || intent == .inspectRequest {
            return nil
        }

        return parseSingleHomeControlClause(
            normalizedSentence,
            targets: targets,
            bindings: bindings,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        )
    }

    /// Ultra-strict Pre-LLM fast-path matcher for explicit single-clause whitelisted Mac app launch
    /// (e.g. "打开腾讯视频", "打开Safari", "启动Chrome", "打开系统设置").
    public static func matchStrictPreLLMMacOpenApp(_ sentence: String, bindings: [HomeBinding]) -> ToolCall? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        let normalizedSentence = SpokenChineseNormalizer.normalize(trimmed)
        let compactForExactScene = normalizedSentence
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        if bindings.contains(where: { ($0.isScene || $0.phoneName != nil) && $0.name == compactForExactScene }) {
            return nil
        }
        guard !hasMultiClausePunctuation(trimmed), !hasMultiClausePunctuation(normalizedSentence) else {
            return nil
        }
        guard !hasMultiClauseChineseSpaceSplit(trimmed), !hasMultiClauseChineseSpaceSplit(normalizedSentence) else {
            return nil
        }
        for candidateText in [trimmed, normalizedSentence] {
            guard !ExecutionPolicy.isWriteSuppressedByUtterance(candidateText) else { return nil }
            if quoteOrHypotheticalMarkers.contains(where: candidateText.contains) { return nil }
            if negationOrCompoundMarkers.contains(where: candidateText.contains) { return nil }
            if strictPreLLMRetractionMarkers.contains(where: candidateText.contains) { return nil }
            if strictPreLLMQuestionMarkers.contains(where: candidateText.contains) { return nil }
        }
        return parseDeterministicMacOpenApp(normalizedSentence, bindings: bindings)
    }

    private static func hasMultiClausePunctuation(_ raw: String) -> Bool {
        let core = raw.trimmingCharacters(in: CharacterSet(charactersIn: "。.!！ \t\n"))
        guard !core.isEmpty else { return false }
        return core.contains(where: { "，,；;。.!！?？\n".contains($0) })
    }

    /// Detects space-separated multi-clause Mandarin utterances (e.g. "我看你没有打开啊 你把客厅灯关了")
    /// while permitting normal spaces around ASCII numbers/percent/letters (e.g. "卧室灯调到 50%", "打开 Safari").
    private static func hasMultiClauseChineseSpaceSplit(_ raw: String) -> Bool {
        let chars = Array(raw)
        guard chars.count >= 3 else { return false }
        func isCJK(_ ch: Character) -> Bool {
            ch.unicodeScalars.allSatisfy { scalar in
                (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
            }
        }
        var i = 0
        while i < chars.count {
            if chars[i].isWhitespace {
                var left = i - 1
                while left >= 0 && chars[left].isWhitespace { left -= 1 }
                var right = i + 1
                while right < chars.count && chars[right].isWhitespace { right += 1 }
                if left >= 0 && right < chars.count && isCJK(chars[left]) && isCJK(chars[right]) {
                    return true
                }
                i = right
            } else {
                i += 1
            }
        }
        return false
    }

    /// Deterministic fallback parser for explicit whitelisted Mac app launch when a local LLM fails to emit `mac_control`.
    public static func parseDeterministicMacOpenApp(_ raw: String, bindings: [HomeBinding]) -> ToolCall? {
        guard !raw.contains("?"), !raw.contains("？"),
              !raw.contains("，"), !raw.contains(","),
              !raw.contains("；"), !raw.contains(";") else {
            return nil
        }
        if quoteOrHypotheticalMarkers.contains(where: raw.contains) { return nil }
        if negationOrCompoundMarkers.contains(where: raw.contains) { return nil }
        if raw.contains("取消") { return nil }
        if appOpenForbiddenMarkers.contains(where: raw.contains) { return nil }
        if homeVocabulary.contains(where: raw.contains) { return nil }
        if bindings.contains(where: { !$0.name.isEmpty && raw.contains($0.name) }) { return nil }

        var compact = raw.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        guard !compact.isEmpty else { return nil }

        for prefix in politePrefixes where compact.hasPrefix(prefix) {
            compact.removeFirst(prefix.count)
            break
        }
        var matchedVerb = false
        for verb in appOpenVerbs where compact.hasPrefix(verb) {
            compact.removeFirst(verb.count)
            matchedVerb = true
            break
        }
        guard matchedVerb, !compact.isEmpty else { return nil }

        var stripped = true
        while stripped {
            stripped = false
            for suffix in appOpenTrailingNoise where compact.hasSuffix(suffix) {
                compact.removeLast(suffix.count)
                stripped = true
                break
            }
        }
        guard !compact.isEmpty else { return nil }
        guard let app = try? MacAppCatalog.resolve(compact) else { return nil }
        return ToolCall(.macOpenApp, text: app.canonicalName)
    }

    /// Deterministic fallback parser for explicit single-device / room-batch household switch/light control when a local LLM
    /// fails to emit `tool_calls`. Strictly enforces anti-accidental-write safety boundaries (negation, quote,
    /// hypothetical, retraction, compound instructions).
    public static func parseDeterministicHomeControl(
        _ sentence: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String] = [:],
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) -> DeterministicHomeControl? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        let normalizedSentence = SpokenChineseNormalizer.normalize(trimmed)
        // Hard anti-accidental-write gate on BOTH raw and normalized text:
        // never trigger on negations, quotes, hypotheticals, retractions, or questions.
        for candidateText in [trimmed, normalizedSentence] {
            guard !ExecutionPolicy.isWriteSuppressedByUtterance(candidateText) else { return nil }
            if quoteOrHypotheticalMarkers.contains(where: candidateText.contains) { return nil }
            if negationOrCompoundMarkers.contains(where: candidateText.contains) { return nil }
            if candidateText.contains("取消") || candidateText.contains("？") || candidateText.contains("?") { return nil }
            if statusSuffixes.contains(where: { $0 != "的状态" && $0 != "状态" && candidateText.contains($0) }) { return nil }
        }

        // Split on clause separators (punctuation or multi-clause whitespace) and inspect the trailing imperative clause
        // (e.g. "我看你没有打开啊 你把客厅灯关了" -> "你把客厅灯关了"), while preserving single-clause strings like "卧室灯调到 50%".
        let rawClauses = normalizedSentence
            .components(separatedBy: CharacterSet(charactersIn: "，,。！!；;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawClauses.isEmpty else { return nil }

        var candidates = [String]()
        if rawClauses.count == 1 {
            let single = rawClauses[0]
            if hasMultiClauseChineseSpaceSplit(single) {
                let spaceParts = single.split(whereSeparator: \.isWhitespace).map(String.init)
                if let last = spaceParts.last, !last.isEmpty {
                    candidates.append(last)
                }
            }
            candidates.append(single)
        } else {
            candidates.append(rawClauses.last!)
            candidates.append(normalizedSentence)
        }
        for clause in candidates {
            if let parsed = parseSingleHomeControlClause(
                clause,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            ) {
                return parsed
            }
        }
        return nil
    }

    private static func parseSingleHomeControlClause(
        _ clause: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> DeterministicHomeControl? {
        var compact = SpokenChineseNormalizer.normalize(clause)
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！，,；;"))
        guard !compact.isEmpty else { return nil }

        // Strip conversational lead-ins ("那你给我", "你帮我", "请", "麻烦", etc.).
        let leadIns = ["那你帮我", "那你给我", "那帮我", "那给我", "那你", "那", "你帮我", "你给我", "请你", "请", "麻烦你", "麻烦", "帮我", "给我", "替我", "你"]
        var strippedLead = true
        while strippedLead {
            strippedLead = false
            for prefix in leadIns where compact.hasPrefix(prefix) {
                compact.removeFirst(prefix.count)
                strippedLead = true
                break
            }
        }
        // Re-apply stutter cleanup after stripping polite prefixes (e.g. "帮我把我把厨房灯关了" -> "把厨房灯关了").
        compact = SpokenChineseNormalizer.normalize(compact)
        // Strip trailing modal particles.
        let tailParticles = ["一下吧", "一下啊", "一下", "吧", "啊", "呀", "啦", "呗", "好吗", "谢谢"]
        var strippedTail = true
        while strippedTail {
            strippedTail = false
            for suffix in tailParticles where compact.hasSuffix(suffix) && compact.count > suffix.count {
                compact.removeLast(suffix.count)
                strippedTail = true
                break
            }
        }
        guard !compact.isEmpty else { return nil }

        // 0. Domain-specific fast paths: climate temperature / HVAC mode, cover position / stop,
        //    fan speed, and light brightness.
        if let domainSpecific = parseDomainSpecificControlClause(
            compact,
            targets: targets,
            bindings: bindings,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        ) {
            return domainSpecific
        }

        if let brightnessParsed = parseBrightnessClause(
            compact,
            targets: targets,
            bindings: bindings,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        ) {
            return brightnessParsed
        }

        let onVerbs = [
            "全部打开", "全部开启", "全部点亮", "全部拉开", "全部开了", "全部开",
            "全都打开", "全都开启", "全都点亮", "全都拉开", "全都开了", "全都开",
            "全打开", "全开启", "全点亮", "全拉开", "全开了", "全开",
            "都打开", "都开启", "都点亮", "都拉开", "都开了", "都开",
            "打开", "开启", "点亮", "拉开", "拉起", "开一下", "开了", "开"
        ]
        let offVerbs = [
            "全部关闭", "全部关掉", "全部关上", "全部熄灭", "全部拉上", "全部关了", "全部关",
            "全都关闭", "全都关掉", "全都关上", "全都熄灭", "全都拉上", "全都关了", "全都关",
            "全关闭", "全关掉", "全关上", "全熄灭", "全拉上", "全关了", "全关",
            "都关闭", "都关掉", "都关上", "都熄灭", "都拉上", "都关了", "都关",
            "关闭", "关掉", "关上", "熄灭", "拉上", "合上", "关一下", "关了", "关"
        ]

        var action: Tool?
        var rawTarget: String?

        // Pattern 1: "把<target><verb>" / "将<target><verb>" (e.g. "把客厅灯关了", "把小房间的灯都关掉", "把卧室灯全关")
        if compact.hasPrefix("把") || compact.hasPrefix("将") {
            let body = String(compact.dropFirst())
            if let verb = offVerbs.first(where: { body.hasSuffix($0) && body.count > $0.count }) {
                action = .homeOff
                rawTarget = String(body.dropLast(verb.count))
            } else if let verb = onVerbs.first(where: { body.hasSuffix($0) && body.count > $0.count }) {
                action = .homeOn
                rawTarget = String(body.dropLast(verb.count))
            }
        }

        // Pattern 2: "<verb><target>" (e.g. "打开阳台灯", "关掉客厅灯", "打开卧室灯")
        if action == nil {
            if let verb = offVerbs.first(where: { compact.hasPrefix($0) && $0.count >= 2 && compact.count > $0.count }) {
                action = .homeOff
                rawTarget = String(compact.dropFirst(verb.count))
            } else if let verb = onVerbs.first(where: { compact.hasPrefix($0) && $0.count >= 2 && compact.count > $0.count }) {
                action = .homeOn
                rawTarget = String(compact.dropFirst(verb.count))
            }
        }

        // Pattern 3: "<target><verb>" (e.g. "小房间的灯全关了", "小房间的灯全关", "客厅灯全打开", "全屋的灯关了", "除了客厅以外的灯都关了")
        if action == nil {
            if let verb = offVerbs.first(where: { compact.hasSuffix($0) && $0.count >= 2 && compact.count > $0.count }) {
                action = .homeOff
                rawTarget = String(compact.dropLast(verb.count))
            } else if let verb = onVerbs.first(where: { compact.hasSuffix($0) && $0.count >= 2 && compact.count > $0.count }) {
                action = .homeOn
                rawTarget = String(compact.dropLast(verb.count))
            }
        }

        // Pattern 4: "<room>关灯" / "<room>开灯" (e.g. "客厅关灯", "小房间关灯", "全屋关灯")
        if action == nil {
            if compact.hasSuffix("关灯") && compact.count > 2 {
                let prefix = String(compact.dropLast(2))
                action = .homeOff
                rawTarget = prefix + "灯"
            } else if compact.hasSuffix("开灯") && compact.count > 2 {
                let prefix = String(compact.dropLast(2))
                action = .homeOn
                rawTarget = prefix + "灯"
            }
        }

        guard let resolvedAction = action, let candidateTarget = rawTarget else {
            return nil
        }

        return resolveControlTargets(
            rawTarget: candidateTarget,
            action: resolvedAction,
            brightness: 0,
            targets: targets,
            bindings: bindings,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        )
    }

    private static func parseDomainSpecificControlClause(
        _ compact: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> DeterministicHomeControl? {
        var body = compact
        if body.hasPrefix("把") || body.hasPrefix("将") {
            body.removeFirst()
        }
        guard !body.isEmpty else { return nil }

        // 1. Climate temperature: e.g. "客厅空调调到26度", "卧室空调温度设为24℃", "客厅空调调成50度" (out-of-range passes to ExecutionPolicy for deterministic rejection)
        if body.hasSuffix("度") || body.hasSuffix("℃") || body.hasSuffix("°C") || body.hasSuffix("°c") {
            let tempVerbs = ["温度调到", "温度调成", "温度调至", "温度设为", "温度设置为", "调到", "调成", "调至", "设为", "设置为", "开到", "定到"]
            for verb in tempVerbs {
                guard let range = body.range(of: verb) else { continue }
                let targetPart = String(body[..<range.lowerBound])
                let numPart = String(body[range.upperBound...])
                    .replacingOccurrences(of: "°C", with: "")
                    .replacingOccurrences(of: "°c", with: "")
                    .replacingOccurrences(of: "℃", with: "")
                    .replacingOccurrences(of: "度", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !targetPart.isEmpty, let temp = parseIntegerValue(numPart, range: -20...100) else { continue }
                return resolveControlTargets(
                    rawTarget: targetPart,
                    action: .homeTemperature,
                    brightness: temp,
                    targets: targets,
                    bindings: bindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
            }
        }

        // 2. Climate HVAC mode: e.g. "卧室空调开制冷", "客厅空调切到制热", "卧室空调调成除湿模式", "客厅空调开送风", "卧室空调开自动"
        let modeVerbs = ["切换到", "切到", "切换成", "切为", "调到", "调成", "设为", "打开", "开启", "开"]
        for verb in modeVerbs {
            guard let range = body.range(of: verb, options: .backwards) else { continue }
            let targetPart = String(body[..<range.lowerBound])
            let modePart = String(body[range.upperBound...])
            guard !targetPart.isEmpty, let hvacMode = HomeBinding.parseClimateMode(modePart) else { continue }
            return resolveControlTargets(
                rawTarget: targetPart,
                action: .homeClimateMode,
                brightness: 0,
                scope: hvacMode,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }

        // 3. Cover stop: e.g. "停止客厅窗帘", "客厅窗帘停一下", "客厅窗帘停止"
        if body.hasPrefix("停止") || body.hasPrefix("停下") {
            let targetPart = String(body.dropFirst(2))
            if targetPart.contains("窗帘") || targetPart.contains("卷帘") || bindings.contains(where: { $0.isCover && $0.name == targetPart }) {
                return resolveControlTargets(
                    rawTarget: targetPart,
                    action: .homeStop,
                    brightness: 0,
                    targets: targets,
                    bindings: bindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
            }
        }
        for stopTail in ["停止", "停下", "停住", "停"] where body.hasSuffix(stopTail) && body.count > stopTail.count {
            let targetPart = String(body.dropLast(stopTail.count))
            if targetPart.contains("窗帘") || targetPart.contains("卷帘") || bindings.contains(where: { $0.isCover && $0.name == targetPart }) {
                return resolveControlTargets(
                    rawTarget: targetPart,
                    action: .homeStop,
                    brightness: 0,
                    targets: targets,
                    bindings: bindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
            }
        }

        // 4. Cover position: e.g. "客厅窗帘开到一半", "客厅窗帘开到50%", "把卧室窗帘调到30%"
        let coverPosVerbs = ["位置调到", "开到", "拉开到", "拉到", "关到", "调到", "调成", "设为"]
        for verb in coverPosVerbs {
            guard let range = body.range(of: verb) else { continue }
            let targetPart = String(body[..<range.lowerBound])
            let valPart = String(body[range.upperBound...])
            guard !targetPart.isEmpty,
                  (targetPart.contains("窗帘") || targetPart.contains("卷帘") || bindings.contains(where: { $0.isCover && $0.name == targetPart })),
                  let pct = parseBrightnessPercent(valPart) else { continue }
            return resolveControlTargets(
                rawTarget: targetPart,
                action: .homePosition,
                brightness: pct,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }

        // 5. Fan speed: e.g. "客厅风扇风速调到60%", "把客厅风扇调到80%"
        let fanSpeedVerbs = ["风速调到", "风速调成", "风速设为", "风力调到", "调到", "调成", "设为", "开到"]
        for verb in fanSpeedVerbs {
            guard let range = body.range(of: verb) else { continue }
            let targetPart = String(body[..<range.lowerBound])
            let valPart = String(body[range.upperBound...])
            guard !targetPart.isEmpty,
                  (targetPart.contains("风扇") || targetPart.contains("净化器") || bindings.contains(where: { $0.isFan && $0.name == targetPart })),
                  let pct = parseBrightnessPercent(valPart) else { continue }
            return resolveControlTargets(
                rawTarget: targetPart,
                action: .homeFanSpeed,
                brightness: pct,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }

        return nil
    }

    private static func parseIntegerValue(_ raw: String, range: ClosedRange<Int>) -> Int? {
        let s = raw.trimmingCharacters(in: CharacterSet(charactersIn: " 了呢吧啊"))
        guard !s.isEmpty else { return nil }
        if let direct = Int(s), range.contains(direct) {
            return direct
        }
        if let cn = parseBrightnessPercent(s), range.contains(cn) {
            return cn
        }
        return nil
    }

    private static func parseBrightnessClause(
        _ compact: String,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> DeterministicHomeControl? {
        var body = compact
        if body.hasPrefix("把") || body.hasPrefix("将") {
            body.removeFirst()
        }
        guard !body.isEmpty else { return nil }

        // Relative brighten / dim (e.g. "客厅灯调亮一点", "把客厅灯调暗一点", "卧室灯亮度调低一点")
        let brightenSuffixes = [
            "亮度调亮一点点", "亮度调亮一点", "亮度调亮一些", "亮度调亮些", "亮度调亮",
            "亮度调高一点点", "亮度调高一点", "亮度调高一些", "亮度调高些", "亮度调高",
            "调亮一点点", "调亮一点", "调亮一些", "调亮些", "调亮",
            "调高一点点", "调高一点", "调高一些", "调高些",
            "亮一点点", "亮一点", "亮一些"
        ]
        let dimSuffixes = [
            "亮度调暗一点点", "亮度调暗一点", "亮度调暗一些", "亮度调暗些", "亮度调暗",
            "亮度调低一点点", "亮度调低一点", "亮度调低一些", "亮度调低些", "亮度调低",
            "调暗一点点", "调暗一点", "调暗一些", "调暗些", "调暗",
            "调低一点点", "调低一点", "调低一些", "调低些",
            "暗一点点", "暗一点", "暗一些"
        ]

        if let suffix = brightenSuffixes.first(where: { body.hasSuffix($0) && body.count > $0.count }) {
            let targetPart = String(body.dropLast(suffix.count))
            return resolveControlTargets(
                rawTarget: targetPart,
                action: .homeBrightness,
                brightness: 80,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }
        if let suffix = dimSuffixes.first(where: { body.hasSuffix($0) && body.count > $0.count }) {
            let targetPart = String(body.dropLast(suffix.count))
            return resolveControlTargets(
                rawTarget: targetPart,
                action: .homeBrightness,
                brightness: 30,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }

        // Explicit brightness level ("卧室灯调到50%", "把客厅灯亮度调到五十", "卧室灯亮度设为80%")
        let levelVerbs = ["亮度调到", "亮度调成", "亮度调至", "亮度设为", "亮度设置为", "调到", "调成", "调至", "设为", "设置为"]
        for verb in levelVerbs {
            guard let range = body.range(of: verb) else { continue }
            let targetPart = String(body[..<range.lowerBound])
            let levelPart = String(body[range.upperBound...])
            guard !targetPart.isEmpty, let level = parseBrightnessPercent(levelPart) else { continue }
            let action: Tool = level == 0 ? .homeOff : .homeBrightness
            return resolveControlTargets(
                rawTarget: targetPart,
                action: action,
                brightness: level == 0 ? 0 : level,
                targets: targets,
                bindings: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }
        return nil
    }

    private static func parseBrightnessPercent(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: CharacterSet(charactersIn: " %％的亮度了呢吧啊"))
        if s.hasPrefix("百分之") {
            s.removeFirst("百分之".count)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " %％"))
        guard !s.isEmpty else { return nil }
        if s == "一半" || s == "半" { return 50 }
        if let numeric = Int(s), (0...100).contains(numeric) {
            return numeric
        }
        let digitMap: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        if s == "一百" || s == "满" || s == "最亮" { return 100 }
        if s == "十" { return 10 }
        if let single = s.first, s.count == 1, let v = digitMap[single] {
            return v
        }
        if s.contains("十") {
            let parts = s.split(separator: "十", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let tens: Int
            if parts[0].isEmpty {
                tens = 1
            } else if parts[0].count == 1, let t = digitMap[parts[0].first!] {
                tens = t
            } else {
                return nil
            }
            let ones: Int
            if parts[1].isEmpty {
                ones = 0
            } else if parts[1].count == 1, let o = digitMap[parts[1].first!] {
                ones = o
            } else {
                return nil
            }
            let value = tens * 10 + ones
            return (0...100).contains(value) ? value : nil
        }
        return nil
    }

    private static func resolveControlTargets(
        rawTarget: String,
        action: Tool,
        brightness: Int,
        scope: String? = nil,
        targets: HomeTargets,
        bindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> DeterministicHomeControl? {
        var targetName = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return nil }
        if targetName.hasPrefix("一下") { targetName.removeFirst(2) }
        // Strip pre-verb adverbs left on the tail of "<target>" (e.g. "房间的灯都" -> "房间的灯", "厨房灯全部" -> "厨房灯").
        let preVerbAdverbs = ["全部都", "全都", "也都", "统统", "一并", "一块", "一起", "全部", "全", "都", "也"]
        var strippedAdverb = true
        while strippedAdverb {
            strippedAdverb = false
            for adverb in preVerbAdverbs where targetName.hasSuffix(adverb) && targetName.count > adverb.count {
                targetName.removeLast(adverb.count)
                strippedAdverb = true
                break
            }
        }
        if targetName.hasSuffix("的") { targetName.removeLast() }
        guard !targetName.isEmpty, targetName.count <= 28 else { return nil }

        // Must look like a household fixture or match a known binding (avoid matching apps like "腾讯视频").
        let normalizedTarget = normalizeFixturePhrase(targetName)

        // Direct or room/whole-home/exclusion resolution.
        for candidate in (normalizedTarget == targetName ? [normalizedTarget] : [normalizedTarget, targetName]) {
            let resolved = ExecutionPolicy.resolveTargets(
                candidate,
                in: bindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            ).filter { !$0.isScene }
            if !resolved.isEmpty {
                guard resolved.count <= maxHomeTargets else { return nil }
                return .control(resolved.map { ToolCall(action, value: brightness, text: $0.name, scope: scope) })
            }
        }

        // Coordinated subjects like "客厅灯和厨房灯" or "客厅和厨房的灯" (all parts must resolve cleanly).
        let rawParts = splitCoordinatedParts(targetName)
        if rawParts.count >= 2 && rawParts.count <= maxHomeTargets {
            let sharedLightSuffix: Bool = {
                guard let last = rawParts.last else { return false }
                let cleanLast = normalizeFixturePhrase(last)
                return cleanLast.hasSuffix("灯") && cleanLast.count > 1
            }()
            var collected = [HomeBinding]()
            var seenEntities = Set<String>()
            var allResolved = true
            for part in rawParts {
                guard !part.isEmpty else { allResolved = false; break }
                let normalizedPart = normalizeFixturePhrase(part)
                var partResolved = ExecutionPolicy.resolveTargets(
                    normalizedPart,
                    in: bindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                ).filter { !$0.isScene }
                if partResolved.isEmpty && sharedLightSuffix && !normalizedPart.hasSuffix("灯") {
                    partResolved = ExecutionPolicy.resolveTargets(
                        normalizedPart + "灯",
                        in: bindings,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    ).filter { !$0.isScene }
                }
                guard !partResolved.isEmpty else { allResolved = false; break }
                for device in partResolved where seenEntities.insert(device.entity).inserted {
                    collected.append(device)
                }
            }
            if allResolved && !collected.isEmpty && collected.count <= maxHomeTargets {
                return .control(collected.map { ToolCall(action, value: brightness, text: $0.name, scope: scope) })
            }
        }

        // Also check displayName mapping from HomeTargets.
        for device in bindings where !device.isScene {
            if targets.displayName(device) == normalizedTarget || targets.displayName(device) == targetName {
                return .control([ToolCall(action, value: brightness, text: device.name, scope: scope)])
            }
        }

        // Unbound household fixture (e.g. "阳台灯", "书房灯", "地下室灯"): only classify as unbound if it clearly names
        // a specific qualified fixture (not a bare generic pronoun or quantifier like "灯" / "那个灯" / "两盏灯" / "这几盏灯").
        let genericUnqualifiedFixtures: Set<String> = [
            "灯", "电灯", "灯光", "开关", "那盏灯", "这盏灯", "那个灯", "这个灯", "那灯", "这灯",
            "空调", "窗帘", "风扇"
        ]
        guard !genericUnqualifiedFixtures.contains(normalizedTarget),
              !isGenericQuantifiedFixture(normalizedTarget) else {
            return nil
        }
        let fixtureEndings = ["灯", "开关", "台灯", "吊灯", "筒灯", "射灯", "吸顶灯", "灯带", "夜灯", "空调", "窗帘", "卷帘", "风扇", "净化器"]
        guard fixtureEndings.contains(where: { normalizedTarget.hasSuffix($0) }) else {
            return nil
        }
        return .unbound(deviceName: normalizedTarget, action: action)
    }

    private static func isGenericQuantifiedFixture(_ target: String) -> Bool {
        let pattern = #"^(?:这|那|一|两|二|三|四|五|六|七|八|九|十|几|多|某|每|其他|其余|剩下)?(?:一|两|二|三|四|五|几|多)?(?:个|盏|台|只|排|组|路|边)?(?:电|主|小|大)?(?:灯|灯光|开关)$"#
        return target.range(of: pattern, options: .regularExpression) != nil
    }

    private static func passesSafetyGate(_ text: String) -> Bool {
        if quoteOrHypotheticalMarkers.contains(where: text.contains) { return false }
        if writeOrControlMarkers.contains(where: text.contains) { return false }
        if negationOrCompoundMarkers.contains(where: text.contains) { return false }
        // Reject any "取消" other than exact "取消静音"
        if text.contains("取消") && !text.contains("取消静音") { return false }
        return true
    }

    private static func passesMediaSafetyGate(_ text: String) -> Bool {
        if quoteOrHypotheticalMarkers.contains(where: text.contains) { return false }
        if mediaForbiddenControlMarkers.contains(where: text.contains) { return false }
        if mediaNegationOrCompoundMarkers.contains(where: text.contains) { return false }
        // Reject any "取消" other than exact "取消静音"
        if text.contains("取消") && !text.contains("取消静音") { return false }
        return true
    }

    private static func matchMedia(_ raw: String, bindings: [HomeBinding]) -> ToolCall? {
        guard !raw.contains("?"), !raw.contains("？"),
              !raw.contains("；"), !raw.contains(";") else {
            return nil
        }
        guard !homeVocabulary.contains(where: raw.contains),
              !bindings.contains(where: { !$0.name.isEmpty && raw.contains($0.name) }) else {
            return nil
        }
        if let direct = matchSingleMediaClause(raw) {
            return direct
        }

        // Allow a clean leading media command followed by a purely descriptive/contextual note
        // (e.g. "暂停电影，我现在看的腾讯视频", "继续播放视频，我看的是爱奇艺"),
        // while strictly rejecting any secondary action, command, or household intent in the trailing note.
        let clauses = raw
            .components(separatedBy: CharacterSet(charactersIn: "，,"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard clauses.count == 2,
              let headCall = matchSingleMediaClause(clauses[0]),
              isSafeMediaContextNote(clauses[1]) else {
            return nil
        }
        return headCall
    }

    private static func matchSingleMediaClause(_ raw: String) -> ToolCall? {
        if let command = Command.parse(raw) {
            return command.call
        }
        let compact = raw.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        guard !compact.isEmpty else { return nil }
        if let direct = mediaTable[compact] {
            return direct
        }
        // Strip trailing modal particles ("吧", "啊", "呀", "呗", "谢谢").
        let modalTails = ["一下吧", "一下啊", "吧", "啊", "呀", "啦", "呗", "好吗", "谢谢"]
        var trimmedTail = compact
        for suffix in modalTails where trimmedTail.hasSuffix(suffix) && trimmedTail.count > suffix.count {
            trimmedTail.removeLast(suffix.count)
            break
        }
        if let hit = mediaTable[trimmedTail] {
            return hit
        }
        // Strip polite prefixes once ("请", "帮我", "麻烦", etc.).
        for prefix in politePrefixes where trimmedTail.hasPrefix(prefix) {
            var body = String(trimmedTail.dropFirst(prefix.count))
            if let hit = mediaTable[body] {
                return hit
            }
            if let command = Command.parse(body) {
                return command.call
            }
            for suffix in modalTails where body.hasSuffix(suffix) && body.count > suffix.count {
                body.removeLast(suffix.count)
                break
            }
            if let hit = mediaTable[body] {
                return hit
            }
            break
        }
        return nil
    }

    private static func isSafeMediaContextNote(_ note: String) -> Bool {
        let compact = note.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        guard !compact.isEmpty, compact.count <= 32 else { return false }
        let forbiddenInNote = [
            "开", "关", "调", "切", "换", "播", "停", "静", "快进", "后退", "倒退", "下一", "上一",
            "查", "搜", "找", "记", "忘", "删", "改", "设", "提醒", "清单", "定时", "倒计时",
            "灯", "开关", "场景", "模式", "音量", "声音", "再"
        ]
        if forbiddenInNote.contains(where: compact.contains) { return false }
        return true
    }

    private static func matchHomeStatus(
        rawSentence: String,
        targets: HomeTargets,
        readOnlyBindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> [ToolCall]? {
        let candidate = targets.statusFollowUp ? targets.current : rawSentence
        if let calls = parseHomeStatusLine(
            candidate,
            targets: targets,
            readOnlyBindings: readOnlyBindings,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        ) {
            return calls
        }
        if candidate != targets.current {
            return parseHomeStatusLine(
                targets.current,
                targets: targets,
                readOnlyBindings: readOnlyBindings,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
        }
        return nil
    }

    private static func parseHomeStatusLine(
        _ normalized: String,
        targets: HomeTargets,
        readOnlyBindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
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

        // Strip optional pre-suffix modifiers like "现在", "目前", "还", "是不是", "是否", "全部", "全", "都".
        var hadPluralModifier = false
        var stripped = true
        while stripped {
            stripped = false
            for modifier in preSuffixModifiers where compact.hasSuffix(modifier) {
                if ["全部", "全", "都"].contains(modifier) {
                    hadPluralModifier = true
                }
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
            var resolvedList = [HomeBinding]()
            if !hadPluralModifier, let exact = lookup[normalizedPart] {
                resolvedList = [exact]
            } else if !hadPluralModifier, sharedLightSuffix && !normalizedPart.hasSuffix("灯"),
                      let expanded = lookup[normalizedPart + "灯"] {
                resolvedList = [expanded]
            } else {
                let roomTargets = ExecutionPolicy.resolveTargets(
                    normalizedPart,
                    in: readOnlyBindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
                if !roomTargets.isEmpty {
                    resolvedList = roomTargets
                } else if sharedLightSuffix && !normalizedPart.hasSuffix("灯") {
                    resolvedList = ExecutionPolicy.resolveTargets(
                        normalizedPart + "灯",
                        in: readOnlyBindings,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                } else if let exact = lookup[normalizedPart] {
                    resolvedList = [exact]
                }
            }
            guard !resolvedList.isEmpty else { return nil }
            for resolved in resolvedList where seenEntities.insert(resolved.entity).inserted {
                matched.append(resolved)
                guard matched.count <= maxHomeTargets else { return nil }
            }
        }

        guard !matched.isEmpty else { return nil }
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

/// Code-level runtime anti-hallucination guardrail for compatible/local LLM turns.
/// Detects utterances that require real tool execution and blocks fabricated plain-text success/state replies
/// or unfulfilled promises when `actionsExecuted` is empty.
public enum CompatibleResponseGuard {
    public enum ActionIntent: Equatable, Sendable {
        case homeStatusQuery
        case homeControl
        case macOpenApp
        case inspectRequest
    }

    private static let nonActionMarkers = [
        "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "假设",
        "先别把", "别把", "不要把", "不用把", "不必把",
        "先别将", "别将", "不要将", "不用将",
        "先不要", "先不用",
        "别打开", "别关闭", "别关掉", "别开启", "别开", "别关", "别动",
        "不要打开", "不要关闭", "不要关掉", "不要开", "不要关", "不要动",
        "不用打开", "不用关闭", "不用关掉", "不用开", "不用关",
        "不必开", "不必关", "不想开", "不想关",
        "先别开", "先别关", "先别动", "算了",
        "「", "」", "“", "”", "\""
    ]

    private static let homeControlVerbs = [
        "打开", "开启", "点亮", "关闭", "关掉", "关上", "熄灭",
        "关一下", "开一下", "帮我关", "帮我开", "给我关", "给我开",
        "调暗", "调亮", "调到", "开灯", "关灯", "切换场景", "切换模式"
    ]

    private static let homeTargetKeywords = [
        "灯", "开关", "房间", "客厅", "厨房", "卧室", "主卧", "过道", "衣帽间", "小房间", "阳台", "书房", "卫生间", "玄关", "全屋", "场景",
        "空调", "暖气", "窗帘", "卷帘", "风扇", "净化器", "温度", "湿度", "门锁", "安防"
    ]

    private static let statusQueryKeywords = [
        "什么情况", "什么状态", "开着吗", "亮着吗", "关着吗", "开了吗", "关了吗", "亮了吗",
        "开没开", "关没关", "亮没亮", "哪些灯", "哪几盏灯", "有灯开着", "状态怎么样", "查一下",
        "确定关了", "确定开了", "真的关了", "真的开了", "都关了吗", "全关了吗", "还有灯", "还有哪",
        "多少度", "是多少", "几度", "多少"
    ]

    private static let inspectRequestTriggers = [
        "请看", "看我的", "看下我", "看一下我", "看看我", "帮我看", "给我看", "替我看", "看一眼"
    ]

    private static let advisoryExclusions = [
        "适合", "建议", "推荐", "天气", "好不好", "怎么样"
    ]

    private static let honestRefusalMarkers = [
        "没绑定", "未绑定", "没找到", "未找到", "无法", "不能",
        "暂不支持", "不支持", "仅支持", "没有安装", "未安装",
        "请检查", "未执行", "没有执行", "没执行", "没能",
        "没有权限", "没权限", "需要权限", "去设置"
    ]

    private static let fabricatedActionReplyMarkers = [
        "已打开", "已经打开", "打开了", "已为您打开", "帮你打开了", "为你打开",
        "已关闭", "已经关闭", "关上了", "关掉了", "已为您关闭", "帮你关了", "帮你关掉",
        "已调到", "已经调到", "已调暗", "已调亮", "已切换", "已经切换", "已执行", "已经执行",
        "好的，打开", "好的，已打开", "好的，关", "好的，已经",
        "这就帮你", "这就去帮你", "这就给你", "这就为你", "这就替你",
        "马上帮你", "马上给你", "马上为你", "立刻帮你", "现在帮你", "我去帮你", "我这就去",
        "正在帮你", "已经帮你", "已经给你", "已经为您", "已帮你", "已给你",
        "帮你把", "给你把", "为您把", "为你把", "替你把",
        "好嘞，帮你", "好嘞帮你", "好，帮你关", "好，帮你开", "好的，帮你关", "好的，帮你开"
    ]

    private static let unfulfilledPromiseRegexes: [NSRegularExpression] = {
        let patterns = [
            #"(?:这就|马上|立刻|现在|我去|我这就|先去|正在)(?:去)?(?:帮|给|为|替)?(?:你|您)?(?:去)?(?:看|查|关|开|调|找|搜|切|停|播|处理|操作|打开|关闭|关掉|关上|熄灭)"#,
            #"(?:已经|已)(?:帮|给|为|替)?(?:你|您)?(?:把.{0,16})?(?:打开|关闭|关掉|关上|关了|开了|调到|调暗|调亮|切换|执行|处理|看过|查过|查了|关好|开好)"#,
            #"(?:帮|给|为|替)(?:你|您)(?:把.{0,16})?(?:打开了|关闭了|关掉了|关上了|关了|开了|关掉|关闭|打开|调好了|切好了|看看|看一下|查一下)"#,
            #"(?:好的|好嘞|好哒|行|没问题|收到|明白)[，,。！!]*(?:我)?(?:这就|马上|立刻|现在)?(?:去)?(?:帮|给|为|替)?(?:你|您)?(?:把.{0,16})?(?:关|开|看|查|调|切)"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static let fabricatedHomeStateMarkers = [
        "亮着", "开着", "熄着", "关着", "在书房", "在客厅", "在卧室", "看动画片", "看书", "在二楼", "在一楼",
        "还有人在", "有人在", "没人在", "没有人", "茶几上", "桌上有",
        "刚才把", "刚才已经"
    ]

    /// Classifies whether the utterance clearly requests a real tool action (home query, home control, app launch, or inspection).
    /// Applies spoken Chinese ASR normalization while checking negations/retractions on BOTH raw and normalized text.
    /// Returns `nil` for pure chitchat, negations, cancellations, quotes, or hypotheticals.
    public static func detectActionIntent(_ sentence: String, bindings: [HomeBinding]) -> ActionIntent? {
        let rawCompact = sentence.filter { !$0.isWhitespace }
        guard !rawCompact.isEmpty else { return nil }
        let normalized = SpokenChineseNormalizer.normalize(sentence)
        let compact = normalized.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return nil }

        for candidate in [rawCompact, compact] {
            if nonActionMarkers.contains(where: candidate.contains) { return nil }
            if candidate.contains("取消") && !candidate.contains("取消静音") { return nil }
            if ExecutionPolicy.isWriteSuppressedByUtterance(candidate) { return nil }
        }

        let mentionsBound = bindings.contains { !$0.name.isEmpty && compact.contains($0.name) }
        let mentionsHomeWord = mentionsBound || homeTargetKeywords.contains(where: compact.contains)
        let isQuestion = compact.contains("?") || compact.contains("？")
        let hasStatusKeyword = statusQueryKeywords.contains(where: compact.contains)
            || (compact.contains("还有呢") && (mentionsHomeWord || compact.contains("家里") || compact.contains("关了") || compact.contains("开了")))

        // 1. Home status query takes priority over control so questions like "把厨房灯关了吗？" or
        //    "你确定宽了吗?卧室还有呢?" NEVER trigger a write intent.
        if hasStatusKeyword && (mentionsHomeWord || compact.contains("家里") || compact.contains("确定关了") || compact.contains("都关了吗")) {
            return .homeStatusQuery
        }

        // 2. Explicit home control (control verb + home target, strictly non-question).
        if !isQuestion && !hasStatusKeyword && mentionsHomeWord {
            if homeControlVerbs.contains(where: compact.contains) {
                return .homeControl
            }
            // Catch "把<homeTarget>关了/开了" or "<homeTarget>关了/开了"
            if (compact.contains("把") || compact.contains("将")) && (compact.contains("关") || compact.contains("开")) {
                return .homeControl
            }
            let trailingControlVerbs = ["关掉", "关闭", "关上", "关了", "熄灭", "打开", "开启", "点亮"]
            let stripped = compact.trimmingCharacters(in: CharacterSet(charactersIn: "。.!！吧啊呀啦呗"))
            if trailingControlVerbs.contains(where: stripped.hasSuffix) {
                return .homeControl
            }
        }

        // 3. Explicit app launch ("打开<app>" / "启动<app>" without home words).
        if !isQuestion && !mentionsHomeWord && (compact.contains("打开") || compact.contains("启动")) {
            for app in MacAppCatalog.whitelist {
                let canonical = app.canonicalName.lowercased().filter { !$0.isWhitespace }
                let lower = compact.lowercased()
                if lower.contains(canonical) || app.aliases.contains(where: lower.contains) {
                    return .macOpenApp
                }
            }
        }

        // 4. Explicit screen/visual inspection request (mutes speculative streaming TTS and blocks empty promises).
        if VisionRouter.isMacScreenInspectIntent(normalized) {
            return .inspectRequest
        }
        if !advisoryExclusions.contains(where: compact.contains),
           inspectRequestTriggers.contains(where: compact.contains) {
            return .inspectRequest
        }

        return nil
    }

    /// Returns `true` ONLY when the model explicitly and honestly states a limitation/refusal/unexecuted status
    /// WITHOUT making any completion claim or empty action promise.
    public static func isExplicitHonestRefusal(_ reply: String) -> Bool {
        let compact = reply.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        guard honestRefusalMarkers.contains(where: compact.contains) else { return false }
        return !containsFabricatedOrPromisePattern(compact)
    }

    private static func containsFabricatedOrPromisePattern(_ compact: String) -> Bool {
        if fabricatedActionReplyMarkers.contains(where: compact.contains) {
            return true
        }
        let range = NSRange(compact.startIndex..<compact.endIndex, in: compact)
        for regex in unfulfilledPromiseRegexes {
            if regex.firstMatch(in: compact, range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Returns `true` if the model produced a zero-tool plain-text reply that falsely claims an action succeeded,
    /// makes an unfulfilled action promise ("好的，这就帮你关/看看"), or fabricates real-time household state.
    public static func isFabricatedReply(_ reply: String, intent: ActionIntent?) -> Bool {
        let compact = reply.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }

        if isExplicitHonestRefusal(compact) {
            return false
        }

        if containsFabricatedOrPromisePattern(compact) {
            return true
        }
        if intent == .homeStatusQuery && fabricatedHomeStateMarkers.contains(where: compact.contains) {
            return true
        }
        return false
    }

    /// Detects perfunctory non-action acknowledgements (e.g. "好的。") when an action intent got zero tool calls.
    public static func isPerfunctoryAckReply(_ reply: String) -> Bool {
        let compact = reply.filter { !$0.isWhitespace && !$0.isPunctuation }
        let perfunctory: Set<String> = ["好", "好的", "好哒", "好呀", "好嘞", "没问题", "行", "收到", "明白", "OK", "ok"]
        return perfunctory.contains(compact)
    }

    /// Formats an honest, concise Mandarin error message when an unbound device is requested.
    public static func unboundDeviceReply(deviceName: String, availableBindings: [HomeBinding]) -> String {
        let usable = availableBindings.filter { !$0.isScene && $0.phoneName == nil }.map(\.name)
        if usable.isEmpty {
            return "家里还没绑定\(deviceName)，目前也没有可控制的已绑定设备。"
        }
        let preview = usable.prefix(6).joined(separator: "、")
        return "家里还没绑定\(deviceName)，目前可以控制的设备有：\(preview)。"
    }

    /// Formats an honest error message when a fabricated zero-tool reply or unexecuted action intent is intercepted at runtime.
    public static func interceptedReply(for intent: ActionIntent?, availableBindings: [HomeBinding]) -> String {
        switch intent {
        case .homeControl:
            let usable = availableBindings.filter { !$0.isScene && $0.phoneName == nil }.map(\.name)
            if usable.isEmpty {
                return "刚才没有实际执行设备操作，家里目前还没有已绑定的可控制设备。"
            }
            let preview = usable.prefix(6).joined(separator: "、")
            return "刚才没有实际执行设备操作，没能确认要操作哪台设备，请再明确说一下房间或设备名称（如\(preview)）和开关动作。"
        case .homeStatusQuery:
            return "刚才没能查到家里的实时设备状态，请确认 Home Assistant 连接后再试一次。"
        case .macOpenApp:
            return "刚才没有实际打开应用，请再明确说一次要打开的应用名称。"
        case .inspectRequest:
            return "刚才没有实际查看屏幕或执行操作，如果你是想让我看电脑屏幕，请说「看看电脑屏幕」或具体说明要看的内容。"
        case nil:
            return "刚才没有实际执行这项操作，请再明确说一遍。"
        }
    }
}
