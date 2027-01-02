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
    /// Conversational configuration tool for persona, family members, room aliases, policies, and routines.
    public static let assistantConfigToolName = "assistant_config"
    /// On-demand camera snapshot vision tool (only registered when cameras are configured).
    public static let cameraLookToolName = "camera_look"
    /// Generic Home Assistant camera PTZ tool (only registered when cameras are configured).
    public static let cameraPTZToolName = "camera_ptz"
    /// Conversational family member profile tool (`list` / `upsert` / `switch_active` / `delete`).
    public static let familyMemberToolName = "family_member"
    /// Home Assistant `media_player` TTS announcement tool (only registered when speakers are available).
    public static let speakerAnnounceToolName = "speaker_announce"
    /// Mac screenshot downlink delivery tool (registered when rich media delivery is enabled).
    public static let sendMacScreenToolName = "send_mac_screen"
    /// Whitelisted NAS / local library file downlink delivery tool (registered when library roots are configured).
    public static let sendLibraryFileToolName = "send_library_file"
    /// AI image generation downlink delivery tool (registered when cloud/local image generation is available).
    public static let generateImageToolName = "generate_image"
    /// Native Mac floating canvas tool (`draw` / `show_last` / `close`, offline CoreGraphics zero-cost).
    public static let macCanvasToolName = "mac_canvas"
    /// Multi-step visual + AX autonomous desktop control tool (ONLY registered when desktop control is enabled).
    public static let desktopAgentToolName = "desktop_agent"

    /// Optional rich-media downlink capability flags controlling conditional tool exposure
    /// so unconfigured setups preserve a 100% byte-identical KV cache prefix.
    public struct RichMediaCapabilities: Equatable, Sendable {
        public var canSendMacScreen: Bool
        public var canSendLibraryFile: Bool
        public var canGenerateImage: Bool
        public var canUseMacCanvas: Bool

        public static let none = RichMediaCapabilities(
            canSendMacScreen: false,
            canSendLibraryFile: false,
            canGenerateImage: false,
            canUseMacCanvas: false
        )

        public init(
            canSendMacScreen: Bool = false,
            canSendLibraryFile: Bool = false,
            canGenerateImage: Bool = false,
            canUseMacCanvas: Bool = false
        ) {
            self.canSendMacScreen = canSendMacScreen
            self.canSendLibraryFile = canSendLibraryFile
            self.canGenerateImage = canGenerateImage
            self.canUseMacCanvas = canUseMacCanvas
        }
    }

    /// Household tools permitted in compatible mode (still subject to unified `ExecutionPolicy`
    /// whitelist verification, risk tiering, and high-risk confirmation).
    public static let allowedHomeTools: Set<Tool> = [
        .homeStatus, .homeOn, .homeOff, .homeBrightness, .homeScene,
        .homeTemperature, .homeClimateMode, .homePosition, .homeStop,
        .homeFanSpeed, .homeMediaPlayPause, .homeMediaVolume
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

    /// Conversational assistant configuration operations (subject to owner/member role guardrails & audit logging).
    public static let allowedAssistantConfigTools: Set<Tool> = [
        .assistantConfig
    ]

    /// On-demand camera snapshot look, camera PTZ, family member profile & HA speaker announcement tools.
    public static let allowedCameraAndAnnounceTools: Set<Tool> = [
        .cameraLook, .cameraPTZ, .familyMember, .speakerAnnounce
    ]

    /// Rich-media downlink delivery & native Mac canvas tools.
    public static let allowedRichMediaTools: Set<Tool> = [
        .sendMacScreen, .sendLibraryFile, .generateImage, .macCanvas
    ]

    /// Policy-gated multi-step autonomous desktop tool (only allowed when desktop control is explicitly enabled).
    public static let allowedDesktopAgentTools: Set<Tool> = [
        .desktopAgent
    ]

    private static let homeControlActionNames = [
        "turn_on", "turn_off", "set_brightness", "dim", "brighten", "activate_scene",
        "set_temp", "set_mode", "set_pos", "stop", "set_speed", "media_play", "media_pause", "set_vol"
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

    private static let assistantConfigActionNames = AssistantConfigAction.allCases.map(\.rawValue)

    private static let maxResponseBytes = 262_144
    private static let maxReplyLength = 180
    public static let maxQueryTargets = HomeHub.maxBatchQueryTargets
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
            cameraAliases: [],
            speakerAliases: [],
            allowTools: true
        )
    }

    public func plan(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        cameraAliases: [String],
        speakerAliases: [String],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false
    ) async throws -> Plan {
        try await planInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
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
            cameraAliases: [],
            speakerAliases: [],
            allowTools: true,
            onContentDelta: onContentDelta
        )
    }

    public func planStreaming(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        cameraAliases: [String],
        speakerAliases: [String],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false,
        onContentDelta: (@Sendable (String) async -> Void)?
    ) async throws -> Plan {
        try await planStreamingInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
            allowTools: true,
            onContentDelta: onContentDelta
        )
    }

    /// Sends a lightweight 1-token prewarm request whose `system` prompt and `tools` schema are
    /// 100% byte-identical to `plan(...)` / `planStreaming(...)`, forcing local Ollama / llama-server
    /// to load the model and materialize the KV cache prefix before the user speaks.
    /// Never writes to conversation history, never parses or executes tool calls, and enforces `DataPolicy`.
    public func prewarmKVPrefix(
        fixtures: [String]?,
        persona: AssistantPersona = .default,
        memoryContext: String = "",
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false
    ) async throws {
        try Task.checkCancellation()
        let allowedFixtures = try Self.normalizedFixtures(fixtures)
        let body = try buildPrewarmRequestBody(
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled
        )
        _ = try await postChat(body)
    }

    /// Builds the exact JSON request payload used by `prewarmKVPrefix(...)` with byte-identical
    /// `system` message and `tools` array as `plan(...)` (`reasoning_effort: "none"`, `max_tokens: 1`).
    public func buildPrewarmRequestBody(
        fixtures: [String]?,
        persona: AssistantPersona = .default,
        memoryContext: String = "",
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false
    ) throws -> Data {
        let allowedFixtures = try Self.normalizedFixtures(fixtures)
        let (systemPrompt, tools) = Self.buildStableSystemAndTools(
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
            allowTools: true
        )
        var payload: [String: Any] = [
            "model": model,
            "stream": false,
            "temperature": 0.0,
            "max_tokens": 1,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": "ok"]
            ]
        ]
        if shouldSuppressReasoningEffort {
            payload["reasoning_effort"] = "none"
        }
        if let tools {
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }
        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            throw Problem.message("刚才没能准备好预热模型的请求，请稍后再试。")
        }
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
            || allowedAssistantConfigTools.contains(step.action)
            || allowedCameraAndAnnounceTools.contains(step.action)
            || allowedRichMediaTools.contains(step.action)
        )
    }

    /// Enforces the compatible-mode hard safety boundary on a parsed plan:
    /// empty, all `.homeStatus` (unique, <= 32), all home writes (unique, <= 32, scenes standalone),
    /// all low-risk media/volume actions, or a single local memory / safe Mac / library search / family utility / assistant config action —
    /// never desktop GUI actions, never dangerous system ops, and never mixing categories.
    public static func validateCompatiblePlan(_ plan: Plan, allowDesktopAgent: Bool = false) throws -> Plan {
        guard !plan.steps.isEmpty else { return plan }
        guard plan.steps.count <= maxQueryTargets else {
            throw Problem.message("一次最多处理 \(maxQueryTargets) 项操作，请分次说。")
        }
        for step in plan.steps {
            guard step.valid else {
                throw Problem.message("刚才没太听明白具体怎么操作，麻烦再说一遍。")
            }
            if step.action.isDesktopAgent {
                guard allowDesktopAgent else {
                    throw Problem.message("请先在 Mac 控制台开启「桌面控制」。")
                }
                continue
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
                    || allowedFamilyUtilityTools.contains(step.action)
                    || allowedAssistantConfigTools.contains(step.action)
                    || allowedCameraAndAnnounceTools.contains(step.action)
                    || allowedRichMediaTools.contains(step.action) else {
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
        let hasConfig = plan.steps.contains { allowedAssistantConfigTools.contains($0.action) }
        let hasCameraOrAnnounce = plan.steps.contains { allowedCameraAndAnnounceTools.contains($0.action) }
        let hasRichMedia = plan.steps.contains { allowedRichMediaTools.contains($0.action) }
        let hasDesktopAgent = plan.steps.contains { $0.action.isDesktopAgent }
        let categoryCount = [hasHomeStatus, hasHomeWrite, hasMedia, hasMemory, hasMac, hasLibrary, hasFamily, hasConfig, hasCameraOrAnnounce, hasRichMedia, hasDesktopAgent].filter { $0 }.count
        guard categoryCount <= 1 else {
            throw Problem.message("请把查询、控制设备、媒体、本机操作、搜文件、家庭工具、摄像头播报、富媒体发送、桌面操控和配置分开说。")
        }
        if (hasMemory || hasMac || hasLibrary || hasFamily || hasConfig || hasCameraOrAnnounce || hasRichMedia || hasDesktopAgent) && plan.steps.count > 1 {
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
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false,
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
            state: state,
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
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
        let validated = try Self.validateCompatiblePlan(plan, allowDesktopAgent: desktopControlEnabled)
        return try validated.checked(mediaOnly: mediaOnly, desktop: desktopControlEnabled)
    }

    private func planStreamingInternal(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false,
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
            state: state,
            fixtures: allowedFixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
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
        let validated = try Self.validateCompatiblePlan(plan, allowDesktopAgent: desktopControlEnabled)
        return try validated.checked(mediaOnly: mediaOnly, desktop: desktopControlEnabled)
    }

    // MARK: - Request Construction

    /// Byte-stable system prompt prefix shared across turns to maximize llama-server / Ollama prompt KV cache reuse.
    private static let probeSystemPrompt = """
    你是中文家庭助手，当前仅做连接测试与普通对话，无可用工具。直接用1句简短中文回答（≤25字），勿声称已执行操作。
    """

    private static let toolSystemBasePrefix = """
    动作调tool_calls(媒体调\(mediaToolName))，禁空口声称已执行，否定/转述禁写。
    """

    private static let homeToolsSystemSuffix = """
    查(开着吗、亮着吗、关着吗)调\(statusToolName)，控家电调\(homeControlToolName)(targets)，限已绑定。
    """

    /// Compactly groups bound fixtures by room prefix so the inventory appears ONCE in the system prompt
    /// while remaining 100% deterministic for KV cache reuse.
    public static func compactFixtureInventory(_ fixtures: [String]) -> String {
        let groupOrder: [(label: String, prefixes: [String])] = [
            ("客厅", ["客厅"]),
            ("卧室", ["卧室", "主卧", "房间"]),
            ("衣帽间", ["衣帽间", "小房间"]),
            ("厨房", ["厨房"]),
            ("过道", ["过道", "走廊", "玄关"]),
            ("卫生间", ["卫生间", "浴室", "厕所"]),
            ("书房", ["书房"]),
            ("阳台", ["阳台"]),
            ("餐厅", ["餐厅"])
        ]
        var buckets = [String: [String]]()
        var others = [String]()
        for name in fixtures {
            let matched = groupOrder.first { group in
                group.prefixes.contains { prefix in
                    if group.label == "卧室" && (name.hasPrefix("小房间") || name.hasPrefix("衣帽间")) {
                        return false
                    }
                    return name.hasPrefix(prefix)
                }
            }
            if let matched {
                buckets[matched.label, default: []].append(name)
            } else {
                others.append(name)
            }
        }
        var parts = [String]()
        for group in groupOrder {
            if let items = buckets[group.label], !items.isEmpty {
                parts.append("\(group.label):\(items.joined(separator: "、"))")
            }
        }
        if !others.isEmpty {
            parts.append("其他:\(others.joined(separator: "、"))")
        }
        return parts.joined(separator: " | ")
    }

    /// Single source of truth for the byte-stable `system` prompt and `tools` schema shared across
    /// `prewarmKVPrefix(...)`, `plan(...)`, and `planStreaming(...)`.
    /// Dynamic turn data (live HA snapshots, conversation history, user utterance) MUST NEVER enter here.
    private static func buildStableSystemAndTools(
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false,
        allowTools: Bool
    ) -> (systemPrompt: String, tools: [[String: Any]]?) {
        guard allowTools else {
            return (Self.probeSystemPrompt, nil)
        }
        let cleanCameras = Array(Set(cameraAliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let cleanSpeakers = Array(Set(speakerAliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let cleanDefaultSpeaker = defaultSpeakerAlias?.trimmingCharacters(in: .whitespacesAndNewlines)

        var sections = [persona.systemPrefix(), Self.toolSystemBasePrefix]
        if let fixtures {
            sections.append(Self.homeToolsSystemSuffix + "\n已绑定设备：" + Self.compactFixtureInventory(fixtures))
        }
        if !cleanCameras.isEmpty {
            sections.append("你的「眼睛」是已接入的家用摄像头（\(cleanCameras.joined(separator: "、"))）：凡涉及看家里现场、现在怎么样、有没有人/都有谁在、茶几桌上有什么、门口快递等（即使没说「摄像头」），必须主动用眼睛调用\(cameraLookToolName)实拍查看，严禁瞎猜或改查灯敷衍。云台控制（查常看位置/切换常看位置/开启停止巡航/云台校准）调\(cameraPTZToolName)（问句仅查不写，不支持自由四向微调）。")
        }
        if familyMemberEnabled {
            sections.append("家庭成员档案：查询/新增更新成员称呼、关系、偏好习惯、文字外貌特征与视觉识人开关，或切换/删除成员调\(familyMemberToolName)（否定/问句禁写）。")
        }
        if !cleanSpeakers.isEmpty {
            let speakerLabels = cleanSpeakers.map { name -> String in
                if let def = cleanDefaultSpeaker, !def.isEmpty, name == def {
                    return "\(name)（默认播报音箱）"
                }
                return name
            }
            let mouthLabel = (cleanDefaultSpeaker?.isEmpty == false) ? "「\(cleanDefaultSpeaker!)」" : ""
            sections.append("你向空间/家人喊话的「嘴巴」是默认播报音箱\(mouthLabel)（可用：\(speakerLabels.joined(separator: "、"))）：凡涉及向客厅/房间播报、喊人、广播提醒，主动调\(speakerAnnounceToolName)喊话（说默认音箱或未指定时target留空，最多80字）；仅跟当前通话人一对一聊天仍直接语音回复，不要误广播。")
        }
        var mediaHints = [String]()
        if richMedia.canSendMacScreen {
            mediaHints.append("截屏发手机调\(sendMacScreenToolName)")
        }
        if richMedia.canSendLibraryFile {
            mediaHints.append("发白名单文件调\(sendLibraryFileToolName)")
        }
        if richMedia.canGenerateImage {
            mediaHints.append("写实画画或按摄像头画面艺术重绘调\(generateImageToolName)（上Mac画板填show_on_mac=true）")
        }
        if richMedia.canUseMacCanvas {
            mediaHints.append("简单几何/示意图/大字提醒调内置\(macCanvasToolName)（0ms，禁绕道开第三方画图软件）")
        }
        if !mediaHints.isEmpty {
            sections.append("富媒体下行：\(mediaHints.joined(separator: "，"))；否定/转述句严禁发送。")
        }
        if desktopControlEnabled {
            sections.append("多步桌面操控：在优酷/爱奇艺/哔哩哔哩/Safari/当前应用里看播放历史、搜片重播或点二级菜单时调\(desktopAgentToolName)（app留空=当前应用，严禁擅自切腾讯视频，搜索词只填干净关键词）。")
        }
        let cleanMemory = memoryContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanMemory.isEmpty {
            sections.append("本机记忆：\n\(cleanMemory)")
        }
        let systemPrompt = sections.joined(separator: "\n")

        var tools: [[String: Any]] = []
        if fixtures != nil {
            let statusParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["names"],
                "properties": [
                    "names": [
                        "type": "array",
                        "maxItems": Self.maxQueryTargets,
                        "items": ["type": "string"]
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.statusToolName,
                    "description": "查状态",
                    "parameters": statusParameters
                ]
            ])

            let homeControlParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": ["type": "string", "enum": Self.homeControlActionNames],
                    "target": ["type": "string"],
                    "targets": ["type": "array", "items": ["type": "string"]],
                    "value": ["type": "integer"],
                    "mode": ["type": "string"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.homeControlToolName,
                    "description": "控家电",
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
                    "description": "pause=暂停播放/暂停电影,play=继续播放/播放"
                ],
                "value": ["type": "integer"]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.mediaToolName,
                "description": "媒体/音量",
                "parameters": mediaParameters
            ]
        ])
        let memoryParameters: [String: Any] = [
            "type": "object",
            "required": ["action"],
            "properties": [
                "action": ["type": "string", "enum": Self.memoryActionNames],
                "content": ["type": "string"],
                "query": ["type": "string"],
                "scope": ["type": "string"]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.memoryToolName,
                "description": "记忆",
                "parameters": memoryParameters
            ]
        ])
        let macControlParameters: [String: Any] = [
            "type": "object",
            "required": ["action"],
            "properties": [
                "action": ["type": "string", "enum": Self.macControlActionNames],
                "app": ["type": "string"]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.macControlToolName,
                "description": "Mac",
                "parameters": macControlParameters
            ]
        ])
        let librarySearchParameters: [String: Any] = [
            "type": "object",
            "required": ["query"],
            "properties": [
                "query": ["type": "string"],
                "category": ["type": "string", "enum": Self.libraryCategoryNames]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.librarySearchToolName,
                "description": "搜资料",
                "parameters": librarySearchParameters
            ]
        ])
        let familyUtilityParameters: [String: Any] = [
            "type": "object",
            "required": ["action"],
            "properties": [
                "action": ["type": "string", "enum": Self.familyUtilityActionNames],
                "label": ["type": "string"],
                "duration_seconds": ["type": "integer"],
                "list_name": ["type": "string"]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.familyUtilityToolName,
                "description": "定时/清单",
                "parameters": familyUtilityParameters
            ]
        ])
        let activeConfigActions = AssistantConfigAction.allCases.compactMap { action -> String? in
            if action == .manageCamera && cleanCameras.isEmpty { return nil }
            if action == .setAnnouncementSpeaker && cleanSpeakers.isEmpty { return nil }
            if action == .setImageConfig && !richMedia.canGenerateImage { return nil }
            if action == .setCanvasMode && !richMedia.canUseMacCanvas { return nil }
            return action.rawValue
        }
        let assistantConfigParameters: [String: Any] = [
            "type": "object",
            "required": ["action"],
            "properties": [
                "action": ["type": "string", "enum": activeConfigActions],
                "name": ["type": "string"],
                "value": ["type": "string"],
                "room": ["type": "string"],
                "enabled": ["type": "boolean"],
                "items": ["type": "array", "items": ["type": "string"]]
            ]
        ]
        tools.append([
            "type": "function",
            "function": [
                "name": Self.assistantConfigToolName,
                "description": "改配置",
                "parameters": assistantConfigParameters
            ]
        ])
        if !cleanCameras.isEmpty {
            let cameraLookParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["question"],
                "properties": [
                    "camera": ["type": "string"],
                    "question": ["type": "string"],
                    "send_photo": ["type": "boolean", "description": "用户要求拍图/发照片到手机时填 true"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.cameraLookToolName,
                    "description": "按需看摄像头画面（含问房间现在怎么样/都有谁在/茶几桌上有啥/有没有人，或拍图发手机时 send_photo=true，严禁凭空猜测）",
                    "parameters": cameraLookParameters
                ]
            ])

            let cameraPTZParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "camera": ["type": "string"],
                    "action": ["type": "string", "enum": CameraPTZAction.allCases.map(\.rawValue)],
                    "preset": ["type": "string", "description": "goto_preset 时的常看位置名称或编号"],
                    "mode": ["type": "string", "description": "start_cruise 时的巡航模式（如全景巡航/定点巡航）"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.cameraPTZToolName,
                    "description": "通用摄像头云台控制（status/list_presets 只读查常看位置与巡航状态；goto_preset 切换已核验常看位置；start_cruise/stop_cruise 启停巡航；calibrate 仅显式说校准时触发）",
                    "parameters": cameraPTZParameters
                ]
            ])
        }
        if familyMemberEnabled {
            let familyMemberParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": ["type": "string", "enum": FamilyMemberAction.allCases.map(\.rawValue)],
                    "name": ["type": "string"],
                    "aliases": ["type": "array", "items": ["type": "string"]],
                    "relationship": ["type": "string"],
                    "role": ["type": "string", "enum": FamilyRole.allCases.map(\.rawValue)],
                    "preferences": ["type": "array", "items": ["type": "string"]],
                    "visual_traits": ["type": "string"],
                    "visual_recognition_opt_in": ["type": "boolean"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.familyMemberToolName,
                    "description": "管理家庭成员档案（list 查询；upsert 新增或更新称呼/关系/角色/偏好/纯文字外貌特征/视觉识人开关；switch_active 切换身份；delete 移除成员）",
                    "parameters": familyMemberParameters
                ]
            ])
        }
        if !cleanSpeakers.isEmpty {
            let speakerAnnounceParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["message"],
                "properties": [
                    "message": ["type": "string"],
                    "target": ["type": "string"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.speakerAnnounceToolName,
                    "description": "音箱语音播报（口语化1-2句，列举不超3项；说默认音箱或未指定时target留空）",
                    "parameters": speakerAnnounceParameters
                ]
            ])
        }
        if richMedia.canSendMacScreen {
            let sendMacScreenParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "reason": ["type": "string"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.sendMacScreenToolName,
                    "description": "截取 Mac 当前屏幕画面并直发到手机对话气泡",
                    "parameters": sendMacScreenParameters
                ]
            ])
        }
        if richMedia.canSendLibraryFile {
            let sendLibraryFileParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["query"],
                "properties": [
                    "query": ["type": "string"],
                    "relative_path": ["type": "string"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.sendLibraryFileToolName,
                    "description": "从白名单 NAS/本机目录发送文件卡片到手机（≤12MB，自动屏蔽密钥与越界路径）",
                    "parameters": sendLibraryFileParameters
                ]
            ])
        }
        if richMedia.canGenerateImage {
            let generateImageParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["prompt"],
                "properties": [
                    "prompt": ["type": "string"],
                    "size": ["type": "string", "enum": ImageGenerationSettings.supportedSizes],
                    "quality": ["type": "string", "enum": ImageGenerationSettings.supportedQualities],
                    "model": ["type": "string"],
                    "show_on_mac": ["type": "boolean", "description": "需要在Mac悬浮画板展示时填true"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.generateImageToolName,
                    "description": "AI 画画生成写实/艺术图片并发送到手机（需要展示在 Mac 画板时填 show_on_mac=true；支持可选 quality/model 覆写）",
                    "parameters": generateImageParameters
                ]
            ])
        }
        if richMedia.canUseMacCanvas {
            let macCanvasParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": ["type": "string", "enum": CanvasSketch.Action.allCases.map(\.rawValue)],
                    "title": ["type": "string"],
                    "body": ["type": "string"],
                    "theme": ["type": "string", "enum": CanvasSketch.Theme.allCases.map(\.rawValue)],
                    "shapes": [
                        "type": "array",
                        "items": ["type": "object"]
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.macCanvasToolName,
                    "description": "在 Mac 桌面轻量悬浮画板绘制矢量图形/大字提醒卡片、投屏最近图片或关闭画板（离线零延迟）",
                    "parameters": macCanvasParameters
                ]
            ])
        }
        if desktopControlEnabled {
            let desktopAgentParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["goal"],
                "properties": [
                    "goal": ["type": "string", "description": "要完成的多步桌面目标（如查看优酷播放历史、搜索《我们生活在南京》）"],
                    "app": ["type": "string", "description": "可选目标应用名（如优酷/Safari/哔哩哔哩），留空表示操作当前前台应用"],
                    "max_steps": ["type": "integer", "description": "可选最大步数（1-8，默认6）"]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.desktopAgentToolName,
                    "description": "多步视觉+AX树自主操控Mac桌面应用（点击二级菜单、搜索干净关键词、滚动与核验结果，严禁擅自切腾讯视频）",
                    "parameters": desktopAgentParameters
                ]
            ])
        }
        return (systemPrompt, tools)
    }

    private func buildRequestBody(
        text: String,
        context: [String],
        state: String = "",
        fixtures: [String]?,
        persona: AssistantPersona,
        memoryContext: String,
        cameraAliases: [String] = [],
        speakerAliases: [String] = [],
        defaultSpeakerAlias: String? = nil,
        richMedia: RichMediaCapabilities = .none,
        desktopControlEnabled: Bool = false,
        familyMemberEnabled: Bool = false,
        allowTools: Bool,
        stream: Bool = false
    ) throws -> Data {
        let (systemPrompt, tools) = Self.buildStableSystemAndTools(
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext,
            cameraAliases: cameraAliases,
            speakerAliases: speakerAliases,
            defaultSpeakerAlias: defaultSpeakerAlias,
            richMedia: richMedia,
            desktopControlEnabled: desktopControlEnabled,
            familyMemberEnabled: familyMemberEnabled,
            allowTools: allowTools
        )

        let cleanedContext = context
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.containsIllegalControlCharacter($0) }
            .suffix(4)
            .map { String($0.prefix(440)) }

        let cleanLiveState = state.trimmingCharacters(in: .whitespacesAndNewlines)
        let liveStateLine: String? = (cleanLiveState.hasPrefix("实时状态：") && !Self.containsIllegalControlCharacter(cleanLiveState))
            ? String(cleanLiveState.prefix(240))
            : nil

        // Dynamic live HA state is placed at the TAIL of the user message so the KV prefix stays maximal.
        var userParts = [String]()
        if !cleanedContext.isEmpty {
            let history = cleanedContext.map { "- " + $0 }.joined(separator: "\n")
            userParts.append("最近对话（供追问参考，勿重放）：\n\(history)")
        }
        let userContent: String
        if userParts.isEmpty && liveStateLine == nil {
            userContent = text
        } else {
            userParts.append("当前输入：\n\(text)")
            if let liveStateLine {
                userParts.append(liveStateLine)
            }
            userContent = userParts.joined(separator: "\n\n")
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

        if let tools {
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
        let target: String?
        let targets: [String]?
        let brightness: Int?
        let value: Int?
        let temperature: Int?
        let position: Int?
        let speed: Int?
        let volume: Int?
        let mode: String?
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

    private struct AssistantConfigArguments: Decodable {
        let action: String
        // Compact schema aliases
        let name: String?
        let title: String?
        let value: String?
        let device: String?
        let enabled: Bool?
        let items: [String]?
        // Explicit long-form keys (backwards compatible)
        let user_title: String?
        let assistant_name: String?
        let style: String?
        let custom_trait: String?
        let member_name: String?
        let role: String?
        let bind_current_device: Bool?
        let room: String?
        let device_name: String?
        let device_names: [String]?
        let alias_mode: String?
        let data_policy: String?
        let allow_lan: Bool?
        let allow_remote_in_local: Bool?
        let confirmation_mode: String?
        let wake_word_enabled: Bool?
        let wake_words: [String]?
        let voice_preset: String?
        let tts_enabled: Bool?
        let routine_name: String?
        let triggers: [String]?
        let routine_actions: [AssistantConfigRoutineAction]?
        let description: String?
        let camera_name: String?
        let privacy_zone: Bool?
        let speaker_name: String?
        let image_model: String?
        let image_size: String?
        let image_quality: String?
        let canvas_mode: String?
    }

    private struct CameraLookArguments: Decodable {
        let camera: String?
        let question: String?
        let send_photo: Bool?
    }

    private struct CameraPTZArguments: Decodable {
        let camera: String?
        let action: String
        let preset: String?
        let mode: String?
    }

    private struct FamilyMemberArguments: Decodable {
        let action: String
        let name: String?
        let aliases: [String]?
        let relationship: String?
        let role: String?
        let preferences: [String]?
        let visual_traits: String?
        let visual_recognition_opt_in: Bool?
    }

    private struct SpeakerAnnounceArguments: Decodable {
        let message: String
        let target: String?
    }

    private struct SendMacScreenArguments: Decodable {
        let reason: String?
    }

    private struct SendLibraryFileArguments: Decodable {
        let query: String?
        let relative_path: String?
    }

    private struct GenerateImageArguments: Decodable {
        let prompt: String
        let size: String?
        let quality: String?
        let model: String?
        let show_on_mac: Bool?
    }

    private struct MacCanvasArguments: Decodable {
        let action: String
        let title: String?
        let body: String?
        let theme: String?
        let shapes: [CanvasSketch.Shape]?
    }

    private struct DesktopAgentArguments: Decodable {
        let goal: String
        let app: String?
        let max_steps: Int?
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
            let steps = try parseHomeControlArguments(argumentsText, allowedFixtures: allowedFixtures ?? [])
            return (steps, defaultHomeControlReply(for: steps))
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
        case assistantConfigToolName:
            let step = try parseAssistantConfigArguments(argumentsText)
            return ([step], defaultAssistantConfigReply(for: step))
        case cameraLookToolName:
            let step = try parseCameraLookArguments(argumentsText)
            return ([step], defaultCameraLookReply(for: step))
        case cameraPTZToolName:
            let step = try parseCameraPTZArguments(argumentsText)
            return ([step], defaultCameraPTZReply(for: step))
        case familyMemberToolName:
            let step = try parseFamilyMemberArguments(argumentsText)
            return ([step], defaultFamilyMemberReply(for: step))
        case speakerAnnounceToolName:
            let step = try parseSpeakerAnnounceArguments(argumentsText)
            return ([step], defaultSpeakerAnnounceReply(for: step))
        case sendMacScreenToolName:
            let step = try parseSendMacScreenArguments(argumentsText)
            return ([step], "好的，我来截取 Mac 屏幕并发送给你。")
        case sendLibraryFileToolName:
            let step = try parseSendLibraryFileArguments(argumentsText)
            return ([step], "好的，我来查找并发送「\(step.text)」。")
        case generateImageToolName:
            let step = try parseGenerateImageArguments(argumentsText)
            return ([step], "好的，我来帮你画这张图。")
        case macCanvasToolName:
            let step = try parseMacCanvasArguments(argumentsText)
            let replyText: String = switch step.scope {
            case CanvasSketch.Action.close.rawValue: "好的，我来把 Mac 悬浮画板关掉。"
            case CanvasSketch.Action.showLast.rawValue: "好的，我来把刚才的图显示在 Mac 屏幕上。"
            default: "好的，我来在 Mac 悬浮画板上画好。"
            }
            return ([step], replyText)
        case desktopAgentToolName:
            let step = try parseDesktopAgentArguments(argumentsText)
            let appPrefix = step.scope.map { "在「\($0)」里" } ?? ""
            return ([step], "好，我帮你\(appPrefix)处理一下。")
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
        let rawNames = decoded.names
        guard (1...maxQueryTargets).contains(rawNames.count) else {
            throw Problem.message("一次最多查 \(maxQueryTargets) 台设备。")
        }
        guard Set(rawNames).count == rawNames.count else {
            throw Problem.message("同一台设备重复说了，我先没查，麻烦再说一遍。")
        }
        let allowedSet = Set(allowedFixtures)
        var resolvedNames = [String]()
        var seen = Set<String>()
        for raw in rawNames {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == raw, !raw.contains("「"), !raw.contains("」") else {
                throw Problem.message("家里还没绑定\(trimmed.isEmpty ? "这台设备" : trimmed)，暂时查不到。")
            }
            if allowedSet.contains(trimmed) {
                if seen.insert(trimmed).inserted {
                    resolvedNames.append(trimmed)
                }
                continue
            }
            let expanded = ExecutionPolicy.resolveTargetNames(trimmed, allowedNames: allowedFixtures)
            guard !expanded.isEmpty else {
                throw Problem.message("家里还没绑定\(trimmed)，暂时查不到。")
            }
            for item in expanded where seen.insert(item).inserted {
                resolvedNames.append(item)
            }
        }
        guard (1...maxQueryTargets).contains(resolvedNames.count) else {
            throw Problem.message("一次最多查 \(maxQueryTargets) 台设备。")
        }
        return resolvedNames
    }

    private static func parseHomeControlArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> [ToolCall] {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = [
            "action", "target", "targets", "brightness", "value",
            "temperature", "position", "speed", "volume", "mode"
        ]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(HomeControlArguments.self, from: argumentsData) else {
            throw Problem.message("没太听明白要怎么控制这台设备，麻烦再说一遍。")
        }

        var rawTargets = [String]()
        if let single = decoded.target?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
            rawTargets.append(single)
        }
        if let batch = decoded.targets {
            for item in batch {
                let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    rawTargets.append(clean)
                }
            }
        }
        guard !rawTargets.isEmpty else {
            throw Problem.message("没太听明白要控制哪台设备，麻烦再说一遍。")
        }

        // Strict code-level whitelist & room-aggregation check before constructing any write ToolCall.
        let allowedSet = Set(allowedFixtures)
        var resolvedTargets = [String]()
        var seen = Set<String>()
        for raw in rawTargets {
            if allowedSet.contains(raw) {
                if seen.insert(raw).inserted {
                    resolvedTargets.append(raw)
                }
                continue
            }
            let expanded = ExecutionPolicy.resolveTargetNames(raw, allowedNames: allowedFixtures)
            guard !expanded.isEmpty else {
                throw Problem.message("家里还没绑定\(raw)，暂时控制不了。")
            }
            for item in expanded where seen.insert(item).inserted {
                resolvedTargets.append(item)
            }
        }
        guard (1...maxQueryTargets).contains(resolvedTargets.count) else {
            throw Problem.message("一次最多控制 \(maxQueryTargets) 台设备，请分次说。")
        }

        if decoded.action == "activate_scene", resolvedTargets.count > 1 {
            throw Problem.message("切换场景请单独说，不要和其他设备操作混在一起。")
        }

        var steps = [ToolCall]()
        steps.reserveCapacity(resolvedTargets.count)
        for target in resolvedTargets {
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
                guard let level = decoded.brightness ?? decoded.value, (0...100).contains(level) else {
                    throw Problem.message("亮度要在 0 到 100 之间。")
                }
                step = level == 0 ? ToolCall(.homeOff, text: target) : ToolCall(.homeBrightness, value: level, text: target)
            case "dim":
                let level = decoded.brightness ?? decoded.value ?? 30
                guard (1...100).contains(level) else {
                    throw Problem.message("亮度要在 1 到 100 之间。")
                }
                step = ToolCall(.homeBrightness, value: level, text: target)
            case "brighten":
                let level = decoded.brightness ?? decoded.value ?? 80
                guard (1...100).contains(level) else {
                    throw Problem.message("亮度要在 1 到 100 之间。")
                }
                step = ToolCall(.homeBrightness, value: level, text: target)
            case "set_temp", "set_temperature":
                guard let temp = decoded.temperature ?? decoded.value else {
                    throw Problem.message("请说明要设定多少度（16 到 30°C）。")
                }
                guard (16...30).contains(temp) else {
                    throw Problem.message("空调温度仅支持 16 到 30°C，\(temp)°C 超出安全范围，已拒绝执行。")
                }
                step = ToolCall(.homeTemperature, value: temp, text: target)
            case "set_mode", "set_hvac_mode":
                guard let rawMode = decoded.mode, let mode = HomeBinding.parseClimateMode(rawMode) else {
                    throw Problem.message("空调模式支持制冷、制热、除湿、送风和自动。")
                }
                step = ToolCall(.homeClimateMode, text: target, scope: mode)
            case "set_pos", "set_position":
                guard let pos = decoded.position ?? decoded.value, (0...100).contains(pos) else {
                    throw Problem.message("窗帘位置要在 0 到 100 之间。")
                }
                step = ToolCall(.homePosition, value: pos, text: target)
            case "stop", "stop_cover":
                step = ToolCall(.homeStop, text: target)
            case "set_speed", "set_fan_speed":
                guard let speed = decoded.speed ?? decoded.value, (0...100).contains(speed) else {
                    throw Problem.message("风速要在 0 到 100 之间。")
                }
                step = ToolCall(.homeFanSpeed, value: speed, text: target)
            case "media_play":
                step = ToolCall(.homeMediaPlayPause, text: target, scope: "play")
            case "media_pause":
                step = ToolCall(.homeMediaPlayPause, text: target, scope: "pause")
            case "set_vol", "set_volume":
                guard let vol = decoded.volume ?? decoded.value, (0...100).contains(vol) else {
                    throw Problem.message("音量要在 0 到 100 之间。")
                }
                step = ToolCall(.homeMediaVolume, value: vol, text: target)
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
            steps.append(step)
        }
        return steps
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

    private static func parseAssistantConfigArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = [
            "action", "name", "title", "value", "device", "enabled", "items",
            "user_title", "assistant_name", "style", "custom_trait",
            "member_name", "role", "bind_current_device",
            "room", "device_name", "device_names", "alias_mode",
            "data_policy", "allow_lan", "allow_remote_in_local", "confirmation_mode", "wake_word_enabled", "wake_words",
            "voice_preset", "tts_enabled",
            "routine_name", "triggers", "routine_actions", "description",
            "camera_name", "privacy_zone", "speaker_name",
            "image_model", "image_size", "image_quality",
            "canvas_mode"
        ]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(AssistantConfigArguments.self, from: argumentsData),
              let action = AssistantConfigAction(rawValue: decoded.action) else {
            throw Problem.message("没太听明白要修改哪项设置，麻烦再说一遍。")
        }

        func cleanOpt(_ raw: String?, maxLen: Int = 80) throws -> String? {
            guard let raw else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard trimmed.count <= maxLen, !containsIllegalControlCharacter(trimmed) else {
                throw Problem.message("设置内容格式不太对，麻烦再说一遍。")
            }
            return trimmed
        }

        func cleanList(_ raw: [String]?, maxItems: Int = 12, maxLen: Int = 40) throws -> [String]? {
            guard let raw else { return nil }
            var out = [String]()
            for item in raw.prefix(maxItems) {
                if let c = try cleanOpt(item, maxLen: maxLen), !out.contains(c) {
                    out.append(c)
                }
            }
            return out.isEmpty ? nil : out
        }

        let resolvedUserTitle = decoded.user_title ?? (action == .setPersona ? decoded.title : nil)
        let resolvedAssistantName = decoded.assistant_name ?? (action == .setPersona ? decoded.name : nil)
        let resolvedStyle = decoded.style ?? (action == .setPersona ? decoded.value : nil)
        let resolvedMemberName = decoded.member_name ?? (action == .manageMember ? decoded.name : nil)
        let resolvedRole = decoded.role ?? (action == .manageMember ? decoded.value : nil)
        let resolvedBindCurrent = decoded.bind_current_device ?? (action == .manageMember ? decoded.enabled : nil)
        let resolvedDeviceName = decoded.device_name ?? (action == .bindRoomAlias ? (decoded.device ?? decoded.name) : nil)
        let resolvedDeviceNames = decoded.device_names ?? (action == .bindRoomAlias ? decoded.items : nil)

        var resolvedDataPolicy = decoded.data_policy
        var resolvedConfirmMode = decoded.confirmation_mode
        if action == .setPolicy, let compactVal = decoded.value {
            if resolvedDataPolicy == nil, AssistantConfigPayload.parseDataPolicy(compactVal) != nil {
                resolvedDataPolicy = compactVal
            } else if resolvedConfirmMode == nil {
                resolvedConfirmMode = compactVal
            }
        }
        let resolvedAllowLAN = decoded.allow_lan
        let resolvedAllowRemoteInLocal = decoded.allow_remote_in_local
        let resolvedWakeEnabled = decoded.wake_word_enabled ?? (action == .setPolicy ? decoded.enabled : nil)
        let resolvedWakeWords = decoded.wake_words ?? (action == .setPolicy ? decoded.items : nil)
        let resolvedVoicePreset = decoded.voice_preset ?? (action == .setVoice ? (decoded.value ?? decoded.name) : nil)
        let resolvedTTSEnabled = decoded.tts_enabled ?? (action == .setVoice ? decoded.enabled : nil)
        let resolvedRoutineName = decoded.routine_name ?? (action == .saveRoutine ? decoded.name : nil)
        let resolvedDescription = decoded.description ?? (action == .saveRoutine ? decoded.value : nil)
        let resolvedCameraName = decoded.camera_name ?? (action == .manageCamera ? decoded.name : nil)
        let resolvedPrivacyZone = decoded.privacy_zone ?? (action == .manageCamera ? decoded.enabled : nil)
        let resolvedSpeakerName = decoded.speaker_name ?? (action == .setAnnouncementSpeaker ? (decoded.name ?? decoded.value) : nil)
        var resolvedImageModel = decoded.image_model
        var resolvedImageSize = decoded.image_size
        var resolvedImageQuality = decoded.image_quality
        if action == .setImageConfig {
            let lowerName = decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowerName == "quality" || lowerName == "画质" || lowerName == "质量" {
                resolvedImageQuality = resolvedImageQuality ?? decoded.value
            } else if lowerName == "size" || lowerName == "尺寸" {
                resolvedImageSize = resolvedImageSize ?? decoded.value
            } else if resolvedImageModel == nil && resolvedImageQuality == nil && decoded.name == nil,
                      let rawVal = decoded.value, ImageGenerationSettings.parseQuality(rawVal) != nil {
                resolvedImageQuality = rawVal
            } else if resolvedImageModel == nil && resolvedImageSize == nil && decoded.name == nil,
                      let rawVal = decoded.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      ImageGenerationSettings.supportedSizes.contains(rawVal) {
                resolvedImageSize = rawVal
            } else if resolvedImageModel == nil {
                resolvedImageModel = decoded.name ?? decoded.value
            }
        }

        let payload = AssistantConfigPayload(
            action: action,
            userTitle: try cleanOpt(resolvedUserTitle, maxLen: AssistantPersona.maxUserTitleLength),
            assistantName: try cleanOpt(resolvedAssistantName, maxLen: AssistantPersona.maxNameLength),
            style: try cleanOpt(resolvedStyle, maxLen: 24),
            customTrait: try cleanOpt(decoded.custom_trait, maxLen: AssistantPersona.maxCustomTraitLength),
            memberName: try cleanOpt(resolvedMemberName, maxLen: 24),
            role: try cleanOpt(resolvedRole, maxLen: 24),
            bindCurrentDevice: resolvedBindCurrent,
            room: try cleanOpt(decoded.room, maxLen: 24),
            deviceName: try cleanOpt(resolvedDeviceName, maxLen: 40),
            deviceNames: try cleanList(resolvedDeviceNames, maxItems: 12, maxLen: 40),
            aliasMode: try cleanOpt(decoded.alias_mode, maxLen: 16),
            dataPolicy: try cleanOpt(resolvedDataPolicy, maxLen: 24),
            allowLAN: resolvedAllowLAN,
            allowRemoteInLocal: resolvedAllowRemoteInLocal,
            confirmationMode: try cleanOpt(resolvedConfirmMode, maxLen: 24),
            wakeWordEnabled: resolvedWakeEnabled,
            wakeWords: try cleanList(resolvedWakeWords, maxItems: 8, maxLen: 24),
            voicePreset: try cleanOpt(resolvedVoicePreset, maxLen: 48),
            ttsEnabled: resolvedTTSEnabled,
            routineName: try cleanOpt(resolvedRoutineName, maxLen: 32),
            triggers: try cleanList(decoded.triggers, maxItems: 8, maxLen: 24),
            routineActions: decoded.routine_actions,
            description: try cleanOpt(resolvedDescription, maxLen: 120),
            cameraName: try cleanOpt(resolvedCameraName, maxLen: 32),
            privacyZone: resolvedPrivacyZone,
            speakerName: try cleanOpt(resolvedSpeakerName, maxLen: 32),
            imageModel: try cleanOpt(resolvedImageModel, maxLen: 64),
            imageSize: try cleanOpt(resolvedImageSize, maxLen: 24),
            imageQuality: try cleanOpt(resolvedImageQuality, maxLen: 24),
            canvasMode: try cleanOpt(decoded.canvas_mode ?? (action == .setCanvasMode ? (decoded.value ?? decoded.name) : nil), maxLen: 32)
        )

        switch action {
        case .getSummary:
            break
        case .setPersona:
            guard payload.userTitle != nil || payload.assistantName != nil || payload.style != nil || payload.customTrait != nil else {
                throw Problem.message("请告诉我要修改什么称呼、名字或说话风格。")
            }
        case .manageMember:
            guard payload.memberName != nil || payload.bindCurrentDevice == true else {
                throw Problem.message("请告诉我要设置哪位家庭成员。")
            }
        case .bindRoomAlias:
            guard payload.room != nil, payload.deviceName != nil || !(payload.deviceNames?.isEmpty ?? true) else {
                throw Problem.message("请告诉我要把哪台设备归到哪个房间。")
            }
        case .setPolicy:
            guard payload.dataPolicy != nil || payload.allowLAN != nil || payload.allowRemoteInLocal != nil || payload.confirmationMode != nil || payload.wakeWordEnabled != nil || !(payload.wakeWords?.isEmpty ?? true) else {
                throw Problem.message("请告诉我要修改运行模式、确认策略还是唤醒词配置。")
            }
        case .setVoice:
            guard payload.voicePreset != nil || payload.ttsEnabled != nil else {
                throw Problem.message("请告诉我要切换哪种语音音色，或是否开启朗读。")
            }
        case .saveRoutine:
            guard payload.routineName != nil,
                  !(payload.routineActions?.isEmpty ?? true) || payload.description != nil else {
                throw Problem.message("请告诉我要保存的情景名称和具体动作。")
            }
        case .manageCamera:
            guard payload.cameraName != nil, payload.privacyZone != nil else {
                throw Problem.message("请告诉我要设置哪台摄像头的隐私区状态。")
            }
        case .setAnnouncementSpeaker:
            guard payload.speakerName != nil else {
                throw Problem.message("请告诉我要把哪台音箱设为默认播报音箱。")
            }
        case .setImageConfig:
            guard payload.imageModel != nil || payload.imageSize != nil || payload.imageQuality != nil else {
                throw Problem.message("请告诉我要切换哪个生图模型、画质档位或尺寸。")
            }
        case .setCanvasMode:
            guard payload.canvasMode != nil else {
                throw Problem.message("请告诉我要把 Mac 画板设为卡片模式还是全局透明模式。")
            }
        }

        let encoded = try payload.encodedText()
        let step = ToolCall(.assistantConfig, text: encoded, scope: action.rawValue)
        guard step.valid, allowedAssistantConfigTools.contains(step.action) else {
            throw Problem.message("设置参数没理顺，麻烦再说一遍。")
        }
        return step
    }

    private static func parseCameraLookArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["camera", "question", "send_photo"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(CameraLookArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你要看哪台摄像头，麻烦再说一遍。")
        }
        let camera = (decoded.camera ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let question = (decoded.question ?? "看看现在画面里是什么情况").trimmingCharacters(in: .whitespacesAndNewlines)
        let sendPhoto = decoded.send_photo == true
        guard camera.count <= 32, !containsIllegalControlCharacter(camera),
              !question.isEmpty, question.count <= 200, !containsIllegalControlCharacter(question) else {
            throw Problem.message("查看摄像头参数不太对，麻烦再说一遍。")
        }
        let step = ToolCall(.cameraLook, value: sendPhoto ? 1 : 0, text: question, scope: camera.isEmpty ? nil : camera)
        guard step.valid else {
            throw Problem.message("查看摄像头参数不太对，麻烦再说一遍。")
        }
        return step
    }

    private static func parseCameraPTZArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["camera", "action", "preset", "mode"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(CameraPTZArguments.self, from: argumentsData),
              let action = CameraPTZAction(rawValue: decoded.action.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Problem.message("没太听明白要怎么控制摄像头云台，麻烦再说一遍。")
        }
        let camera = decoded.camera?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = decoded.preset?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = decoded.mode?.trimmingCharacters(in: .whitespacesAndNewlines)
        for field in [camera, preset, mode].compactMap({ $0 }) {
            guard field.count <= 64, !containsIllegalControlCharacter(field) else {
                throw Problem.message("摄像头云台参数格式不太对，麻烦再说一遍。")
            }
        }
        let payload = CameraPTZPayload(
            camera: camera,
            action: action,
            preset: preset,
            mode: mode
        )
        let encoded = try payload.encodedText()
        let step = ToolCall(.cameraPTZ, value: 0, text: encoded, scope: action.rawValue)
        guard step.valid else {
            throw Problem.message("摄像头云台参数不太对，麻烦再说一遍。")
        }
        return step
    }

    private static func parseFamilyMemberArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = [
            "action", "name", "aliases", "relationship", "role",
            "preferences", "visual_traits", "visual_recognition_opt_in"
        ]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(FamilyMemberArguments.self, from: argumentsData),
              let action = FamilyMemberAction(rawValue: decoded.action.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Problem.message("没太听明白要怎么管理家庭成员档案，麻烦再说一遍。")
        }
        let payload = FamilyMemberPayload(
            action: action,
            name: decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines),
            aliases: decoded.aliases,
            relationship: decoded.relationship?.trimmingCharacters(in: .whitespacesAndNewlines),
            role: decoded.role?.trimmingCharacters(in: .whitespacesAndNewlines),
            preferences: decoded.preferences,
            visualTraits: decoded.visual_traits?.trimmingCharacters(in: .whitespacesAndNewlines),
            visualRecognitionOptIn: decoded.visual_recognition_opt_in
        )
        let encoded = try payload.encodedText()
        let step = ToolCall(.familyMember, value: 0, text: encoded, scope: action.rawValue)
        guard step.valid else {
            throw Problem.message("家庭成员档案参数不太对，麻烦再说一遍。")
        }
        return step
    }

    private static func parseSendMacScreenArguments(_ argumentsText: String) throws -> ToolCall {
        let trimmed = argumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "{}" {
            return ToolCall(.sendMacScreen)
        }
        let argumentsData = Data(trimmed.utf8)
        let allowedKeys: Set<String> = ["reason"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(SendMacScreenArguments.self, from: argumentsData) else {
            throw Problem.message("截屏参数格式不太对，请再说一遍。")
        }
        let cleanReason = (decoded.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanReason.count <= 120, !containsIllegalControlCharacter(cleanReason) else {
            throw Problem.message("截屏参数格式不太对，请再说一遍。")
        }
        return ToolCall(.sendMacScreen, value: 0, text: cleanReason)
    }

    private static func parseSendLibraryFileArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["query", "relative_path"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(SendLibraryFileArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你要发送哪个文件，麻烦再说一遍。")
        }
        let raw = (decoded.relative_path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                   ? decoded.relative_path! : (decoded.query ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 180, !containsIllegalControlCharacter(raw) else {
            throw Problem.message("没听清你要发送哪个文件，麻烦再说一遍。")
        }
        guard !raw.hasPrefix("/"), !raw.hasPrefix("~"), !LibrarySearchEngine.containsPathTraversal(raw) else {
            throw Problem.message("文件路径包含越界访问或路径穿越，已安全拦截。")
        }
        return ToolCall(.sendLibraryFile, value: 0, text: raw)
    }

    private static func parseGenerateImageArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["prompt", "size", "quality", "model", "show_on_mac"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["prompt"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(GenerateImageArguments.self, from: argumentsData) else {
            throw Problem.message("没听清你想画什么，麻烦再说一遍。")
        }
        let prompt = decoded.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, prompt.count <= 200, !containsIllegalControlCharacter(prompt) else {
            throw Problem.message("请用简短清晰的中文描述你想画的内容。")
        }
        let cleanSize = decoded.size?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedSize: String?
        if let cleanSize, !cleanSize.isEmpty {
            guard ImageGenerationSettings.supportedSizes.contains(cleanSize) else {
                throw Problem.message("画图尺寸支持 1024x1024、1024x1536、1536x1024 或 auto。")
            }
            resolvedSize = cleanSize
        } else {
            resolvedSize = nil
        }
        let resolvedQuality: String?
        if let rawQuality = decoded.quality?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuality.isEmpty {
            guard let parsed = ImageGenerationSettings.parseQuality(rawQuality) else {
                throw Problem.message("画图画质支持 low、medium、high 或 auto。")
            }
            resolvedQuality = parsed
        } else {
            resolvedQuality = nil
        }
        let resolvedModel: String?
        if let rawModel = decoded.model?.trimmingCharacters(in: .whitespacesAndNewlines), !rawModel.isEmpty {
            let alias = ImageGenerationSettings.resolveCloudModelAlias(rawModel)
            guard alias.count <= 64, !alias.contains(where: \.isWhitespace), !containsIllegalControlCharacter(alias) else {
                throw Problem.message("生图模型名称格式不太对，请重试。")
            }
            resolvedModel = alias
        } else {
            resolvedModel = nil
        }
        let encodedScope = ImageGenerationSettings.encodeToolScope(
            size: resolvedSize,
            quality: resolvedQuality,
            model: resolvedModel
        )
        return ToolCall(.generateImage, value: decoded.show_on_mac == true ? 1 : 0, text: prompt, scope: encodedScope)
    }

    private static func parseMacCanvasArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["action", "title", "body", "theme", "shapes"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              let rawAction = rawObject["action"] as? String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let action = CanvasSketch.Action(rawValue: rawAction) else {
            throw Problem.message("没太听明白要在 Mac 画板上做什么，麻烦再说一遍。")
        }
        switch action {
        case .close, .showLast:
            return ToolCall(.macCanvas, value: 0, text: "", scope: action.rawValue)
        case .draw:
            let lossy = CanvasSketch.Shape.decodeLossy(from: rawObject["shapes"])
            let spec = try CanvasSketch.Spec(
                title: rawObject["title"] as? String,
                body: rawObject["body"] as? String,
                theme: CanvasSketch.Theme.parse(rawObject["theme"] as? String),
                shapes: lossy.shapes
            ).validated()
            let json = try spec.encodedJSON()
            let step = ToolCall(.macCanvas, value: 0, text: json, scope: action.rawValue)
            guard step.valid else {
                throw Problem.message("画板内容过长，请精简后再试。")
            }
            return step
        }
    }

    private static func parseSpeakerAnnounceArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["message", "target"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["message"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(SpeakerAnnounceArguments.self, from: argumentsData) else {
            throw Problem.message("没听清要在音箱播报什么内容，麻烦再说一遍。")
        }
        let cleanMsg = decoded.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = (decoded.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMsg.isEmpty, !containsIllegalControlCharacter(cleanMsg),
              cleanTarget.count <= 32, !containsIllegalControlCharacter(cleanTarget) else {
            throw Problem.message("音箱播报内容格式不太对，麻烦再说一遍。")
        }
        guard cleanMsg.count <= SpeakerAnnouncementSettings.maxMessageLength else {
            throw Problem.message("单次音箱播报最多支持 \(SpeakerAnnouncementSettings.maxMessageLength) 个字，麻烦精简一下再说。")
        }
        let step = ToolCall(.speakerAnnounce, value: 0, text: cleanMsg, scope: cleanTarget.isEmpty ? nil : cleanTarget)
        guard step.valid else {
            throw Problem.message("音箱播报参数不太对，麻烦再说一遍。")
        }
        return step
    }

    private static func parseDesktopAgentArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        let allowedKeys: Set<String> = ["goal", "app", "max_steps"]
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["goal"] is String,
              Set(rawObject.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(DesktopAgentArguments.self, from: argumentsData) else {
            throw Problem.message("没听清要在电脑上完成什么多步操作，麻烦再说一遍。")
        }
        let cleanGoal = decoded.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApp = (decoded.app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGoal.isEmpty, cleanGoal.count <= 200, !containsIllegalControlCharacter(cleanGoal),
              cleanApp.count <= 40, !containsIllegalControlCharacter(cleanApp) else {
            throw Problem.message("桌面操控参数格式不太对，麻烦再说一遍。")
        }
        let maxSteps: Int
        if let requested = decoded.max_steps {
            maxSteps = max(1, min(DesktopAgentRunConfig.hardMaxSteps, requested))
        } else {
            maxSteps = 0 // 0 means defaultMaxSteps (6)
        }
        let step = ToolCall(.desktopAgent, value: maxSteps, text: cleanGoal, scope: cleanApp.isEmpty ? nil : cleanApp)
        guard step.valid else {
            throw Problem.message("桌面操控参数不太对，麻烦再说一遍。")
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

    private static func defaultAssistantConfigReply(for step: ToolCall) -> String {
        guard let scope = step.scope, let action = AssistantConfigAction(rawValue: scope) else {
            return "好的，我来调整一下设置。"
        }
        return "好的，我来\(action.label)。"
    }

    private static func defaultCameraLookReply(for step: ToolCall) -> String {
        if let cam = step.scope, !cam.isEmpty {
            return "好的，我来看看「\(cam)」的画面。"
        }
        return "好的，我来看看摄像头画面。"
    }

    private static func defaultCameraPTZReply(for step: ToolCall) -> String {
        if let scope = step.scope, let action = CameraPTZAction(rawValue: scope) {
            return "好的，我来\(action.label)。"
        }
        return "好的，我来处理摄像头云台操作。"
    }

    private static func defaultFamilyMemberReply(for step: ToolCall) -> String {
        if let scope = step.scope, let action = FamilyMemberAction(rawValue: scope) {
            return "好的，我来\(action.label)。"
        }
        return "好的，我来处理家庭成员档案。"
    }

    private static func defaultSpeakerAnnounceReply(for step: ToolCall) -> String {
        if let target = step.scope, !target.isEmpty {
            return "好的，我来在\(target)播报。"
        }
        return "好的，我来通过音箱播报。"
    }
}
