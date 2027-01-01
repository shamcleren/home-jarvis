import Foundation

public protocol TextPlanner: Sendable {
    func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]?) async throws -> Plan
    func plan(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String
    ) async throws -> Plan
    func planStreaming(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        onContentDelta: (@Sendable (String) async -> Void)?
    ) async throws -> Plan
}

extension TextPlanner {
    public func plan(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String
    ) async throws -> Plan {
        try await plan(text, context: context, state: state, mediaOnly: mediaOnly, fixtures: fixtures)
    }

    public func planStreaming(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        onContentDelta: (@Sendable (String) async -> Void)?
    ) async throws -> Plan {
        try await plan(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext
        )
    }
}

extension CloudBrain: TextPlanner {}

extension CompatibleBrain: TextPlanner {
    /// The read-only home query tool exposed when explicit home fixtures are supplied.
    public static let statusToolName = "home_status"
    /// The whitelisted home control tool exposed when explicit home fixtures are supplied.
    public static let homeControlToolName = "home_control"
    /// The restricted low-risk local media/volume tool exposed during compatible planning.
    public static let mediaToolName = "media_control"
    /// The low-risk local long-term memory tool shared across Local, Cloud, and Realtime modes.
    public static let memoryToolName = "memory"
    /// The low-risk Mac mini health query and whitelisted app launcher tool.
    public static let macControlToolName = "mac_control"
    /// The strictly read-only NAS and local family document/media search tool.
    public static let librarySearchToolName = "library_search"
    /// Compact household utility tool for local timers, shopping lists/memos, briefings, and compound scenes.
    public static let familyUtilityToolName = "family_utility"

    /// Household tools permitted in compatible mode (still subject to unified `ExecutionPolicy`
    /// whitelist verification, risk tiering, and high-risk confirmation).
    public static let allowedHomeTools: Set<Tool> = [
        .homeStatus, .homeOn, .homeOff, .homeBrightness, .homeScene
    ]

    /// Low-risk media playback and system-audio tools permitted in compatible mode.
    public static let allowedMediaTools: Set<Tool> = [
        .play, .pause, .seek, .nextTrack, .previousTrack,
        .systemVolume, .adjustSystemVolume, .muteSystem, .unmuteSystem
    ]

    /// Low-risk local memory operations permitted in compatible mode (pure local, no confirmation).
    public static let allowedMemoryTools: Set<Tool> = [
        .memoryRemember, .memoryRecall, .memoryForget
    ]

    /// Safe everyday Mac tools permitted in compatible mode (read-only status + whitelisted app launch).
    public static let allowedMacTools: Set<Tool> = [
        .macSystemStatus, .macOpenApp
    ]

    /// Read-only NAS/local library search tools permitted in compatible mode.
    public static let allowedLibraryTools: Set<Tool> = [
        .librarySearch
    ]

    /// Local household utilities (timers, lists/memos, briefings) and configurable compound scenes.
    public static let allowedFamilyUtilityTools: Set<Tool> = [
        .familyTimerAdd, .familyTimerList, .familyTimerCancel,
        .familyListAdd, .familyListRead, .familyListComplete, .familyListRemove, .familyListClearCompleted,
        .familyBriefing, .familySceneRun
    ]

    private static let homeControlActionNames = [
        "turn_on", "turn_off", "set_brightness", "dim", "brighten", "activate_scene"
    ]

    private static let mediaActionNames = [
        "pause", "play", "next", "previous", "seek",
        "set_volume", "adjust_volume", "mute", "unmute"
    ]

    private static let memoryActionNames = [
        "remember", "recall", "forget"
    ]

    private static let macControlActionNames = [
        "system_status", "open_app"
    ]

    private static let libraryCategoryNames = [
        "all", "media", "document"
    ]

    private static let familyUtilityActionNames = [
        "timer_add", "timer_list", "timer_cancel",
        "list_add", "list_read", "list_complete", "list_remove", "list_clear_completed",
        "briefing", "run_scene"
    ]

    private static let maxResponseBytes = 262_144
    private static let maxReplyLength = 180
    private static let maxQueryTargets = 6
    private static let probePrompt = "连接测试：请用简短中文回复“已就绪”，不要执行任何操作。"

    public func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]? = nil) async throws -> Plan {
        try await planInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: .default,
            memoryContext: "",
            allowTools: true
        )
    }

    public func plan(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]? = nil,
        persona: AssistantPersona = .default,
        memoryContext: String = ""
    ) async throws -> Plan {
        try await planInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext,
            allowTools: true
        )
    }

    public func planStreaming(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]? = nil,
        persona: AssistantPersona = .default,
        memoryContext: String = "",
        onContentDelta: (@Sendable (String) async -> Void)? = nil
    ) async throws -> Plan {
        try await planStreamingInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext,
            allowTools: true,
            onContentDelta: onContentDelta
        )
    }

    /// Verify basic Chinese chat connectivity using a synthetic request with no real context or tools.
    public func probe() async throws -> String {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let result = try await planInternal(
            Self.probePrompt,
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: nil,
            persona: .default,
            memoryContext: "",
            allowTools: false
        )
        try Task.checkCancellation()
        guard result.steps.isEmpty else {
            throw Problem.message("连接测试返回了意外动作，还没通过。")
        }
        let elapsed = start.duration(to: .now).components
        let ms = max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let preview = result.reply.count > 40 ? String(result.reply.prefix(40)) + "…" : result.reply
        return "对话测试通过 · \(model) · \(ms) ms · \(preview)"
    }

    /// Checks whether a single step satisfies the compatible-mode hard safety boundary.
    public static func isValidCompatibleStep(_ step: ToolCall) -> Bool {
        step.valid && (
            allowedHomeTools.contains(step.action)
            || allowedMediaTools.contains(step.action)
            || allowedMemoryTools.contains(step.action)
            || allowedMacTools.contains(step.action)
            || allowedLibraryTools.contains(step.action)
            || allowedFamilyUtilityTools.contains(step.action)
        )
    }

    /// Enforces the compatible-mode hard safety boundary on a parsed plan:
    /// empty, all `.homeStatus` (unique, <= 6), all home writes (unique, <= 6, scenes standalone),
    /// all low-risk media/volume actions, or a single local memory / safe Mac / library search / family utility action —
    /// never desktop GUI actions, never dangerous system ops, and never mixing categories.
    public static func validateCompatiblePlan(_ plan: Plan) throws -> Plan {
        guard !plan.steps.isEmpty else { return plan }
        guard plan.steps.count <= maxQueryTargets else {
            throw Problem.message("一次最多处理 \(maxQueryTargets) 项操作，请分次说。")
        }
        for step in plan.steps {
            guard step.valid else {
                throw Problem.message("刚才没太听明白具体怎么操作，麻烦再说一遍。")
            }
            if step.action.desktop {
                throw Problem.message("这边暂时还帮不了你直接操作电脑桌面。")
            }
            if step.action.isMacDangerous {
                throw Problem.message("这类高危系统操作当前不会自动执行。")
            }
            guard allowedHomeTools.contains(step.action)
                    || allowedMediaTools.contains(step.action)
                    || allowedMemoryTools.contains(step.action)
                    || allowedMacTools.contains(step.action)
                    || allowedLibraryTools.contains(step.action)
                    || allowedFamilyUtilityTools.contains(step.action) else {
                throw Problem.message("这个操作我暂时还办不到。")
            }
        }
        let hasHomeStatus = plan.steps.contains { $0.action == .homeStatus }
        let hasHomeWrite = plan.steps.contains { $0.action.household && $0.action != .homeStatus }
        let hasMedia = plan.steps.contains { allowedMediaTools.contains($0.action) }
        let hasMemory = plan.steps.contains { allowedMemoryTools.contains($0.action) }
        let hasMac = plan.steps.contains { allowedMacTools.contains($0.action) }
        let hasLibrary = plan.steps.contains { allowedLibraryTools.contains($0.action) }
        let hasFamily = plan.steps.contains { allowedFamilyUtilityTools.contains($0.action) }
        let categoryCount = [hasHomeStatus, hasHomeWrite, hasMedia, hasMemory, hasMac, hasLibrary, hasFamily].filter { $0 }.count
        guard categoryCount <= 1 else {
            throw Problem.message("请把查询、控制设备、媒体、本机操作、搜文件和家庭工具分开说。")
        }
        if (hasMemory || hasMac || hasLibrary || hasFamily) && plan.steps.count > 1 {
            throw Problem.message("这项操作请一次说一条。")
        }
        if hasHomeStatus || hasHomeWrite {
            let names = plan.steps.map(\.text)
            guard Set(names).count == names.count else {
                throw Problem.message("同一台设备说了好几次，我先没动，麻烦再说一遍。")
            }
            if plan.steps.contains(where: { $0.action == .homeScene }) && plan.steps.count > 1 {
                throw Problem.message("切换场景请单独说，不要和其他设备操作混在一起。")
            }
        }
        return plan
    }

    /// Identifies network/service-unreachable failures (never cancellations or model/protocol errors).
    public static func isConnectivityError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if error is POSIXError {
            return true
        }
        if let problem = error as? Problem, case .message(let text) = problem {
            if text.hasPrefix("无法连接兼容服务") || text.hasPrefix("连不上模型服务") { return true }
            if text.contains("HTTP 502") || text.contains("HTTP 503") || text.contains("HTTP 504") {
                return true
            }
        }
        return false
    }

    private func planInternal(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        allowTools: Bool
    ) async throws -> Plan {
        try Task.checkCancellation()
        guard !mediaOnly else {
            throw Problem.message("快捷指令入口只能控制媒体播放，请改用语音或文字直接跟我说。")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !Self.containsIllegalControlCharacter(trimmedText) else {
            throw Problem.message("没收到有效内容，请再说一遍。")
        }
        let allowedFixtures = allowTools ? try Self.normalizedFixtures(fixtures) : nil
        let body = try buildRequestBody(
            text: trimmedText,
            context: context,
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            allowTools: allowTools
        )

        let data: Data
        do {
            data = try await postChat(body)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch let posix as POSIXError {
            try Task.checkCancellation()
            _ = posix
            throw Problem.message("连不上模型服务，请检查一下地址和本地服务有没有开。")
        } catch {
            try Task.checkCancellation()
            throw Problem.message("刚才没连上模型服务，请稍后再试。")
        }

        try Task.checkCancellation()
        let plan = try Self.parseResponse(data, fixtures: allowedFixtures, allowTools: allowTools)
        let validated = try Self.validateCompatiblePlan(plan)
        return try validated.checked(mediaOnly: mediaOnly, desktop: false)
    }

    private func planStreamingInternal(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        allowTools: Bool,
        onContentDelta: (@Sendable (String) async -> Void)?
    ) async throws -> Plan {
        try Task.checkCancellation()
        guard !mediaOnly else {
            throw Problem.message("快捷指令入口只能控制媒体播放，请改用语音或文字直接跟我说。")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !Self.containsIllegalControlCharacter(trimmedText) else {
            throw Problem.message("没收到有效内容，请再说一遍。")
        }
        let allowedFixtures = allowTools ? try Self.normalizedFixtures(fixtures) : nil
        let body = try buildRequestBody(
            text: trimmedText,
            context: context,
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            allowTools: allowTools,
            stream: true
        )

        let events: AsyncThrowingStream<CompatibleStreamEvent, Error>
        do {
            events = try await streamChat(body)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch is POSIXError {
            try Task.checkCancellation()
            throw Problem.message("连不上模型服务，请检查一下地址和本地服务有没有开。")
        } catch {
            try Task.checkCancellation()
            throw Problem.message("刚才没连上模型服务，请稍后再试。")
        }

        struct ToolCallAccumulator {
            var id: String?
            var name: String = ""
            var arguments: String = ""
        }

        var accumulatedContent = ""
        var emittedVisibleContent = false
        var sawToolCall = false
        var toolCallsByIndex = [Int: ToolCallAccumulator]()
        var finishReason: String?

        do {
            for try await event in events {
                try Task.checkCancellation()
                switch event {
                case .toolCallDelta(let index, let id, let name, let argumentsDelta):
                    // Immediately mute spoken content emission once any tool_calls delta appears.
                    sawToolCall = true
                    var acc = toolCallsByIndex[index] ?? ToolCallAccumulator()
                    if let id, !id.isEmpty { acc.id = id }
                    if let name, !name.isEmpty, acc.name != name { acc.name += name }
                    if !argumentsDelta.isEmpty { acc.arguments += argumentsDelta }
                    toolCallsByIndex[index] = acc

                case .contentDelta(let delta):
                    guard !delta.isEmpty else { continue }
                    guard !Self.containsIllegalControlCharacter(delta) else {
                        throw Problem.message("模型刚才没回复清楚，请再试一次。")
                    }
                    accumulatedContent += delta
                    if !sawToolCall {
                        if emittedVisibleContent || !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            emittedVisibleContent = true
                            if let onContentDelta {
                                await onContentDelta(delta)
                            }
                        }
                    }

                case .fallbackContent(let fullText):
                    guard !fullText.isEmpty else { continue }
                    guard !Self.containsIllegalControlCharacter(fullText) else {
                        throw Problem.message("模型刚才没回复清楚，请再试一次。")
                    }
                    accumulatedContent += fullText

                case .finishReason(let reason):
                    if !reason.isEmpty {
                        finishReason = reason
                    }
                }
            }
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch is POSIXError {
            try Task.checkCancellation()
            throw Problem.message("连不上模型服务，请检查一下地址和本地服务有没有开。")
        } catch {
            try Task.checkCancellation()
            throw Problem.message("刚才没连上模型服务，请稍后再试。")
        }

        try Task.checkCancellation()

        var message: [String: Any] = ["role": "assistant"]
        if !accumulatedContent.isEmpty {
            message["content"] = accumulatedContent
        }
        if !toolCallsByIndex.isEmpty {
            let sortedIndices = toolCallsByIndex.keys.sorted()
            var assembledCalls = [[String: Any]]()
            assembledCalls.reserveCapacity(sortedIndices.count)
            for idx in sortedIndices {
                guard let acc = toolCallsByIndex[idx] else { continue }
                var callObj: [String: Any] = [
                    "type": "function",
                    "function": [
                        "name": acc.name,
                        "arguments": acc.arguments
                    ]
                ]
                if let id = acc.id {
                    callObj["id"] = id
                }
                assembledCalls.append(callObj)
            }
            message["tool_calls"] = assembledCalls
        }

        let effectiveFinishReason: String
        if let finishReason, !finishReason.isEmpty {
            effectiveFinishReason = finishReason
        } else if !toolCallsByIndex.isEmpty {
            effectiveFinishReason = "tool_calls"
        } else if !accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveFinishReason = "stop"
        } else {
            throw Problem.message("模型话没说完，我先没动，请再试一次。")
        }

        let plan = try Self.parseChoice(
            finishReason: effectiveFinishReason,
            message: message,
            fixtures: allowedFixtures,
            allowTools: allowTools
        )
        let validated = try Self.validateCompatiblePlan(plan)
        return try validated.checked(mediaOnly: mediaOnly, desktop: false)
    }

    // MARK: - Request Construction

    /// Byte-stable system prompt prefix shared across turns to maximize llama-server / Ollama prompt KV cache reuse.
    private static let probeSystemPrompt = """
    你是中文家庭助手，当前仅做连接测试与普通对话，无可用工具。直接用1句简短中文回答（≤25字），勿声称已执行操作。
    """

    private static let toolSystemBasePrefix = """
    调用工具必须使用标准 tool_calls，严禁在纯文本中输出工具名、参数或伪代码。
    硬规则：严禁编造不存在的家人、房间、楼层或设备状态；未调用工具前禁止猜测实时家居状态，更禁止未调用工具就回复“已打开/已关闭/已执行/已打开应用”。
    支持本机媒体与音量控制（\(mediaToolName)）、本机长期记忆读写（\(memoryToolName)：remember=记住偏好/习惯/家庭信息，recall=回忆或查询已记住的事，forget=忘掉指定记忆）、Mac mini 常用安全操作（\(macControlToolName)：system_status=查本机磁盘内存与服务状态，open_app=打开常用观影或系统应用）、只读搜索已添加的 NAS 影音与家庭文档（\(librarySearchToolName)），以及家庭日常工具与复合情景（\(familyUtilityToolName)：计时器/提醒、采购清单/待办/备忘、家居简报、执行自定义情景如看电影/晚安）。
    严禁执行关机、重启、删文件、任意命令或桌面点击；遇到这类要求直接用简短中文提醒暂不自动执行。
    若用户否定家居操作但同时要求媒体控制（如不关灯但暂停电影或调音量），忽略被否定的家居部分，只用 tool_calls 调用 \(mediaToolName)。
    纯否定、取消（算了/别动）、假设（如果/假如）、转述引用（他说/她说）时，严禁调用任何写操作或 \(memoryToolName) 的 remember，直接用简短自然中文口语回复。
    """

    private static let homeToolsSystemSuffix = """
    已开放家居查询（\(statusToolName)）与家居控制（\(homeControlToolName)），最多\(maxQueryTargets)项不重复。
    询问设备状态（如开着吗、亮着吗、关着吗、家里灯什么情况）必须调用 \(statusToolName)；明确要求开关灯、调亮度或切换场景时必须调用 \(homeControlToolName)，严禁只口头回复“已打开/已关闭”。
    只操作清单中已绑定的设备；未在清单中的设备绝不调用工具，也绝不声称已打开或已关闭，直接告知家里还没绑定这台设备。
    """

    private func buildRequestBody(
        text: String,
        context: [String],
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        allowTools: Bool,
        stream: Bool = false
    ) throws -> Data {
        let systemPrompt: String
        if !allowTools {
            systemPrompt = Self.probeSystemPrompt
        } else {
            var sections = [persona.systemPrefix(), Self.toolSystemBasePrefix]
            if let fixtures {
                let list = fixtures.map { "「\($0)」" }.joined(separator: "、")
                sections.append(Self.homeToolsSystemSuffix + "\n已绑定设备：\(list)。")
            }
            let cleanMemory = memoryContext.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanMemory.isEmpty {
                sections.append("本机长期记忆（跨模型共享，回答偏好与习惯时优先参考）：\n\(cleanMemory)")
            }
            systemPrompt = sections.joined(separator: "\n")
        }

        let cleanedContext = context
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.containsIllegalControlCharacter($0) }
            .suffix(4)
            .map { String($0.prefix(440)) }

        let userContent: String
        if cleanedContext.isEmpty {
            userContent = text
        } else {
            let history = cleanedContext.map { "- " + $0 }.joined(separator: "\n")
            userContent = "最近对话（已结束，仅供追问参考，不可重放）：\n\(history)\n\n当前输入：\n\(text)"
        }

        var payload: [String: Any] = [
            "model": model,
            "stream": stream,
            "temperature": allowTools ? 0.1 : 0.0,
            "max_tokens": allowTools ? maxTokens : min(maxTokens, 64),
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        if shouldSuppressReasoningEffort {
            payload["reasoning_effort"] = "none"
        }

        if allowTools {
            var tools: [[String: Any]] = []
            if let fixtures {
                let statusParameters: [String: Any] = [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["names"],
                    "properties": [
                        "names": [
                            "type": "array",
                            "minItems": 1,
                            "maxItems": Self.maxQueryTargets,
                            "items": [
                                "type": "string",
                                "enum": fixtures
                            ]
                        ]
                    ]
                ]
                tools.append([
                    "type": "function",
                    "function": [
                        "name": Self.statusToolName,
                        "description": "只读查询指定家庭设备当前状态，不修改设备。",
                        "parameters": statusParameters
                    ]
                ])

                let homeControlParameters: [String: Any] = [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["action", "target"],
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": Self.homeControlActionNames,
                            "description": "turn_on=打开，turn_off=关闭，set_brightness=设亮度(0-100)，dim=调暗，brighten=调亮，activate_scene=切换场景。"
                        ],
                        "target": [
                            "type": "string",
                            "enum": fixtures,
                            "description": "必须从已绑定设备清单中选择准确名称。"
                        ],
                        "brightness": [
                            "type": "integer",
                            "minimum": 0,
                            "maximum": 100,
                            "description": "可选，0到100；set_brightness 必填，dim/brighten 可省略。"
                        ]
                    ]
                ]
                tools.append([
                    "type": "function",
                    "function": [
                        "name": Self.homeControlToolName,
                        "description": "控制已绑定家庭设备（开关灯、调亮度或切换场景），不可控制未绑定设备或电脑桌面。",
                        "parameters": homeControlParameters
                    ]
                ])
            }
            let mediaParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": Self.mediaActionNames,
                        "description": "pause=暂停播放/暂停电影，play=继续播放/播放，next=下一首/下一集，previous=上一首/上一集，seek=快进/后退，set_volume=设音量(0-100)，adjust_volume=调音量，mute=静音，unmute=取消静音。"
                    ],
                    "value": [
                        "type": "integer",
                        "description": "seek必填(-3600..3600非0)；set_volume必填(0..100)；adjust_volume必填(-100..100非0)；其余省略或0。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.mediaToolName,
                    "description": "控制本机媒体播放与系统音量，不控制家居或桌面应用。",
                    "parameters": mediaParameters
                ]
            ])
            let memoryParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": Self.memoryActionNames,
                        "description": "remember=记住偏好/习惯/家庭信息，recall=回忆或检索记忆，forget=遗忘指定记忆。"
                    ],
                    "content": [
                        "type": "string",
                        "description": "remember 时必填，要记住的完整中文事实或偏好。"
                    ],
                    "query": [
                        "type": "string",
                        "description": "recall 或 forget 时的关键词；recall 留空可查看最近记忆。"
                    ],
                    "scope": [
                        "type": "string",
                        "description": "可选，作用域，默认「家庭」，也可填「个人」或成员名。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.memoryToolName,
                    "description": "读写本机长期记忆（跨模型共享）。仅在用户明确要求记住/回忆/忘掉时调用，否定/假设/引用句严禁调用 remember。",
                    "parameters": memoryParameters
                ]
            ])
            let macControlParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": Self.macControlActionNames,
                        "description": "system_status=只读查询 Mac mini 磁盘/内存/前台应用与服务健康；open_app=打开或切换常用白名单应用。"
                    ],
                    "app": [
                        "type": "string",
                        "description": "open_app 时必填，常用应用名如 Infuse、IINA、Safari、Chrome、音乐、电视、访达、系统设置。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.macControlToolName,
                    "description": "查询 Mac mini 运行状态，或安全打开/切换常用观影与系统应用。不支持关机、重启、删文件或命令行。",
                    "parameters": macControlParameters
                ]
            ])
            let librarySearchParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["query"],
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "要查找的电影名、文件关键词或文档内容关键词。"
                    ],
                    "category": [
                        "type": "string",
                        "enum": Self.libraryCategoryNames,
                        "description": "可选，all=全部，media=影音，document=文档。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.librarySearchToolName,
                    "description": "只读搜索用户在设置里添加的 NAS 或本机影音与家庭文档目录，自动屏蔽密钥与越界链接。",
                    "parameters": librarySearchParameters
                ]
            ])
            let familyUtilityParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": Self.familyUtilityActionNames,
                        "description": "timer_add=设提醒/倒计时，timer_list=查提醒，timer_cancel=取消提醒，list_add=加清单，list_read=查清单，list_complete=勾选完成，list_remove=删条目，list_clear_completed=清已完成，briefing=家庭简报，run_scene=执行复合情景。"
                    ],
                    "label": [
                        "type": "string",
                        "description": "提醒标签（如关火/喝水）、清单条目（可用顿号/和分隔多项）或情景名（如看电影/晚安）。"
                    ],
                    "duration_seconds": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": FamilyTimerStore.maxDurationSeconds,
                        "description": "仅 timer_add 必填，倒计时秒数（如 15 分钟为 900）。"
                    ],
                    "list_name": [
                        "type": "string",
                        "description": "可选列表名，默认采购清单，也可填待办、备忘或自定义。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.familyUtilityToolName,
                    "description": "本机家庭日常工具：管理提醒/计时器、采购清单与备忘录、播报家居简报，或触发自定义复合情景（看电影、晚安等）。",
                    "parameters": familyUtilityParameters
                ]
            ])
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }

        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            throw Problem.message("刚才没能准备好发给模型的请求，请稍后再试。")
        }
    }

    // MARK: - Response Parsing & Validation

    private struct StatusArguments: Decodable {
        let names: [String]
    }

    private struct HomeControlArguments: Decodable {
        let action: String
        let target: String
        let brightness: Int?
    }

    private struct MediaArguments: Decodable {
        let action: String
        let value: Int?
    }

    private struct MemoryArguments: Decodable {
        let action: String
        let content: String?
        let query: String?
        let scope: String?
    }

    private struct MacControlArguments: Decodable {
        let action: String
        let app: String?
    }

    private struct LibrarySearchArguments: Decodable {
        let query: String
        let category: String?
    }

    private struct FamilyUtilityArguments: Decodable {
        let action: String
        let label: String?
        let duration_seconds: Int?
        let list_name: String?
    }

    private static func parseResponse(_ data: Data, fixtures: [String]?, allowTools: Bool) throws -> Plan {
        guard !data.isEmpty, data.count < maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.message("模型刚才没回复清楚，我先没动，麻烦再说一遍。")
        }

        if let errorValue = root["error"], !(errorValue is NSNull) {
            throw Problem.message("模型服务这边出了点状况，请稍后再试。")
        }

        guard let choices = root["choices"] as? [[String: Any]], choices.count == 1 else {
            throw Problem.message("模型刚才没给出明确回复，请再试一次。")
        }

        let choice = choices[0]
        guard let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty else {
            throw Problem.message("模型话没说完，我先没动，请再试一次。")
        }
        guard let message = choice["message"] as? [String: Any],
              message["role"] as? String == "assistant" else {
            throw Problem.message("模型刚才没回复清楚，请再试一次。")
        }
        return try parseChoice(finishReason: finishReason, message: message, fixtures: fixtures, allowTools: allowTools)
    }

    private static func parseChoice(
        finishReason: String,
        message: [String: Any],
        fixtures: [String]?,
        allowTools: Bool
    ) throws -> Plan {
        if let refusal = message["refusal"], !(refusal is NSNull) {
            if let text = refusal as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Problem.message("这个请求模型没法处理，我先没动。")
            }
            if !(refusal is String) {
                throw Problem.message("模型刚才没回复清楚，请再试一次。")
            }
        }

        if let legacyCall = message["function_call"], !(legacyCall is NSNull) {
            throw Problem.message("模型返回了不支持的操作格式，我先没动。")
        }

        let rawToolCalls = try extractToolCalls(from: message)
        let contentReply = try extractOptionalReply(from: message)

        if let toolCalls = rawToolCalls {
            guard allowTools else {
                throw Problem.message("这次只是纯对话测试，不能执行操作。")
            }
            // OpenAI returns "tool_calls"; Ollama's OpenAI-compatible endpoint may report "stop".
            guard finishReason == "tool_calls" || finishReason == "stop" else {
                throw Problem.message("模型的操作指令没说完，我先没动。")
            }
            guard (1...maxQueryTargets).contains(toolCalls.count) else {
                throw Problem.message("一次最多处理 \(maxQueryTargets) 项操作，请分次说。")
            }
            if toolCalls.count == 1 {
                let (steps, fallbackReply) = try parseToolCall(toolCalls[0], allowedFixtures: fixtures)
                let reply = contentReply ?? fallbackReply
                return Plan(reply: reply, steps: steps)
            }
            // Multiple tool_calls in one turn are only allowed when all calls are `home_control`
            // (e.g. batch lighting write -> routed through unified high-risk confirmation).
            var steps = [ToolCall]()
            steps.reserveCapacity(toolCalls.count)
            for call in toolCalls {
                let name = (call["function"] as? [String: Any])?["name"] as? String
                guard name == homeControlToolName else {
                    throw Problem.message("请把多项不同的操作分开说。")
                }
                let (parsed, _) = try parseToolCall(call, allowedFixtures: fixtures)
                steps.append(contentsOf: parsed)
            }
            let reply = contentReply ?? defaultHomeControlReply(for: steps)
            return Plan(reply: reply, steps: steps)
        }

        // Plain assistant text path: never parse natural language into actions,
        // and never silently succeed when a reasoning model spent its budget in `reasoning` with empty `content`.
        guard finishReason == "stop" else {
            throw Problem.message("模型话没说完，请再试一次。")
        }
        guard let reply = contentReply else {
            throw Problem.message("模型刚才没说出有效内容，请再试一次。")
        }
        return Plan(reply: reply, steps: [])
    }

    private static func extractToolCalls(from message: [String: Any]) throws -> [[String: Any]]? {
        guard let value = message["tool_calls"], !(value is NSNull) else {
            return nil
        }
        guard let rawArray = value as? [Any] else {
            throw Problem.message("模型的操作指令没能识别，我先没动。")
        }
        if rawArray.isEmpty {
            return nil
        }
        var calls: [[String: Any]] = []
        calls.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard let dict = item as? [String: Any] else {
                throw Problem.message("模型的操作指令没能识别，我先没动。")
            }
            calls.append(dict)
        }
        return calls
    }

    private static func extractOptionalReply(from message: [String: Any]) throws -> String? {
        guard let value = message["content"], !(value is NSNull) else {
            return nil
        }
        guard let text = value as? String else {
            throw Problem.message("模型刚才没回复清楚，请再试一次。")
        }
        return try normalizeReply(text)
    }

    private static func parseToolCall(_ call: [String: Any], allowedFixtures: [String]?) throws -> ([ToolCall], String) {
        guard call["type"] as? String == "function",
              let function = call["function"] as? [String: Any],
              let name = function["name"] as? String else {
            throw Problem.message("模型的操作指令没能识别，我先没动。")
        }
        guard let argumentsText = function["arguments"] as? String else {
            throw Problem.message("刚才没太听明白具体怎么操作，麻烦再说一遍。")
        }
        switch name {
        case statusToolName:
            guard let allowedFixtures else {
                throw Problem.message("家里还没绑定可查询的设备。")
            }
            let names = try parseStatusArguments(argumentsText, allowedFixtures: allowedFixtures)
            return (names.map { ToolCall(.homeStatus, text: $0) }, defaultStatusReply(for: names))
        case homeControlToolName:
            let step = try parseHomeControlArguments(argumentsText, allowedFixtures: allowedFixtures ?? [])
            return ([step], defaultHomeControlReply(for: [step]))
        case mediaToolName:
            let step = try parseMediaArguments(argumentsText)
            return ([step], defaultMediaReply(for: step))
        case memoryToolName:
            let step = try parseMemoryArguments(argumentsText)
            return ([step], defaultMemoryReply(for: step))
        case macControlToolName:
            let step = try parseMacControlArguments(argumentsText)
            return ([step], defaultMacReply(for: step))
        case librarySearchToolName:
            let step = try parseLibrarySearchArguments(argumentsText)
            return ([step], defaultLibraryReply(for: step))
        case familyUtilityToolName:
            let step = try parseFamilyUtilityArguments(argumentsText)
            return ([step], defaultFamilyUtilityReply(for: step))
        default:
            throw Problem.message("这个操作我暂时还办不到。")
        }
    }

    private static func parseStatusArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> [String] {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys) == ["names"],
              let decoded = try? JSONDecoder().decode(StatusArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你要查哪台设备，麻烦再说一遍。")
        }
        let names = decoded.names
        guard (1...maxQueryTargets).contains(names.count) else {
            throw Problem.message("一次最多查 \(maxQueryTargets) 台设备。")
        }
        guard Set(names).count == names.count else {
            throw Problem.message("同一台设备重复说了，我先没查，麻烦再说一遍。")
        }
        let allowed = Set(allowedFixtures)
        for name in names where !allowed.contains(name) {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem.message("家里还没绑定\(label.isEmpty ? "这台设备" : label)，暂时查不到。")
        }
        return names
    }

    private static func parseHomeControlArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              rawObject["target"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "target", "brightness"]),
              let decoded = try? JSONDecoder().decode(HomeControlArguments.self, from: argumentsData) else {
            throw Problem.message("没太听明白要怎么控制这台设备，麻烦再说一遍。")
        }

        // Strict code-level whitelist check before constructing any write ToolCall.
        let target = decoded.target
        guard allowedFixtures.contains(target) else {
            let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem.message("家里还没绑定\(clean.isEmpty ? "这台设备" : clean)，暂时控制不了。")
        }

        let step: ToolCall
        switch decoded.action {
        case "turn_on":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("开灯指令没理顺，我先没动，请再说一遍。")
            }
            step = ToolCall(.homeOn, text: target)
        case "turn_off":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("关灯指令没理顺，我先没动，请再说一遍。")
            }
            step = ToolCall(.homeOff, text: target)
        case "set_brightness":
            guard let level = decoded.brightness, (0...100).contains(level) else {
                throw Problem.message("亮度要在 0 到 100 之间。")
            }
            step = level == 0 ? ToolCall(.homeOff, text: target) : ToolCall(.homeBrightness, value: level, text: target)
        case "dim":
            let level = decoded.brightness ?? 30
            guard (1...100).contains(level) else {
                throw Problem.message("亮度要在 1 到 100 之间。")
            }
            step = ToolCall(.homeBrightness, value: level, text: target)
        case "brighten":
            let level = decoded.brightness ?? 80
            guard (1...100).contains(level) else {
                throw Problem.message("亮度要在 1 到 100 之间。")
            }
            step = ToolCall(.homeBrightness, value: level, text: target)
        case "activate_scene":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("切换场景的指令没理顺，请再说一遍。")
            }
            step = ToolCall(.homeScene, text: target)
        default:
            throw Problem.message("这个家居动作我暂时还办不到。")
        }

        guard step.valid, allowedHomeTools.contains(step.action) else {
            throw Problem.message("刚才没太听明白具体怎么操作，麻烦再说一遍。")
        }
        return step
    }

    private static func parseMediaArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "value"]),
              let decoded = try? JSONDecoder().decode(MediaArguments.self, from: argumentsData) else {
            throw Problem.message("没太听明白要怎么调播放或音量，麻烦再说一遍。")
        }

        let step: ToolCall
        switch decoded.action {
        case "pause":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白要怎么调播放，麻烦再说一遍。")
            }
            step = ToolCall(.pause)
        case "play":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白要怎么调播放，麻烦再说一遍。")
            }
            step = ToolCall(.play)
        case "next":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白要怎么切歌，麻烦再说一遍。")
            }
            step = ToolCall(.nextTrack)
        case "previous":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白要怎么切歌，麻烦再说一遍。")
            }
            step = ToolCall(.previousTrack)
        case "mute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白静音要求，麻烦再说一遍。")
            }
            step = ToolCall(.muteSystem)
        case "unmute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("没太听明白取消静音要求，麻烦再说一遍。")
            }
            step = ToolCall(.unmuteSystem)
        case "seek":
            guard let seconds = decoded.value, (-3600...3600).contains(seconds), seconds != 0 else {
                throw Problem.message("快进或后退的秒数不太对，麻烦再说一遍。")
            }
            step = ToolCall(.seek, value: seconds)
        case "set_volume":
            guard let level = decoded.value, (0...100).contains(level) else {
                throw Problem.message("音量要在 0 到 100 之间。")
            }
            step = ToolCall(.systemVolume, value: level)
        case "adjust_volume":
            guard let delta = decoded.value, (-100...100).contains(delta), delta != 0 else {
                throw Problem.message("音量调幅不太对，麻烦再说一遍。")
            }
            step = ToolCall(.adjustSystemVolume, value: delta)
        default:
            throw Problem.message("这个媒体动作我暂时还办不到。")
        }
        guard step.valid, allowedMediaTools.contains(step.action) else {
            throw Problem.message("没太听明白要怎么调播放或音量，麻烦再说一遍。")
        }
        return step
    }

    private static func parseMemoryArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "content", "query", "scope"]),
              let decoded = try? JSONDecoder().decode(MemoryArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你要记住或忘掉什么，麻烦再说一遍。")
        }
        let cleanScope = decoded.scope?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeValue = (cleanScope?.isEmpty == false) ? String(cleanScope!.prefix(24)) : nil

        let step: ToolCall
        switch decoded.action {
        case "remember":
            let content = (decoded.content ?? decoded.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty, content.count <= 160, !containsIllegalControlCharacter(content) else {
                throw Problem.message("没听清你要记住什么，麻烦再说一遍。")
            }
            step = ToolCall(.memoryRemember, text: content, scope: scopeValue)
        case "recall":
            let query = (decoded.query ?? decoded.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.count <= 160, !containsIllegalControlCharacter(query) else {
                throw Problem.message("没听清你要查哪条记忆，麻烦再说一遍。")
            }
            step = ToolCall(.memoryRecall, text: query, scope: scopeValue)
        case "forget":
            let query = (decoded.query ?? decoded.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.count <= 160, !containsIllegalControlCharacter(query) else {
                throw Problem.message("没听清你要忘掉哪一条，麻烦再说一遍。")
            }
            step = ToolCall(.memoryForget, text: query, scope: scopeValue)
        default:
            throw Problem.message("这个记忆操作我暂时还办不到。")
        }
        guard step.valid, allowedMemoryTools.contains(step.action) else {
            throw Problem.message("没听清你要记住或忘掉什么，麻烦再说一遍。")
        }
        return step
    }

    private static func parseMacControlArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "app"]),
              let decoded = try? JSONDecoder().decode(MacControlArguments.self, from: argumentsData) else {
            throw Problem.message("没太听明白要在 Mac 上做什么，麻烦再说一遍。")
        }
        switch decoded.action {
        case "system_status":
            let extraApp = (decoded.app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard extraApp.isEmpty else {
                throw Problem.message("查本机状态不用指定应用，请再说一遍。")
            }
            return ToolCall(.macSystemStatus)
        case "open_app":
            let rawApp = (decoded.app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = try MacAppCatalog.resolve(rawApp)
            return ToolCall(.macOpenApp, text: resolved.canonicalName)
        default:
            throw Problem.message("这个本机操作当前不支持自动执行。")
        }
    }

    private static func parseLibrarySearchArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["query"] is String,
              Set(rawObject.keys).isSubset(of: ["query", "category"]),
              let decoded = try? JSONDecoder().decode(LibrarySearchArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你要找什么电影或文档，麻烦再说一遍。")
        }
        let query = decoded.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 120, !containsIllegalControlCharacter(query) else {
            throw Problem.message("没听清你要找什么电影或文档，麻烦再说一遍。")
        }
        guard !LibrarySearchEngine.containsPathTraversal(query) else {
            throw Problem.message("搜索词包含越界路径字符，已安全拦截。")
        }
        let categoryRaw = decoded.category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let categoryRaw, !categoryRaw.isEmpty, !libraryCategoryNames.contains(categoryRaw) {
            throw Problem.message("文件类型不太对，请再说一遍。")
        }
        let scope = (categoryRaw == nil || categoryRaw == "all" || categoryRaw?.isEmpty == true) ? nil : categoryRaw
        return ToolCall(.librarySearch, text: query, scope: scope)
    }

    private static func parseFamilyUtilityArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "label", "duration_seconds", "list_name"]),
              let decoded = try? JSONDecoder().decode(FamilyUtilityArguments.self, from: argumentsData) else {
            throw Problem.message("没太听明白要怎么处理提醒、清单或情景，麻烦再说一遍。")
        }
        let cleanLabel = (decoded.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanLabel.count <= 160, !containsIllegalControlCharacter(cleanLabel) else {
            throw Problem.message("内容格式不太对，麻烦再说一遍。")
        }
        let rawList = decoded.list_name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeValue: String? = {
            guard let rawList, !rawList.isEmpty else { return nil }
            guard rawList.count <= 24, !containsIllegalControlCharacter(rawList) else { return nil }
            return FamilyListStore.normalizeListName(rawList)
        }()

        let step: ToolCall
        switch decoded.action {
        case "timer_add":
            guard let seconds = decoded.duration_seconds,
                  (1...FamilyTimerStore.maxDurationSeconds).contains(seconds) else {
                throw Problem.message("没听清要定时多久，请告诉我具体分钟或秒数。")
            }
            step = ToolCall(.familyTimerAdd, value: seconds, text: cleanLabel.isEmpty ? "倒计时" : cleanLabel)
        case "timer_list":
            step = ToolCall(.familyTimerList)
        case "timer_cancel":
            step = ToolCall(.familyTimerCancel, text: cleanLabel)
        case "list_add":
            guard !cleanLabel.isEmpty else {
                throw Problem.message("没听清要加什么到清单，麻烦再说一遍。")
            }
            step = ToolCall(.familyListAdd, text: cleanLabel, scope: scopeValue)
        case "list_read":
            step = ToolCall(.familyListRead, scope: scopeValue)
        case "list_complete":
            guard !cleanLabel.isEmpty else {
                throw Problem.message("没听清哪一项完成了，麻烦再说一遍。")
            }
            step = ToolCall(.familyListComplete, text: cleanLabel, scope: scopeValue)
        case "list_remove":
            guard !cleanLabel.isEmpty else {
                throw Problem.message("没听清要删除哪一项，麻烦再说一遍。")
            }
            step = ToolCall(.familyListRemove, text: cleanLabel, scope: scopeValue)
        case "list_clear_completed":
            step = ToolCall(.familyListClearCompleted, scope: scopeValue)
        case "briefing":
            step = ToolCall(.familyBriefing)
        case "run_scene":
            guard !cleanLabel.isEmpty else {
                throw Problem.message("没听清要执行哪个情景模式，麻烦再说一遍。")
            }
            step = ToolCall(.familySceneRun, text: cleanLabel)
        default:
            throw Problem.message("这个家庭工具操作我暂时还办不到。")
        }

        guard step.valid, allowedFamilyUtilityTools.contains(step.action) else {
            throw Problem.message("没太听明白具体怎么操作，麻烦再说一遍。")
        }
        return step
    }

    private static func normalizedFixtures(_ fixtures: [String]?) throws -> [String]? {
        guard let fixtures, !fixtures.isEmpty else { return nil }
        var seen = Set<String>()
        var result = [String]()
        result.reserveCapacity(fixtures.count)
        for item in fixtures {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == item, item.count <= 200,
                  !item.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Problem.message("设备列表有点问题，请检查一下米家绑定。")
            }
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        result.sort()
        return result.isEmpty ? nil : result
    }

    private static func normalizeReply(_ raw: String) throws -> String? {
        guard !containsIllegalControlCharacter(raw) else {
            throw Problem.message("模型刚才没回复清楚，请再试一次。")
        }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxReplyLength {
            return collapsed
        }
        return String(collapsed.prefix(maxReplyLength - 1)) + "…"
    }

    private static func containsIllegalControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            guard CharacterSet.controlCharacters.contains(scalar) else { return false }
            return scalar != "\n" && scalar != "\r" && scalar != "\t"
        }
    }

    private static func defaultStatusReply(for names: [String]) -> String {
        let candidate: String
        if names.count == 1 {
            candidate = "我查一下「\(names[0])」的状态。"
        } else {
            let joined = names.map { "「\($0)」" }.joined(separator: "、")
            candidate = "我查一下\(joined)的状态。"
        }
        if candidate.count <= maxReplyLength {
            return candidate
        }
        return names.count == 1 ? "我查一下这台设备的状态。" : "我查一下这 \(names.count) 台设备的状态。"
    }

    private static func defaultHomeControlReply(for steps: [ToolCall]) -> String {
        guard let first = steps.first else { return "好的。" }
        if steps.count == 1 {
            switch first.action {
            case .homeOn: return "好的，我来打开\(first.text)。"
            case .homeOff: return "好的，我来关闭\(first.text)。"
            case .homeBrightness: return "好的，把\(first.text)亮度调到 \(first.value)%。"
            case .homeScene: return "好的，我来切换「\(first.text)」。"
            default: return "好的。"
            }
        }
        return "好的，我来处理这 \(steps.count) 台设备。"
    }

    private static func defaultMediaReply(for step: ToolCall) -> String {
        switch step.action {
        case .pause: return "好的，我帮你暂停播放。"
        case .play: return "好的，我帮你继续播放。"
        case .nextTrack: return "好的，切到下一首。"
        case .previousTrack: return "好的，切到上一首。"
        case .seek:
            return step.value > 0 ? "好的，快进 \(step.value) 秒。" : "好的，后退 \(abs(step.value)) 秒。"
        case .systemVolume: return "好的，把音量调到 \(step.value)%。"
        case .adjustSystemVolume:
            return step.value > 0 ? "好的，把音量调高 \(step.value)%。" : "好的，把音量调低 \(abs(step.value))%。"
        case .muteSystem: return "好的，已设为静音。"
        case .unmuteSystem: return "好的，已取消静音。"
        default: return "好的。"
        }
    }

    private static func defaultMemoryReply(for step: ToolCall) -> String {
        switch step.action {
        case .memoryRemember: return "好，记住了。"
        case .memoryRecall: return "我帮你翻一下本机记忆。"
        case .memoryForget: return "好，这条我帮你在本地忘掉了。"
        default: return "好的。"
        }
    }

    private static func defaultMacReply(for step: ToolCall) -> String {
        switch step.action {
        case .macSystemStatus: return "我帮你看看 Mac mini 的运行状态。"
        case .macOpenApp: return "好的，我来打开\(step.text)。"
        default: return "好的。"
        }
    }

    private static func defaultLibraryReply(for step: ToolCall) -> String {
        "我帮你在已添加的目录里找找「\(step.text)」。"
    }

    private static func defaultFamilyUtilityReply(for step: ToolCall) -> String {
        switch step.action {
        case .familyTimerAdd:
            return "好的，帮你设个「\(step.text)」提醒，\(FamilyTimerStore.formatDuration(step.value))后叫你。"
        case .familyTimerList:
            return "我帮你看看正在进行的提醒。"
        case .familyTimerCancel:
            return step.text.isEmpty ? "好的，我来取消提醒。" : "好的，我来取消「\(step.text)」提醒。"
        case .familyListAdd:
            return "好的，帮你记到\(step.scope ?? FamilyListStore.defaultListName)里。"
        case .familyListRead:
            return "我帮你看看\(step.scope ?? FamilyListStore.defaultListName)。"
        case .familyListComplete:
            return "好的，帮你把「\(step.text)」划掉。"
        case .familyListRemove:
            return "好的，帮你从清单里删掉「\(step.text)」。"
        case .familyListClearCompleted:
            return "好的，帮你清理已完成的清单条目。"
        case .familyBriefing:
            return "我帮你汇总一下家里的情况。"
        case .familySceneRun:
            return "好的，我来执行「\(step.text)」情景。"
        default:
            return "好的。"
        }
    }
}
