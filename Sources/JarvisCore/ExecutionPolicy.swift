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
///
/// This is the *approval token* for household writes: its initializer is deliberately `internal`, so code outside
/// `JarvisCore` (Controller, RealtimeHub, UI) cannot fabricate one. The only public way to obtain a value is through
/// `ExecutionPolicy.evaluate(...)` (or `FamilySceneRunner.evaluate(...)`, which delegates to it), and
/// `HomeHub.executeAndVerify(_:)` only accepts this type. Bypassing the policy is therefore a compile-time error.
public struct HomeResolvedStep: Equatable, Sendable {
    public let call: ToolCall
    public let device: HomeBinding
    public let displayName: String
    public let description: String

    init(call: ToolCall, device: HomeBinding, displayName: String, description: String) {
        self.call = call
        self.device = device
        self.displayName = displayName
        self.description = description
    }
}

/// Outcome of the unified pre-execution safety and permission check for on-demand camera snapshot inspection.
public enum CameraLookDecision: Equatable, Sendable {
    case allow(CameraResolvedLook)
    case deny(message: String)
}

/// Outcome of the unified pre-execution safety and permission check for Home Assistant camera PTZ control.
public enum CameraPTZDecision: Equatable, Sendable {
    case allow(CameraResolvedPTZ)
    case deny(message: String)
}

/// Outcome of the unified pre-execution safety and permission check for HA `media_player` TTS announcements.
public enum SpeakerAnnounceDecision: Equatable, Sendable {
    case allow(risk: ExecutionRiskLevel, resolved: SpeakerResolvedAnnouncement)
    case requireConfirmation(risk: ExecutionRiskLevel, prompt: String, resolved: SpeakerResolvedAnnouncement)
    case deny(message: String)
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

    /// Name hints that escalate a generic `switch.*` relay to sensitive. Only consulted for the `switch` domain;
    /// see `isSensitiveDevice` for the domain-first rules.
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
        "如果", "假如", "要是", "万一", "假设",
        "先别把", "别把", "不要把", "不用把", "不必把",
        "先别将", "别将", "不要将", "不用将",
        "先不要", "先不用",
        "别打开", "别关闭", "别关掉", "别开启", "别调暗", "别调亮", "别切换",
        "别开", "别关", "别调", "别切", "别动",
        "不要打开", "不要关闭", "不要关掉", "不要开启",
        "不要开", "不要关", "不要调", "不要切", "不要动",
        "不用打开", "不用关闭", "不用关掉",
        "不用开", "不用关", "不用调", "不用切",
        "不必开", "不必关", "不想开", "不想关",
        "先别打开", "先别关闭", "先别关掉",
        "先别开", "先别关", "先别调", "先别动",
        "先别在", "先别通过", "不要通过",
        "别播报", "不要播报", "不用播报", "先别播报",
        "别广播", "不要广播", "不用广播", "先别广播",
        "别喊", "不要喊", "不用喊", "先别喊",
        "算了", "「", "」", "“", "”", "\""
    ]

    private static let memoryWriteSuppressionMarkers = [
        "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "假设",
        "别记住", "不要记住", "不用记住", "别记下来", "不要记下来", "不用记下来",
        "别记", "不要记", "不用记", "先别记", "先不要记",
        "取消", "别执行", "不执行", "不用了", "不要了", "别动",
        "算了", "「", "」", "“", "”", "\""
    ]

    /// Code-level anti-accidental-write guard for local long-term memory writes:
    /// suppresses hallucinated `remember` calls on negated, retracted, quoted, cancelled, or hypothetical utterances.
    public static func isMemoryWriteSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if parseConfirmationIntent(raw) == .cancel {
            return true
        }
        return memoryWriteSuppressionMarkers.contains(where: compact.contains)
    }

    private static let statusQuestionMarkers = [
        "开着吗", "亮着吗", "关着吗",
        "开着没", "亮着没", "关着没",
        "开着没有", "亮着没有", "关着没有",
        "开了吗", "关了吗", "亮了吗",
        "开了没", "关了没", "亮了没",
        "开没开", "关没关", "亮没亮",
        "有没有开", "有没有关", "有没有亮",
        "是不是开着", "是不是关着", "是不是亮着",
        "是不是开了", "是不是关了", "是不是亮了",
        "现在亮吗", "现在开吗", "现在关吗",
        "还开着吗", "还亮着吗", "还关着吗",
        "都关了吗", "都开着吗", "都亮着吗",
        "哪些灯开着", "有哪些灯开着", "还有灯开着吗", "有灯开着吗",
        "什么状态", "是什么状态", "状态怎么样", "什么情况", "是什么情况",
        "是多少度", "多少度", "几度", "在线吗"
    ]

    private static let explicitHomeWriteActionMarkers = [
        "打开", "开启", "点亮", "关闭", "关掉", "关上", "熄灭",
        "调亮", "调暗", "调高", "调低", "调到", "调成", "调至",
        "设为", "设置为", "设置成", "切换", "切到", "切为",
        "帮我开", "帮我关", "给我开", "给我关", "替我开", "替我关",
        "开一下", "关一下", "开灯", "关灯",
        "拉开", "拉上", "合上", "运行场景", "启动场景"
    ]

    private static let explicitBaWriteRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?:把|将)[^，,。？！?!]{1,20}(?:开|关|调|设|切|拉|合|熄|亮)"#)
    }()

    /// Deterministic pure status-question detector protecting household devices from hallucinated model writes
    /// (e.g. "客厅灯开着吗？", "卧室灯关了没", "现在客厅灯亮着吗") while still allowing polite imperative
    /// requests with explicit write verbs (e.g. "能帮我把客厅灯打开吗？").
    public static func isPureStatusQuestionUtterance(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.filter { !$0.isWhitespace }
        let compactNorm = normalized.filter { !$0.isWhitespace }

        for candidate in [compactRaw, compactNorm] {
            if explicitHomeWriteActionMarkers.contains(where: candidate.contains) {
                return false
            }
            if let regex = explicitBaWriteRegex {
                let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
                if regex.firstMatch(in: candidate, range: range) != nil {
                    return false
                }
            }
        }

        for candidate in [compactRaw, compactNorm] {
            if statusQuestionMarkers.contains(where: candidate.contains) {
                return true
            }
        }
        return false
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
        if compact.contains("取消") && !compact.contains("取消静音") {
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

    private static let bedroomRoomKeywords = ["卧室", "主卧", "房间"]
    private static let dressingRoomKeywords = ["小房间", "衣帽间"]
    private static let wholeHomeTargetPhrases: Set<String> = [
        "全屋", "全屋灯", "全屋的灯", "全屋所有灯", "全屋全部灯",
        "所有灯", "全部灯", "全部的灯", "所有的灯",
        "家里灯", "家里的灯", "家里所有灯", "家里全部灯", "家里所有的灯", "家里全部的灯",
        "所有开关", "全部开关", "全屋开关", "全部设备", "所有设备"
    ]

    /// Resolves a single target, room generic phrase (e.g. "卧室"/"卧室灯"/"房间"/"房间灯"/"客厅灯"),
    /// whole-home phrase ("全屋"/"所有灯"), or exclusion phrase ("除了客厅以外的所有灯") into one or more
    /// concrete whitelisted `HomeBinding` targets, preserving original ordering and deduplicating by entity ID.
    /// Never invents or guesses unbound devices.
    public static func resolveTargets(
        _ rawName: String,
        in bindings: [HomeBinding],
        rooms: [RoomLighting: String] = [:],
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) -> [HomeBinding] {
        let cleaned = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !cleaned.isEmpty else { return [] }

        let compact = cleaned.filter { !$0.isWhitespace }
        let fixtures = bindings.filter { !$0.isScene && $0.phoneName == nil }

        // 1. Exclusion expression: e.g. "除了客厅以外的所有灯", "除了客厅外的所有灯", "除客厅以外的灯"
        if let excludedSubject = extractExclusionSubject(from: compact) {
            let excludedTargets = resolveTargets(
                excludedSubject,
                in: fixtures,
                rooms: rooms,
                catalog: catalog,
                roomAliases: roomAliases
            )
            // Require the excluded subject itself to be a valid known target/room so we never accidentally
            // wipe out all lights on an unintelligible phrase.
            guard !excludedTargets.isEmpty else { return [] }
            let excludedEntities = Set(excludedTargets.map(\.entity))
            return fixtures.filter { !excludedEntities.contains($0.entity) }
        }

        // 2. Whole-home expression: e.g. "全屋", "所有灯", "家里的灯"
        if wholeHomeTargetPhrases.contains(compact) {
            return fixtures
        }

        // 3. Exact single-device match takes highest priority (so "房间开关左键" never over-expands to the whole bedroom).
        if let exact = bindings.first(where: { $0.name == cleaned }) {
            return [exact]
        }

        // 4. Multi-light room aggregation (bedroom / dressing / custom room alias / HA area / name prefix).
        let aggregated = aggregateRoomFixtures(
            compact: compact,
            fixtures: fixtures,
            rooms: rooms,
            catalog: catalog,
            roomAliases: roomAliases
        )
        if !aggregated.isEmpty {
            return aggregated
        }

        // 5. Single-device fallback (tolerates "的" particle like "客厅的灯" -> "客厅灯").
        if let single = resolveBinding(cleaned, in: bindings, rooms: rooms) {
            return [single]
        }
        return []
    }

    /// Resolves a model-supplied target string against a plain string whitelist (`allowedFixtures`)
    /// used inside `CompatiblePlanning` before full `HomeBinding` dispatch.
    public static func resolveTargetNames(_ rawName: String, allowedNames: [String]) -> [String] {
        let cleaned = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !cleaned.isEmpty else { return [] }

        if allowedNames.contains(cleaned) {
            return [cleaned]
        }

        let syntheticBindings = allowedNames.enumerated().map { idx, name -> HomeBinding in
            let isLikelyScene = name.hasSuffix("模式") || name.hasSuffix("场景")
            return HomeBinding(name: name, entity: (isLikelyScene ? "scene.item_" : "light.fixture_") + "\(idx)")
        }
        let resolved = resolveTargets(cleaned, in: syntheticBindings)
        return resolved.map(\.name)
    }

    private static func extractExclusionSubject(from compact: String) -> String? {
        let patterns = [
            #"^(?:除了?|除掉)(.+?)(?:以外|之外|外)?(?:的)?(?:所有|全部|其他|其余|剩下|其余的|其他的)?(?:的)?(?:灯具|灯|开关|设备)$"#,
            #"^(?:除了?|除掉)(.+?)(?:以外|之外|外)(?:的)?(?:所有|全部|其他|其余|剩下|其余的|其他的)?$"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: compact, range: NSRange(compact.startIndex..<compact.endIndex, in: compact)),
                  let range = Range(match.range(at: 1), in: compact) else {
                continue
            }
            let subject = String(compact[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !subject.isEmpty {
                return subject
            }
        }
        return nil
    }

    private static func aggregateRoomFixtures(
        compact: String,
        fixtures: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> [HomeBinding] {
        guard !fixtures.isEmpty else { return [] }

        let bedroomAliases: Set<String> = [
            "卧室", "卧室灯", "卧室的灯", "卧室里的灯", "卧室里面的灯", "卧室所有灯", "卧室全部灯", "卧室主灯",
            "主卧", "主卧灯", "主卧的灯", "主卧里的灯", "主卧所有灯", "主卧全部灯", "主卧主灯",
            "房间", "房间灯", "房间的灯", "房间里的灯", "房间里面的灯", "房间所有灯", "房间全部灯", "房间开关"
        ]
        let dressingAliases: Set<String> = [
            "小房间", "小房间灯", "小房间的灯", "小房间里的灯", "小房间里面的灯", "小房间所有灯", "小房间全部灯",
            "衣帽间", "衣帽间灯", "衣帽间的灯", "衣帽间里的灯", "衣帽间里面的灯", "衣帽间所有灯", "衣帽间全部灯", "衣帽间主灯"
        ]

        var matchedEntities = Set<String>()

        func includeCustomAliases(for roomKey: String) {
            let canonical = RoomAliasStore.canonicalRoomKey(roomKey)
            let lookupKeys = Set([roomKey, canonical].filter { !$0.isEmpty })
            for key in lookupKeys {
                guard let aliasNames = roomAliases[key], !aliasNames.isEmpty else { continue }
                let nameSet = Set(aliasNames)
                for item in fixtures where nameSet.contains(item.name) {
                    matchedEntities.insert(item.entity)
                }
            }
        }

        func includeSiblingSwitchCircuits(for anchor: HomeBinding) {
            for suffix in ["左键", "右键", "中键", "左路", "右路", "中路", "1", "2", "3"] where anchor.name.hasSuffix(suffix) {
                let base = String(anchor.name.dropLast(suffix.count))
                guard base.count >= 2 else { continue }
                for item in fixtures where item.name.hasPrefix(base) {
                    matchedEntities.insert(item.entity)
                }
                break
            }
        }

        func includeCatalogArea(matching keywords: [String], excluding: [String] = []) {
            guard let catalog else { return }
            let fixtureByEntity = Dictionary(uniqueKeysWithValues: fixtures.map { ($0.entity, $0) })
            for device in catalog.devices {
                let area = device.area.filter { !$0.isWhitespace }
                guard !area.isEmpty else { continue }
                if excluding.contains(where: { area.contains($0) }) { continue }
                if keywords.contains(where: { area.contains($0) }) {
                    for control in device.controls where fixtureByEntity[control.entity] != nil {
                        matchedEntities.insert(control.entity)
                    }
                }
            }
        }

        if bedroomAliases.contains(compact) {
            if let id = rooms[.bedroom], !id.isEmpty,
               let anchor = fixtures.first(where: { $0.entity == id }) {
                matchedEntities.insert(anchor.entity)
                includeSiblingSwitchCircuits(for: anchor)
            }
            includeCustomAliases(for: "卧室")
            includeCatalogArea(matching: bedroomRoomKeywords, excluding: dressingRoomKeywords)
            for item in fixtures {
                let name = item.name.filter { !$0.isWhitespace }
                if dressingRoomKeywords.contains(where: { name.contains($0) }) { continue }
                if bedroomRoomKeywords.contains(where: { name.contains($0) }) {
                    matchedEntities.insert(item.entity)
                }
            }
            return fixtures.filter { matchedEntities.contains($0.entity) }
        }

        if dressingAliases.contains(compact) {
            if let id = rooms[.dressing], !id.isEmpty,
               let anchor = fixtures.first(where: { $0.entity == id }) {
                matchedEntities.insert(anchor.entity)
                includeSiblingSwitchCircuits(for: anchor)
            }
            includeCustomAliases(for: "衣帽间")
            includeCustomAliases(for: "小房间")
            includeCatalogArea(matching: dressingRoomKeywords)
            for item in fixtures {
                let name = item.name.filter { !$0.isWhitespace }
                if dressingRoomKeywords.contains(where: { name.contains($0) }) {
                    matchedEntities.insert(item.entity)
                }
            }
            return fixtures.filter { matchedEntities.contains($0.entity) }
        }

        // General room aggregation (e.g. "客厅", "客厅灯", "客厅所有灯", "厨房", "过道", "卫生间", "阳台", "书房", "玄关", "餐厅").
        let roomKey = RoomAliasStore.canonicalRoomKey(compact)
        guard roomKey.count >= 2 else { return [] }
        includeCustomAliases(for: roomKey)
        includeCatalogArea(matching: [roomKey])
        for item in fixtures {
            let name = item.name.filter { !$0.isWhitespace }
            if name == roomKey || name.hasPrefix(roomKey) {
                matchedEntities.insert(item.entity)
            }
        }
        return fixtures.filter { matchedEntities.contains($0.entity) }
    }

    /// Home Assistant entity domains that are ALWAYS treated as security-critical / irreversible
    /// (`irreversibleOrSensitive`), independent of the user-facing name or confirmation mode.
    /// Even in `autonomous` mode, writes to these domains ALWAYS require explicit confirmation.
    public static let sensitiveEntityDomains: Set<String> = [
        "lock", "alarm_control_panel", "valve",
        "water_heater", "camera", "siren", "vacuum", "humidifier"
    ]

    /// Domains whose writes are hard security red lines (`irreversibleOrSensitive`).
    public static let securityRedLineDomains: Set<String> = [
        "lock", "alarm_control_panel", "valve", "siren"
    ]

    /// Returns true if the bound device is a sensitive control (e.g., lock, alarm, breaker, unknown relay).
    ///
    /// Classification is driven by the Home Assistant entity domain first:
    /// - `scene.*` / `iphone.*`: never sensitive here (scenes follow their own confirmation rule).
    /// - `sensor.*`: strictly read-only (writes are hard-denied before confirmation).
    /// - Security/sensitive domains (`lock.*`, `alarm_control_panel.*`, `valve.*`, `siren.*`, ...): always sensitive.
    /// - Everyday reversible home domains (`light.*`, `climate.*`, `cover.*`, `fan.*`, `media_player.*`): non-sensitive
    ///   (follow `confirmationMode` for standard / batch / strict rules).
    /// - `switch.*`: HA switches are generic relays that may drive anything, so the name is the only signal left.
    ///   A sensitive keyword escalates; otherwise only switches bound as room lighting or clearly named as a
    ///   light/wall switch are treated as non-sensitive. Unknown switches default to sensitive.
    /// - Any other/unknown domain: sensitive (fail closed).
    public static func isSensitiveDevice(_ device: HomeBinding, rooms: [RoomLighting: String] = [:]) -> Bool {
        if device.isScene || device.isSensor { return false }
        let domain = device.entity.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
        if sensitiveEntityDomains.contains(domain) { return true }
        switch domain {
        case "light", "climate", "cover", "fan", "media_player":
            return false
        case "switch":
            if sensitiveDeviceKeywords.contains(where: { device.name.contains($0) }) {
                return true
            }
            if rooms.values.contains(device.entity) { return false }
            if device.name.contains("灯") || device.name.contains("开关") { return false }
            return true
        default:
            return true
        }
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
        memberRole: FamilyRole = .owner,
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) -> ExecutionDecision {
        guard !steps.isEmpty else {
            return .allow(risk: .readOnly, resolvedHome: [])
        }
        // 1. High-risk irreversible Mac operations (shutdown/restart/sleep/force-quit/delete-file/desktop-write):
        //    NEVER allowed for restricted roles or in compatible mode; ALWAYS require confirmation elsewhere.
        if steps.contains(where: { $0.action.isMacDangerous }) {
            guard steps.allSatisfy(\.valid) else {
                return .deny(message: "刚才没太听明白具体怎么操作，麻烦再说一遍。")
            }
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

        // 2. Multi-step visual+AX desktop agent (`desktopAgent`): unified across Standard, Realtime, and Compatible
        //    paths with role guardrails (`child`/`guest` hard block) and `desktopEnabled` requirement.
        if steps.contains(where: { $0.action.isDesktopAgent }) {
            guard steps.count == 1, steps.allSatisfy(\.valid) else {
                return .deny(message: "桌面多步操控请单独说清楚目标。")
            }
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            guard desktopEnabled else {
                return .deny(message: "请先在 Mac 控制台开启「桌面控制」。")
            }
            return .allow(risk: .highRiskWrite, resolvedHome: [])
        }

        // 2a. Legacy desktop GUI actions: blocked for restricted roles and in compatible mode; gated by desktopEnabled elsewhere.
        if steps.contains(where: { $0.action.desktop }) {
            guard steps.allSatisfy(\.valid) else {
                return .deny(message: "刚才没太听明白具体怎么操作，麻烦再说一遍。")
            }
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

        // 2b. Household actions: code-level device scope verification + configurable confirmation policy.
        //    Check household actions before generic `steps.allSatisfy(\.valid)` so sensor write refusals and
        //    out-of-range climate temperature rejections produce domain-specific Chinese explanations.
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
                let matchedDevices = resolveTargets(
                    rawTarget,
                    in: allowedPool,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
                guard !matchedDevices.isEmpty else {
                    let label = rawTarget.isEmpty ? "这台设备" : rawTarget
                    if restrictToBoundTargets {
                        return .deny(message: "还没绑定\(label)，暂时没法控制它。")
                    } else {
                        return .deny(message: "家里没找到\(label)，暂时没法控制它。")
                    }
                }
                var seenInStep = Set<String>()
                for device in matchedDevices {
                    guard seenInStep.insert(device.entity).inserted else { continue }
                    let normalizedCall = ToolCall(step.action, value: step.value, text: device.name, scope: step.scope)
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
            let hasSecurityRedLine = writeSteps.contains { step in
                let domain = step.device.entity.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
                return securityRedLineDomains.contains(domain)
            }
            let hasSensitive = hasSecurityRedLine || writeSteps.contains { isSensitiveDevice($0.device, rooms: rooms) }

            let needsConfirmation: Bool
            switch confirmationMode {
            case .autonomous:
                // Default trusted mode: single-device, batch reversible home controls, and regular scenes execute directly;
                // locks, alarms, valves, and sensitive switches ALWAYS require confirmation.
                needsConfirmation = hasSensitive
            case .highRiskOnly:
                needsConfirmation = isBatchWrite || hasScene || hasSensitive
            case .strict:
                needsConfirmation = true
            }

            if needsConfirmation {
                let prompt = confirmationPrompt(for: writeSteps)
                let confirmRisk: ExecutionRiskLevel = hasSecurityRedLine ? .irreversibleOrSensitive : .highRiskWrite
                return .requireConfirmation(risk: confirmRisk, prompt: prompt, resolvedHome: resolved)
            }

            let risk: ExecutionRiskLevel = (isBatchWrite || hasScene || hasSensitive) ? .highRiskWrite : .standardWrite
            return .allow(risk: risk, resolvedHome: resolved)
        }

        guard steps.allSatisfy(\.valid) else {
            return .deny(message: "刚才没太听明白具体怎么操作，麻烦再说一遍。")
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

        // 3c. Conversational assistant configuration (`assistant_config`):
        //     Strictly enforce role-based guardrails: `get_summary` is read-only & sanitized;
        //     all mutations deny `child` and `guest`; `set_policy` and `manage_member` require `.owner`.
        if steps.allSatisfy({ $0.action.isAssistantConfig }) {
            guard steps.count == 1, let only = steps.first,
                  let payload = try? AssistantConfigPayload.decode(from: only.text) else {
                return .deny(message: "修改助手配置请一次说清楚一项。")
            }
            if payload.action.isReadOnly {
                return .allow(risk: .readOnly, resolvedHome: [])
            }
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            if payload.action.requiresOwnerRole && memberRole != .owner {
                return .deny(message: "运行模式、安全策略、唤醒配置和成员权限只有家长主人可以修改哦。")
            }
            return .allow(risk: .lowRisk, resolvedHome: [])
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

        // 5b. Camera look, camera PTZ, family member profile & speaker announce (generic evaluate guardrail;
        //     dedicated `evaluateCameraLook` / `evaluateCameraPTZ` / `evaluateFamilyMember` / `evaluateSpeakerAnnounce`
        //     issue the compile-time approval tokens).
        if steps.allSatisfy({ $0.action.isCameraLook }) {
            guard steps.count == 1 else {
                return .deny(message: "查看摄像头画面请一次说一台。")
            }
            return .allow(risk: .readOnly, resolvedHome: [])
        }
        if steps.allSatisfy({ $0.action.isCameraPTZ }) {
            guard steps.count == 1, let only = steps.first,
                  let payload = try? CameraPTZPayload.decode(from: only.text) else {
                return .deny(message: "控制摄像头云台请一次说清楚一项操作。")
            }
            if payload.action.isWrite && memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            return .allow(risk: payload.action.isReadOnly ? .readOnly : .standardWrite, resolvedHome: [])
        }
        if steps.allSatisfy({ $0.action.isFamilyMember }) {
            guard steps.count == 1, let only = steps.first,
                  let payload = try? FamilyMemberPayload.decode(from: only.text) else {
                return .deny(message: "管理家庭成员档案请一次说清楚一项。")
            }
            if payload.action.isReadOnly {
                return .allow(risk: .readOnly, resolvedHome: [])
            }
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            return .allow(risk: .lowRisk, resolvedHome: [])
        }
        if steps.allSatisfy({ $0.action.isSpeakerAnnounce }) {
            if memberRole.isRestricted {
                return .deny(message: FamilyRole.restrictedActionPrompt)
            }
            guard steps.count == 1 else {
                return .deny(message: "音箱播报请一次说一条。")
            }
            return .allow(risk: .standardWrite, resolvedHome: [])
        }

        // 5c. Rich-media downlink delivery (`send_mac_screen`, `send_library_file`, `generate_image`).
        if steps.allSatisfy({ $0.action.isRichMediaDelivery }) {
            guard steps.count == 1, let only = steps.first else {
                return .deny(message: "发送截屏、发文件或画画请一次说一项。")
            }
            switch only.action {
            case .sendMacScreen, .sendLibraryFile, .macCanvas:
                if memberRole.isRestricted {
                    return .deny(message: FamilyRole.restrictedActionPrompt)
                }
                return .allow(risk: .readOnly, resolvedHome: [])
            case .generateImage:
                return .allow(risk: .lowRisk, resolvedHome: [])
            default:
                return .deny(message: "这个操作暂时不支持。")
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

    /// Permission gate for on-demand camera snapshot inspection (`camera_look`):
    /// - `owner` / `member`: allowed whenever `binding.canLook == true`.
    /// - `child` / `guest`: denied on privacy zones (`privacyZone == true`) and fail-closed unless
    ///   the owner explicitly enabled `allowRestrictedLook == true` on a public camera.
    public static func canInspectCamera(memberRole: FamilyRole, binding: CameraBinding) -> Bool {
        guard binding.canLook else { return false }
        if !memberRole.isRestricted { return true }
        return !binding.privacyZone && binding.allowRestrictedLook
    }

    private static let cameraLookSuppressionMarkers = [
        "别看", "不要看", "不用看", "先别看", "别拍", "不要拍", "不用拍",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "「", "」", "“", "”", "\""
    ]

    public static func isCameraLookSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        return cameraLookSuppressionMarkers.contains(where: compact.contains)
    }

    private static let richMediaSendSuppressionMarkers = [
        "先别", "别把", "不要把", "不用把", "千万别", "先不要", "先不用", "不必", "无需",
        "别发", "不要发", "不用发", "先别发", "别截", "不要截", "不用截", "先别截",
        "别画", "不要画", "不用画", "先别画", "别传", "不要传", "不用传", "先别传",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "「", "」", "“", "”", "\""
    ]

    public static func isRichMediaSendSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        return richMediaSendSuppressionMarkers.contains(where: compact.contains)
    }

    public enum RichMediaGateDecision: Equatable, Sendable {
        case allow
        case deny(message: String)
    }

    /// Permission & utterance guardrail for `send_mac_screen`:
    /// strictly `owner`/`member` only (`child`/`guest` hard-denied) and negation/quote suppressed.
    public static func evaluateSendMacScreen(
        utterance: String,
        memberRole: FamilyRole = .owner
    ) -> RichMediaGateDecision {
        guard canCaptureMacScreen(memberRole: memberRole) else {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        if isRichMediaSendSuppressedByUtterance(utterance) {
            return .deny(message: "好的，那我先不截屏发送。")
        }
        return .allow
    }

    /// Permission, utterance, and path-traversal guardrail for `send_library_file`:
    /// strictly `owner`/`member` only (`child`/`guest` hard-denied), negation/quote suppressed,
    /// and rejects `..` traversal / absolute paths before touching the filesystem.
    public static func evaluateSendLibraryFile(
        queryOrPath: String,
        utterance: String,
        memberRole: FamilyRole = .owner
    ) -> RichMediaGateDecision {
        guard !memberRole.isRestricted else {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        if isRichMediaSendSuppressedByUtterance(utterance) {
            return .deny(message: "好的，那我先不发送文件。")
        }
        let clean = queryOrPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return .deny(message: "请告诉我要发送哪个白名单文件。")
        }
        if clean.hasPrefix("/") || clean.hasPrefix("~") || LibrarySearchEngine.containsPathTraversal(clean) {
            return .deny(message: "文件路径包含越界访问或路径穿越，已安全拦截。")
        }
        return .allow
    }

    private static let canvasSuppressionMarkers = [
        "先别", "别把", "不要把", "不用把", "千万别", "先不要", "先不用", "不必", "无需",
        "别画", "不要画", "不用画", "别写", "不要写", "不用写", "别开", "不要开",
        "别关", "不要关", "不用关", "别显示", "不要显示", "别投", "不要投",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "「", "」", "“", "”", "\""
    ]

    public static func isCanvasSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        return canvasSuppressionMarkers.contains(where: compact.contains)
    }

    /// Permission, utterance-suppression, and schema guardrail for `mac_canvas` (`draw` / `show_last` / `close`).
    public static func evaluateMacCanvas(
        action: CanvasSketch.Action,
        spec: CanvasSketch.Spec?,
        utterance: String,
        memberRole: FamilyRole = .owner
    ) -> MacCanvasDecision {
        guard !memberRole.isRestricted else {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        let cleanUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanUtterance.isEmpty, isCanvasSuppressedByUtterance(cleanUtterance) {
            return .deny(message: "好的，那我先不动 Mac 画板。")
        }
        switch action {
        case .close, .showLast:
            return .allow(MacCanvasApproval(action: action, spec: nil, rawUtterance: cleanUtterance))
        case .draw:
            guard let spec else {
                return .deny(message: "请告诉我要在画板上画什么图形或写什么字。")
            }
            do {
                let validated = try spec.validated()
                return .allow(MacCanvasApproval(action: .draw, spec: validated, rawUtterance: cleanUtterance))
            } catch {
                return .deny(message: error.localizedDescription)
            }
        }
    }

    /// Policy & utterance guardrail for `generate_image`, issuing an internal `ImageGenerationRequest` token.
    public static func evaluateGenerateImage(
        prompt rawPrompt: String,
        size rawSize: String? = nil,
        quality rawQuality: String? = nil,
        model rawModel: String? = nil,
        utterance: String = "",
        memberRole: FamilyRole = .owner
    ) -> ImageGenerationDecision {
        let effectiveUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effectiveUtterance.isEmpty, isRichMediaSendSuppressedByUtterance(effectiveUtterance) {
            return .deny(message: "好的，那我先不画图。")
        }
        let stripped = String(rawPrompt.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else {
            return .deny(message: "请告诉我你想画什么内容。")
        }
        let boundedPrompt = String(stripped.prefix(500))
        let requestedSize = (rawSize ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedSize = ImageGenerationSettings.supportedSizes.contains(requestedSize)
            ? requestedSize
            : "1024x1024"
        let normalizedQualityAndModel = ImageGenerationSettings.normalizeCloudModelAndQuality(
            model: rawModel,
            quality: rawQuality
        )
        let normalizedQuality = normalizedQualityAndModel.quality
        let normalizedModel: String? = {
            guard let resolved = normalizedQualityAndModel.model, !resolved.isEmpty else {
                return nil
            }
            guard resolved.count <= 64,
                  !resolved.contains(where: \.isWhitespace),
                  !resolved.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            return resolved
        }()
        return .allow(ImageGenerationRequest(
            prompt: boundedPrompt,
            size: normalizedSize,
            quality: normalizedQuality,
            modelOverride: normalizedModel,
            rawUtterance: effectiveUtterance.isEmpty ? boundedPrompt : effectiveUtterance
        ))
    }

    /// Evaluates an on-demand camera look request and issues an internal `CameraResolvedLook` approval token.
    public static func evaluateCameraLook(
        cameraQuery: String,
        question: String,
        utterance: String,
        bindings: [CameraBinding],
        memberRole: FamilyRole = .owner,
        sendPhoto: Bool = false
    ) -> CameraLookDecision {
        if isCameraLookSuppressedByUtterance(utterance)
            || (sendPhoto && isRichMediaSendSuppressedByUtterance(utterance)) {
            return .deny(message: "好的，那我先不看摄像头画面。")
        }
        guard !bindings.isEmpty else {
            return .deny(message: "还没有配置家用摄像头，可以在 Mac 高级设置里添加摄像头网关与别名。")
        }
        guard let matched = CameraSettings.findBinding(cameraQuery, in: bindings) else {
            let names = bindings.map(\.alias).joined(separator: "、")
            let raw = cameraQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                return .deny(message: "家里有多台摄像头（\(names)），请告诉我要看哪一台。")
            }
            return .deny(message: "家里没找到「\(raw)」这台摄像头，目前可用的有：\(names)。")
        }
        guard matched.canLook else {
            return .deny(message: "「\(matched.alias)」当前未开启按需看图功能。")
        }
        guard canInspectCamera(memberRole: memberRole, binding: matched) else {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        let cleanQ = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQ = cleanQ.isEmpty ? "请帮我看看摄像头画面里现在是什么情况。" : String(cleanQ.prefix(200))
        return .allow(CameraResolvedLook(
            binding: matched,
            question: effectiveQ,
            rawUtterance: utterance.trimmingCharacters(in: .whitespacesAndNewlines),
            sendPhoto: sendPhoto
        ))
    }

    // MARK: - Camera PTZ Guardrails (`camera_ptz`)

    private static let cameraPTZSuppressionMarkers = [
        "别转", "不要转", "不用转", "先别转", "千万别转",
        "别动", "不要动", "不用动", "先别动",
        "别巡航", "不要巡航", "不用巡航", "先别巡航",
        "别校准", "不要校准", "不用校准", "先别校准",
        "别切", "不要切", "先别切", "别换", "不要换",
        "别旋转", "不要旋转", "先别旋转",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "假设", "「", "」", "“", "”", "\""
    ]

    private static let cameraPTZPureQuestionMarkers = [
        "能转吗", "能转动吗", "能旋转吗", "可以转吗", "可以转动吗", "可以旋转吗",
        "360度", "360°", "能不能转", "会不会转", "会转吗", "支持转动", "支持旋转",
        "支持云台", "有云台吗", "能左右转", "能上下转", "能抬头", "能低头",
        "怎么转", "如何转", "能巡航吗", "可以巡航吗", "支持巡航吗",
        "有哪些常看", "有什么常看", "常看位置有哪些", "常看点位有哪些", "有几个常看"
    ]

    private static let cameraPTZExplicitCommandVerbs = [
        "帮我开", "帮我关", "帮我停", "帮我切", "帮我转到", "帮我校准",
        "给我开", "给我切", "给我转到", "请开启", "请打开", "请停止", "请切换", "请校准",
        "开启巡航", "打开巡航", "开始巡航", "开启全景巡航", "打开全景巡航", "开始全景巡航",
        "开启定点巡航", "打开定点巡航", "开始定点巡航", "停止巡航", "关闭巡航", "结束巡航",
        "切到", "切换到", "转到", "转向", "看点位", "去点位", "复位校准", "云台校准"
    ]

    private static let cameraPTZCalibrateExplicitMarkers = [
        "云台校准", "复位校准", "校准"
    ]

    public static func isCameraPTZWriteSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if parseConfirmationIntent(raw) == .cancel {
            return true
        }
        return cameraPTZSuppressionMarkers.contains(where: compact.contains)
    }

    public static func isPureCameraPTZQuestionUtterance(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.lowercased().filter { !$0.isWhitespace }
        let compactNorm = normalized.lowercased().filter { !$0.isWhitespace }

        for candidate in [compactRaw, compactNorm] {
            if cameraPTZExplicitCommandVerbs.contains(where: candidate.contains) {
                return false
            }
        }
        for candidate in [compactRaw, compactNorm] {
            if cameraPTZPureQuestionMarkers.contains(where: candidate.contains) {
                return true
            }
        }
        return false
    }

    /// Evaluates a Home Assistant camera PTZ request and issues an internal `CameraResolvedPTZ` approval token.
    /// Enforces:
    /// 1. Restricted role block (`child`/`guest` strictly denied all PTZ writes -> 0 HA writes).
    /// 2. Negation / conditional / quote suppression -> 0 HA writes.
    /// 3. Pure capability/question utterances -> auto-downgrade to read-only `.status` (0 HA writes).
    /// 4. High-disturbance `calibrate` requires explicit "校准 / 云台校准 / 复位校准" in user's utterance.
    public static func evaluateCameraPTZ(
        cameraQuery: String,
        action: CameraPTZAction,
        preset: String? = nil,
        mode: String? = nil,
        utterance: String,
        bindings: [CameraBinding],
        memberRole: FamilyRole = .owner
    ) -> CameraPTZDecision {
        let cleanUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Restricted roles (`child`/`guest`) strictly denied all PTZ write operations.
        if memberRole.isRestricted && action.isWrite {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }

        // 2. Negation / conditional / quoted utterances -> 0 writes!
        if action.isWrite && isCameraPTZWriteSuppressedByUtterance(cleanUtterance) {
            return .deny(message: "好的，这次先不动摄像头云台。")
        }

        // 3. Resolve camera binding strictly against configured bindings.
        guard !bindings.isEmpty else {
            return .deny(message: "还没有配置家用摄像头，可以在 Mac 高级设置里添加摄像头。")
        }
        guard let matched = CameraSettings.findBinding(cameraQuery, in: bindings) else {
            let names = bindings.map(\.alias).joined(separator: "、")
            let raw = cameraQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                return .deny(message: "家里有多台摄像头（\(names)），请告诉我要操作哪一台。")
            }
            return .deny(message: "家里没找到「\(raw)」这台摄像头，目前可用的有：\(names)。")
        }

        // Restricted role read-only check respects privacy zones.
        if memberRole.isRestricted && matched.privacyZone {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }

        // 4. Pure capability / ability question (e.g. "摄像头能转吗？", "可以360度旋转吗？") -> auto-downgrade to read-only status!
        let isPureQuestion = isPureCameraPTZQuestionUtterance(cleanUtterance)
        if action.isWrite && isPureQuestion {
            return .allow(CameraResolvedPTZ(
                binding: matched,
                action: .status,
                preset: nil,
                mode: nil,
                rawUtterance: cleanUtterance,
                downgradedFromQuestion: true
            ))
        }

        // 5. High-disturbance `calibrate` requires explicit user utterance containing "校准 / 云台校准 / 复位校准".
        if action == .calibrate {
            let compact = cleanUtterance.filter { !$0.isWhitespace }
            guard cameraPTZCalibrateExplicitMarkers.contains(where: compact.contains) else {
                return .deny(message: "云台校准会让摄像头完整转动复位，仅在您明确说出「校准 / 云台校准 / 复位校准」时才会执行。")
            }
        }

        // 6. `goto_preset` requires a non-empty preset query (live existence is verified in HomeHub against fav_area).
        let cleanPreset = preset?.trimmingCharacters(in: .whitespacesAndNewlines)
        if action == .gotoPreset, (cleanPreset?.isEmpty ?? true) {
            return .deny(message: "请告诉我要切换到哪个常看位置（名称或编号）。")
        }

        let cleanMode = mode?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .allow(CameraResolvedPTZ(
            binding: matched,
            action: action,
            preset: (cleanPreset?.isEmpty == false) ? cleanPreset : nil,
            mode: (cleanMode?.isEmpty == false) ? cleanMode : nil,
            rawUtterance: cleanUtterance,
            downgradedFromQuestion: isPureQuestion
        ))
    }

    // MARK: - Family Member Profile Guardrails (`family_member`)

    private static let familyMemberWriteSuppressionMarkers = [
        "别改", "不要改", "不用改", "先别改", "别删", "不要删", "不用删", "先别删",
        "别切", "不要切", "不用切", "先别切", "别换", "不要换", "别加", "不要加",
        "别保存", "不要保存", "别记", "不要记", "先别记",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "假设", "「", "」", "“", "”", "\""
    ]

    private static let familyMemberPureQueryMarkers = [
        "家里有几个人", "有几位家庭成员", "有哪些家庭成员", "家庭成员有哪些",
        "登记了哪些", "成员列表", "谁的档案", "当前是谁", "现在是谁的身份",
        "我是什么角色", "查看家庭成员", "看看家庭成员"
    ]

    private static let familyMemberExplicitWriteMarkers = [
        "添加", "新增", "新建", "录入", "登记", "改成", "改为", "设为", "修改", "更新",
        "删除", "移除", "删掉", "切换成", "切换到", "切换为", "换回", "我是"
    ]

    public static func isFamilyMemberWriteSuppressedByUtterance(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if parseConfirmationIntent(raw) == .cancel {
            return true
        }
        return familyMemberWriteSuppressionMarkers.contains(where: compact.contains)
    }

    public static func isPureFamilyMemberQueryUtterance(_ raw: String) -> Bool {
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if familyMemberExplicitWriteMarkers.contains(where: compact.contains) {
            return false
        }
        return familyMemberPureQueryMarkers.contains(where: compact.contains)
    }

    /// Evaluates a conversational family member profile operation (`list` / `upsert` / `switch_active` / `delete`).
    /// Enforces strict anti-privilege-escalation guardrails:
    /// - Negation/conditional utterances -> 0 writes.
    /// - Pure query questions -> auto-downgrade to read-only `.list`.
    /// - Restricted roles (`child` / `guest`):
    ///   - Strictly forbidden from escalating self or others to `owner` / `member`.
    ///   - Strictly forbidden from switching active identity back to `owner` / `member` by voice.
    ///   - Strictly forbidden from modifying/deleting other members or enabling visual recognition.
    /// - Non-owner adults (`member`) cannot escalate anyone to `owner` or delete an `owner`.
    /// - Deleting the last remaining `owner` is strictly forbidden.
    public static func evaluateFamilyMember(
        payload: FamilyMemberPayload,
        utterance: String,
        activeRole: FamilyRole,
        activeMember: FamilyMember?,
        allMembers: [FamilyMember]
    ) -> FamilyMemberDecision {
        let cleanUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Read-only list is always safe (output itself is sanitized in Controller).
        if payload.action == .list {
            return .allow(FamilyMemberResolvedAction(
                action: .list,
                payload: payload,
                rawUtterance: cleanUtterance
            ))
        }

        // 2. Negation / conditional / quote suppression -> 0 writes!
        if isFamilyMemberWriteSuppressedByUtterance(cleanUtterance) {
            return .deny(message: "好的，这次先不修改家庭成员档案。")
        }

        // 3. Pure query questions (e.g. "家里有几个人？") -> downgrade to read-only `.list`!
        if isPureFamilyMemberQueryUtterance(cleanUtterance) {
            return .allow(FamilyMemberResolvedAction(
                action: .list,
                payload: FamilyMemberPayload(action: .list),
                rawUtterance: cleanUtterance,
                downgradedFromQuestion: true
            ))
        }

        let targetQuery = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matchedTarget: FamilyMember? = {
            guard !targetQuery.isEmpty else { return nil }
            if let exact = allMembers.first(where: { $0.name.caseInsensitiveCompare(targetQuery) == .orderedSame }) {
                return exact
            }
            return allMembers.first(where: { $0.matchesNameOrAlias(targetQuery) })
        }()
        let requestedRole = AssistantConfigPayload.parseFamilyRole(payload.role)

        switch payload.action {
        case .list:
            return .allow(FamilyMemberResolvedAction(action: .list, payload: payload, rawUtterance: cleanUtterance))

        case .switchActive:
            guard !targetQuery.isEmpty else {
                return .deny(message: "请告诉我要切换到哪位家庭成员的身份。")
            }
            // Restricted role (`child` / `guest`): strictly forbid switching back to `owner` or `member` by voice!
            if activeRole.isRestricted {
                if let matchedTarget {
                    if !matchedTarget.role.isRestricted {
                        return .deny(message: "当前为\(activeRole.shortLabel)身份，不能通过口令切回「\(matchedTarget.name)」（\(matchedTarget.role.shortLabel)），请由家长主人在 Mac 控制台或主人身份下切换。")
                    }
                } else {
                    // Even if target name looks like owner/parent ("爸爸"/"妈妈"/"主人"/"家长") or unknown, fail closed!
                    return .deny(message: "当前为\(activeRole.shortLabel)身份，不能通过口令切换至主人或未登记身份，请由家长主人在 Mac 控制台或主人身份下切换。")
                }
            }
            guard let target = matchedTarget else {
                let names = allMembers.map(\.name).joined(separator: "、")
                if names.isEmpty {
                    return .deny(message: "目前还没有登记家庭成员档案。")
                }
                return .deny(message: "家庭成员档案里没找到「\(targetQuery)」，目前已登记的有：\(names)。")
            }
            // Non-owner adult (`member`) also cannot voice-escalate to `owner`.
            if activeRole == .member && target.role == .owner {
                return .deny(message: "当前为普通成员身份，不能直接通过口令切换到家长主人身份，请在 Mac 控制台或主人设备上切换。")
            }
            return .allow(FamilyMemberResolvedAction(
                action: .switchActive,
                payload: payload,
                targetMember: target,
                resolvedRole: target.role,
                rawUtterance: cleanUtterance
            ))

        case .delete:
            if activeRole.isRestricted {
                return .deny(message: "当前为\(activeRole.shortLabel)身份，不能删除家庭成员档案，请由家长主人操作。")
            }
            guard !targetQuery.isEmpty else {
                return .deny(message: "请告诉我要移除哪位家庭成员。")
            }
            guard let target = matchedTarget else {
                return .deny(message: "家庭成员档案里没找到「\(targetQuery)」。")
            }
            if activeRole != .owner && target.role == .owner {
                return .deny(message: "只有家长主人可以管理主人档案。")
            }
            if target.role == .owner {
                let ownerCount = allMembers.filter { $0.role == .owner }.count
                if ownerCount <= 1 {
                    return .deny(message: "至少需要保留一位家长主人，不能删除最后一位主人档案。")
                }
            }
            return .allow(FamilyMemberResolvedAction(
                action: .delete,
                payload: payload,
                targetMember: target,
                resolvedRole: target.role,
                rawUtterance: cleanUtterance
            ))

        case .upsert:
            // Strict anti-privilege-escalation for `child` / `guest`:
            if activeRole.isRestricted {
                if let requestedRole, !requestedRole.isRestricted {
                    return .deny(message: "当前为\(activeRole.shortLabel)身份，不能将自己或他人提权为\(requestedRole.label)，请由家长主人在 Mac 控制台操作。")
                }
                if payload.visualRecognitionOptIn == true || !(payload.visualTraits?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                    return .deny(message: "当前为\(activeRole.shortLabel)身份，不能开启视觉识人或修改外貌特征，请由家长主人操作。")
                }
                // Restricted member cannot create or edit someone else's profile!
                let isTargetingSelf: Bool = {
                    guard let activeMember else { return false }
                    if targetQuery.isEmpty { return true }
                    if let matchedTarget { return matchedTarget.id == activeMember.id }
                    return activeMember.matchesNameOrAlias(targetQuery)
                }()
                guard isTargetingSelf, let selfProfile = activeMember else {
                    return .deny(message: "当前为\(activeRole.shortLabel)身份，不能新增或修改其他家庭成员的档案。")
                }
                return .allow(FamilyMemberResolvedAction(
                    action: .upsert,
                    payload: payload,
                    targetMember: selfProfile,
                    resolvedRole: selfProfile.role,
                    rawUtterance: cleanUtterance
                ))
            }

            // Non-owner adult (`member`) cannot escalate self or others to `.owner`, nor modify an `.owner` role.
            if activeRole == .member {
                if requestedRole == .owner {
                    return .deny(message: "只有家长主人可以设置或提权为家长主人身份。")
                }
                if let matchedTarget, matchedTarget.role == .owner, requestedRole != nil && requestedRole != .owner {
                    return .deny(message: "只有家长主人可以修改主人的角色权限。")
                }
            }

            let effectiveTarget = matchedTarget ?? (targetQuery.isEmpty ? activeMember : nil)
            if effectiveTarget == nil && targetQuery.isEmpty {
                return .deny(message: "请告诉我要新增或更新哪位家庭成员的档案。")
            }
            return .allow(FamilyMemberResolvedAction(
                action: .upsert,
                payload: payload,
                targetMember: effectiveTarget,
                resolvedRole: requestedRole,
                rawUtterance: cleanUtterance
            ))
        }
    }

    private static let broadcastSpeakerPhrases: Set<String> = [
        "all", "全屋", "全屋音箱", "全屋喇叭", "所有音箱", "全部音箱", "家里所有音箱", "家里全部音箱", "全屋广播", "广播"
    ]

    private static let defaultSpeakerTargetPhrases: Set<String> = [
        "默认", "默认音箱", "默认音响", "默认喇叭", "音箱", "音响", "喇叭",
        "家里音箱", "家里音响", "家中音箱", "家中音响", "default"
    ]

    private static let explicitDefaultSpeakerUtteranceMarkers: [String] = [
        "默认音箱", "默认音响", "默认喇叭", "用默认"
    ]

    /// Resolves one or more `media_player.*` announcement targets strictly against the active Home Assistant pool.
    /// When `defaultEntityID` is configured and the user asks for the default speaker (or leaves target empty),
    /// deterministically targets `defaultEntityID` and NEVER silently drifts to another speaker.
    public static func resolveAnnouncementSpeakers(
        targetQuery: String,
        in bindings: [HomeBinding],
        defaultEntityID: String = "",
        utterance: String = ""
    ) -> (targets: [HomeBinding], isBroadcast: Bool, error: String?) {
        let speakers = bindings.filter(\.isMediaPlayer)
        let cleanDefault = defaultEntityID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validDefaultEntity = cleanDefault.hasPrefix("media_player.") && HomeBinding.validID(cleanDefault)
            ? cleanDefault
            : nil

        let normalizedUtterance = SpokenChineseNormalizer.normalize(utterance).filter { !$0.isWhitespace }
        let utteranceExplicitlyRequestsDefault = explicitDefaultSpeakerUtteranceMarkers.contains {
            normalizedUtterance.contains($0)
        }

        var cleaned = SpokenChineseNormalizer.normalize(targetQuery)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        // Strip optional prompt annotations echoed by LLMs (e.g. "客厅影院（默认播报音箱）" -> "客厅影院").
        if let idx = cleaned.range(of: "（")?.lowerBound, cleaned.hasSuffix("）") {
            cleaned = String(cleaned[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let idx = cleaned.range(of: "(")?.lowerBound, cleaned.hasSuffix(")") {
            cleaned = String(cleaned[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let compact = cleaned.filter { !$0.isWhitespace }
        let lower = compact.lowercased()

        // Deterministic default speaker resolution:
        // If target is empty, a default-speaker phrase ("默认音箱"/"默认音响"/"default"), OR the user's own
        // utterance explicitly requested the default speaker, ALWAYS honor `defaultEntityID` when configured!
        if compact.isEmpty
            || defaultSpeakerTargetPhrases.contains(lower)
            || (utteranceExplicitlyRequestsDefault && validDefaultEntity != nil) {
            if let defaultID = validDefaultEntity {
                if let def = speakers.first(where: { $0.entity == defaultID }) {
                    return ([def], false, nil)
                }
                // Even if catalog has not discovered the default entity yet (or restrictToBoundTargets is on),
                // honor the owner's explicitly configured default speaker and NEVER drift to another speaker.
                return ([HomeBinding(name: "默认音箱", entity: defaultID)], false, nil)
            }
            if speakers.isEmpty {
                return ([], false, "家里还没有可用的播报音箱，请先连接 Home Assistant 并同步音箱设备。")
            }
            if speakers.count == 1, let only = speakers.first {
                return ([only], false, nil)
            }
            let names = speakers.map(\.name).joined(separator: "、")
            return ([], false, "家里有多台音箱（\(names)），请告诉我要在哪台播报，或在设置中指定默认播报音箱。")
        }

        guard !speakers.isEmpty else {
            return ([], false, "家里还没有可用的播报音箱，请先连接 Home Assistant 并同步音箱设备。")
        }

        if broadcastSpeakerPhrases.contains(lower) {
            return (speakers, speakers.count >= 2, nil)
        }

        if let exact = speakers.first(where: { $0.name == cleaned || $0.name.filter { !$0.isWhitespace } == compact }) {
            return ([exact], false, nil)
        }
        let withoutDe = compact.replacingOccurrences(of: "的", with: "")
        let withoutDeMatches = speakers.filter { $0.name.filter { !$0.isWhitespace } == withoutDe }
        if withoutDeMatches.count == 1 {
            return ([withoutDeMatches[0]], false, nil)
        }

        var stem = withoutDe
        for suffix in ["音箱", "音响", "喇叭", "播放器", "homepod"] where stem.lowercased().hasSuffix(suffix) && stem.count > suffix.count {
            stem.removeLast(suffix.count)
            break
        }
        if !stem.isEmpty {
            let prefixMatches = speakers.filter {
                let n = $0.name.filter { !$0.isWhitespace }.lowercased()
                return n == stem.lowercased() || n.hasPrefix(stem.lowercased()) || n.contains(stem.lowercased())
            }
            if prefixMatches.count == 1 {
                return ([prefixMatches[0]], false, nil)
            }
        }

        let names = speakers.map(\.name).joined(separator: "、")
        return ([], false, "家里没找到「\(cleaned)」这台播报音箱，目前可用的有：\(names)。")
    }

    private static let explicitSpeakerAnnounceIntentMarkers: [String] = [
        "广播", "播报", "博宝", "波报", "播包",
        "音箱", "音响", "喇叭", "homepod", "家庭影院", "客厅影院", "小爱",
        "喊一下", "喊一声", "喊大家", "喊人", "喊话",
        "叫一下", "叫一声", "叫大家", "叫人",
        "提醒大家", "通知大家", "全屋说", "全屋喊", "全屋通知", "全屋提醒",
        "外放", "公放", "大声喊",
        "在客厅说", "往客厅说", "对客厅说", "向客厅说", "跟客厅说", "给家里喊", "让音箱说"
    ]

    /// Returns `true` only when the user's own utterance explicitly asks for speaker/HomePod broadcast or calling people.
    /// Everyday Q&A, image/sketch casting, camera look, and playback failures return `false` so HomePod never hijacks replies.
    public static func hasExplicitSpeakerAnnounceIntent(
        _ utterance: String,
        speakerBindings: [HomeBinding] = []
    ) -> Bool {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.lowercased().filter { !$0.isWhitespace }
        let compactNorm = normalized.lowercased().filter { !$0.isWhitespace }
        for candidate in [compactRaw, compactNorm] {
            if explicitSpeakerAnnounceIntentMarkers.contains(where: candidate.contains) {
                return true
            }
        }
        // Also allow when the user explicitly names a bound `media_player.*` speaker alias in their utterance.
        let speakerAliases = speakerBindings
            .filter(\.isMediaPlayer)
            .map { $0.name.lowercased().filter { !$0.isWhitespace } }
            .filter { $0.count >= 2 }
        for alias in speakerAliases {
            if compactRaw.contains(alias) || compactNorm.contains(alias) {
                return true
            }
        }
        return false
    }

    /// Evaluates an HA `media_player` TTS announcement request and issues an internal `SpeakerResolvedAnnouncement` token.
    /// Enforces role guardrails (`child`/`guest` hard-denied), utterance negation suppression, explicit broadcast intent
    /// (or internal timer trigger), 80-char hard cap, strict `media_player.*` target whitelist, and confirmation escalation
    /// for quiet hours / multi-speaker broadcast.
    public static func evaluateSpeakerAnnounce(
        message rawMessage: String,
        targetQuery: String = "",
        utterance: String = "",
        bindings: [HomeBinding],
        discoveredBindings: [HomeBinding] = [],
        restrictToBoundTargets: Bool = false,
        defaultSpeakerEntityID: String = "",
        confirmationMode: ExecutionConfirmationMode = .defaultMode,
        quietHours: QuietHours = .default,
        now: Date = Date(),
        calendar: Calendar = .current,
        memberRole: FamilyRole = .owner,
        isTimerTriggered: Bool = false
    ) -> SpeakerAnnounceDecision {
        if memberRole.isRestricted {
            return .deny(message: FamilyRole.restrictedActionPrompt)
        }
        if !utterance.isEmpty, isWriteSuppressedByUtterance(utterance) {
            return .deny(message: "好的，这次先不通过音箱播报。")
        }

        let allowedPool = effectiveBindings(
            bound: bindings,
            discovered: discoveredBindings,
            restrictToBoundTargets: restrictToBoundTargets
        )

        if !isTimerTriggered && !hasExplicitSpeakerAnnounceIntent(utterance, speakerBindings: allowedPool) {
            return .deny(message: "当前回复将直接通过当前设备对话回答，未检测到明确的外放或音箱广播意图，已拦截音箱播报。")
        }

        let strippedScalars = rawMessage.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleanMessage = String(String.UnicodeScalarView(strippedScalars))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleanMessage.isEmpty else {
            return .deny(message: "请告诉我要播报什么内容。")
        }
        guard cleanMessage.count <= SpeakerAnnouncementSettings.maxMessageLength else {
            return .deny(message: "单次音箱播报最多支持 \(SpeakerAnnouncementSettings.maxMessageLength) 个字，麻烦精简一下再说。")
        }

        let resolution = resolveAnnouncementSpeakers(
            targetQuery: targetQuery,
            in: allowedPool,
            defaultEntityID: defaultSpeakerEntityID,
            utterance: utterance
        )
        if let error = resolution.error {
            return .deny(message: error)
        }

        let isQuiet = quietHours.isQuiet(at: now, calendar: calendar)
        let isBroadcast = resolution.isBroadcast
        let resolved = SpeakerResolvedAnnouncement(
            targets: resolution.targets,
            message: cleanMessage,
            isBroadcast: isBroadcast,
            isQuietHours: isQuiet
        )

        let escalated = isQuiet || isBroadcast
        let needsConfirmation = escalated || confirmationMode == .strict
        if needsConfirmation {
            let preview = cleanMessage.count > 24 ? String(cleanMessage.prefix(24)) + "…" : cleanMessage
            let reasonPrefix: String
            if isQuiet && isBroadcast {
                reasonPrefix = "现在是夜间静默时段，且会向全屋 \(resolved.targets.count) 台音箱（\(resolved.targetNamesSummary)）广播"
            } else if isQuiet {
                reasonPrefix = "现在是夜间静默时段，这会在「\(resolved.targetNamesSummary)」播报"
            } else if isBroadcast {
                reasonPrefix = "这会同时向 \(resolved.targets.count) 台音箱（\(resolved.targetNamesSummary)）广播"
            } else {
                reasonPrefix = "这会在「\(resolved.targetNamesSummary)」播报"
            }
            let prompt = "\(reasonPrefix)「\(preview)」，确认播报吗？"
            return .requireConfirmation(
                risk: escalated ? .highRiskWrite : .standardWrite,
                prompt: prompt,
                resolved: resolved
            )
        }

        return .allow(risk: .standardWrite, resolved: resolved)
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
