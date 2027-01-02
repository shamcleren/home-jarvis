import AppKit
import Foundation
import JarvisCore
import JarvisLink

/// Bridges persistent iPhone TLS-PSK frame streams to OpenAI Realtime GA and local fast/slow tools.
@MainActor
final class RealtimeHub {
    private weak var controller: Controller?
    private let transportFactory: @Sendable () -> any RealtimeTransport
    private let metered: Bool
    private let usageMeter: UsageMeter
    private let idleTimeout: Duration

    let localVoicePipeline: LocalVoicePipeline
    private var session: RealtimeSession?
    private var links = [ObjectIdentifier: RealtimeLink]()

    // Active turn state
    private var activeTurnID: UUID?
    private var activeTurnSourceLink: ObjectIdentifier?
    private var lastAudioTurnID: UUID?
    private var pendingInputTurns = [UUID]()
    private var lastAudioItemID: String?
    private var toolTask: Task<Void, Never>?
    private var turnUserTranscript = [UUID: String]()
    private var turnAssistantTranscript = [UUID: String]()
    private var turnActions = [UUID: [String]]()
    private var turnUsage = [UUID: [RealtimeTokenUsage]]()
    private var turnStartInstant = [UUID: ContinuousClock.Instant]()
    private var turnAuditLogged = Set<UUID>()
    private var turnDelegatedAuditTools = [UUID: Int]()
    private var turnTotalTools = [UUID: Int]()
    private var turnFailedVerification = Set<UUID>()
    private var audioBuffered = false
    private var responseInFlight = false
    private var pendingAudioFrames = [Data]()
    private var prewarmTask: Task<Void, Never>?
    private var localLLMPrewarmTask: Task<Void, Never>?
    private var lastLocalLLMPrewarmAt: ContinuousClock.Instant?
    var autoLocalPrewarmEnabled: Bool = !LocalVoicePipeline.isRunningTests
    var localLLMPrewarmDebounceSeconds: TimeInterval = 8 * 60
    private var completedTurnOrder = [UUID]()
    private var slowTask: Task<Void, Never>?
    private var slowTaskToken = UUID()
    private var announcementTask: Task<Void, Never>?

    var enabled = false
    var model: RealtimeModel = .mini
    var voice: RealtimeVoice = .marin
    private var apiKey = ""

    // Cached extension summaries so buildInstructions()/buildTools() stay synchronous & token-bounded
    private var cachedMemoryPrompt = ""
    private var cachedMemberProfilePrompt = ""
    private var cachedVaultReadable = false
    private var cachedVaultWritable = false
    private var cachedMCPServerNames = [String]()

    // A listening socket and an enabled model are not evidence of a live session.
    var hasPhoneConnection: Bool { !links.isEmpty }
    var isRealtimeConnected: Bool { session?.isConnected == true }

    var isRealtimeReady: Bool {
        enabled
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && controller?.compatibleBrain == nil
            && (controller?.dataPolicy.allowsRealtimeCloud ?? true)
    }

    var isLocalVoiceReady: Bool {
        !isRealtimeReady && localVoicePipeline.isReady
    }

    var readyModelLabel: String {
        isRealtimeReady ? model.label : (controller?.activeModelLabel ?? "本地模式")
    }

    var turnCacheCounts: (user: Int, assistant: Int, actions: Int, usage: Int) {
        (turnUserTranscript.count, turnAssistantTranscript.count, turnActions.count, turnUsage.count)
    }

    init(
        controller: Controller,
        idleTimeout: Duration = .seconds(105),
        metered: Bool = true,
        usageMeter: UsageMeter = .shared,
        transportFactory: @escaping @Sendable () -> any RealtimeTransport = { URLSessionRealtimeTransport() }
    ) {
        self.controller = controller
        self.localVoicePipeline = LocalVoicePipeline(controller: controller)
        self.idleTimeout = idleTimeout
        self.metered = metered
        self.usageMeter = usageMeter
        self.transportFactory = transportFactory
        Task { @MainActor [weak self] in
            await self?.reloadExtensionContext(pushSessionUpdate: false)
        }
    }

    func reloadExtensionContext(pushSessionUpdate: Bool = true) async {
        guard let controller else { return }
        let member = controller.memberName.isEmpty ? nil : controller.memberName
        cachedMemoryPrompt = await controller.memoryStore.promptContext(member: member, maxItems: 10, maxChars: 600)
        cachedMemberProfilePrompt = controller.activeMember?.conversationProfileContext(maxChars: 220) ?? ""
        cachedVaultReadable = await controller.knowledgeVault.isReadable()
        cachedVaultWritable = await controller.knowledgeVault.isWritable()
        cachedMCPServerNames = await controller.mcpRegistry.enabledServers().map(\.name)
        if pushSessionUpdate {
            refreshSessionConfig()
        }
    }

    func configure(enabled: Bool, model: RealtimeModel, voice: RealtimeVoice, apiKey: String) {
        self.enabled = enabled
        self.model = model
        self.voice = voice
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !isRealtimeReady {
            prewarmTask?.cancel()
            prewarmTask = nil
            announcementTask?.cancel()
            announcementTask = nil
            slowTaskToken = UUID()
            slowTask?.cancel()
            slowTask = nil
            pendingAudioFrames.removeAll()
            audioBuffered = false
            responseInFlight = false
            activeTurnID = nil
            lastAudioTurnID = nil
            pendingInputTurns.removeAll()
            lastAudioItemID = nil
            toolTask?.cancel()
            toolTask = nil
            controller?.wakeWordEngine.setPlaybackActive(false)
            clearContext()
            session?.disconnect()
            session = nil
        } else if let session {
            localLLMPrewarmTask?.cancel()
            localLLMPrewarmTask = nil
            Task { @MainActor in
                try? await session.updateSession(
                    model: model,
                    voice: voice,
                    apiKey: self.apiKey,
                    instructions: self.buildInstructions(),
                    tools: self.buildTools()
                )
            }
        } else {
            localLLMPrewarmTask?.cancel()
            localLLMPrewarmTask = nil
        }
        broadcast(.ready(model: readyModelLabel, realtimeEnabled: isRealtimeReady, localVoiceEnabled: isLocalVoiceReady))
    }

    func notifyModelChanged() {
        broadcast(.ready(model: readyModelLabel, realtimeEnabled: isRealtimeReady, localVoiceEnabled: isLocalVoiceReady))
    }

    func refreshSessionConfig() {
        guard isRealtimeReady, let session else { return }
        let instructions = buildInstructions()
        let tools = buildTools()
        let voice = self.voice
        Task { @MainActor in
            try? await session.updateSession(voice: voice, instructions: instructions, tools: tools)
        }
    }

    func clearContext() {
        session?.clearSummaries()
        turnUserTranscript.removeAll()
        turnAssistantTranscript.removeAll()
        turnActions.removeAll()
        turnUsage.removeAll()
        turnStartInstant.removeAll()
        turnAuditLogged.removeAll()
        turnDelegatedAuditTools.removeAll()
        turnTotalTools.removeAll()
        turnFailedVerification.removeAll()
        completedTurnOrder.removeAll()
    }

    func stopAll() {
        localVoicePipeline.stopAll()
        announcementTask?.cancel()
        announcementTask = nil
        toolTask?.cancel()
        toolTask = nil
        pendingInputTurns.removeAll()
        lastAudioTurnID = nil
        lastAudioItemID = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        localLLMPrewarmTask?.cancel()
        localLLMPrewarmTask = nil
        slowTask?.cancel()
        slowTask = nil
        pendingAudioFrames.removeAll()
        session?.disconnect()
        session = nil
        for link in links.values { link.close() }
        links.removeAll()
        activeTurnID = nil
        responseInFlight = false
        audioBuffered = false
        controller?.wakeWordEngine.setPlaybackActive(false)
    }

    func attach(_ link: RealtimeLink) async {
        links[link.id] = link
        controller?.showCode = false
        controller?.lastPhoneContact = Date()
        link.send(.ready(model: readyModelLabel, realtimeEnabled: isRealtimeReady, localVoiceEnabled: isLocalVoiceReady))
        if isRealtimeReady {
            triggerBackgroundPrewarm()
        } else if isLocalVoiceReady {
            localVoicePipeline.onPhoneConnected()
            if autoLocalPrewarmEnabled {
                triggerLocalLLMPrewarmIfNeeded()
            }
        }

        for await frame in link.incoming {
            controller?.lastPhoneContact = Date()
            switch frame.kind {
            case .audioUp:
                await handleAudioUp(frame.payload, from: link)
            case .control:
                if let control = frame.decodeControl() {
                    await handleControl(control, from: link)
                }
            case .audioDown, .event, .mediaDown:
                break
            }
        }

        localVoicePipeline.linkDisconnected(link.id)
        links.removeValue(forKey: link.id)
        if activeTurnSourceLink == link.id {
            activeTurnSourceLink = nil
        }
    }

    // MARK: - Dynamic Prompt & Tool Schemas

    func buildInstructions() -> String {
        guard let controller else {
            return AssistantPersona.default.systemPrefix()
        }
        var lights = [String]()
        var switches = [String]()
        var climates = [String]()
        var covers = [String]()
        var fans = [String]()
        var sensors = [String]()
        var mediaPlayers = [String]()
        var securityDevices = [String]()
        var scenes = [String]()
        var shortcuts = [String]()
        for item in controller.effectiveHomeBindings {
            if item.phoneName != nil { shortcuts.append(item.name) }
            else if item.isScene { scenes.append(item.name) }
            else if item.isSwitch { switches.append(item.name) }
            else if item.isClimate { climates.append(item.name) }
            else if item.isCover { covers.append(item.name) }
            else if item.isFan { fans.append(item.name) }
            else if item.isSensor { sensors.append(item.name) }
            else if item.isMediaPlayer { mediaPlayers.append(item.name) }
            else if item.isLock || item.isAlarm { securityDevices.append(item.name) }
            else { lights.append(item.name) }
        }
        var deviceGroups = [String]()
        if !lights.isEmpty { deviceGroups.append("灯具(可查/开关/调光)：" + lights.joined(separator: "、")) }
        if !switches.isEmpty { deviceGroups.append("开关(可查/开关，不可调光)：" + switches.joined(separator: "、")) }
        if !climates.isEmpty { deviceGroups.append("空调(可查/开关/设温度16-30℃/切模式)：" + climates.joined(separator: "、")) }
        if !covers.isEmpty { deviceGroups.append("窗帘(可查/开/关/停/位置0-100%)：" + covers.joined(separator: "、")) }
        if !fans.isEmpty { deviceGroups.append("风扇(可查/开关/风速0-100%)：" + fans.joined(separator: "、")) }
        if !sensors.isEmpty { deviceGroups.append("传感器(仅只读查询，严禁控制)：" + sensors.joined(separator: "、")) }
        if !mediaPlayers.isEmpty { deviceGroups.append("媒体播放器(可查/开关/播放暂停/音量)：" + mediaPlayers.joined(separator: "、")) }
        if !securityDevices.isEmpty { deviceGroups.append("安防/门锁(写操作必二次确认)：" + securityDevices.joined(separator: "、")) }
        if !scenes.isEmpty { deviceGroups.append("场景：" + scenes.joined(separator: "、")) }
        if !shortcuts.isEmpty { deviceGroups.append("手机快捷指令：" + shortcuts.joined(separator: "、")) }

        var roomLines = [String]()
        for room in RoomLighting.allCases {
            if let entityID = controller.rooms[room], !entityID.isEmpty,
               let target = controller.effectiveHomeBindings.first(where: { $0.entity == entityID }) {
                roomLines.append("\(room.label)→\(target.name)")
            }
        }

        var parts = [
            controller.persona.systemPrefix(),
            "运行环境：你运行在用户的 Mac 上，通过 iPhone 实时语音对话。",
            "对话工作记忆：主动记住用户在当前对话中交代的临时信息、暗号、偏好、约定和后续修改；若用户更新旧规则，以最新修改为准，被问到时直接准确回答，不要拒绝记住会话内信息。",
            "家居安全：只操作用户明确要求的已绑定设备；未在清单中的设备须诚实告知未找到并给候选名澄清，绝不猜测代换；用户询问设备状态（如「客厅灯开着吗？」「卧室灯关了没」）时只能用 op=status 只读查询，严禁误发 on/off 写操作；否定或取消（如「先别关」「算了」）时绝对不要调用控制动作。",
            "诚实与防空承诺：任何工具一旦返回 cancelled=true、running_in_background=false、ok=false、error 或被用户打断，表示该任务已彻底终止且后台不再运行；严禁声称「还在后台跑」「画面识别还在进行」「稍后自动补发」，必须如实告知已取消或失败，并询问是否需要重新触发。",
            "语音回复通道原则：默认「哪里问、哪里答」（直接通过当前手机/Mac 对话语音回复用户）；日常问答、画图/涂鸦投屏、拍照识图、桌面操控进度或操控失败一律直接口头回复，严禁调用 speaker_announce 让客厅音箱抢话；仅在用户明确要求音箱/HomePod 广播、喊人或定时提醒到点时才调用 speaker_announce。",
            "执行节奏：调用 control_home、media_control、mac_control 等快工具时直接调用工具，不要先说「好的稍等我来查一下」等过渡废话，拿到结果后再一次性简洁回复；只有调用慢任务 desktop_task 返回 started 后，才先用一句简短自然的话告知已开始处理。",
            "米家清单：" + (deviceGroups.isEmpty ? "未绑定设备（可提醒在 Mac「米家」面板同步）" : deviceGroups.joined(separator: "；"))
        ]
        if !roomLines.isEmpty {
            parts.append("房间映射：" + roomLines.joined(separator: "，") + "（说卧室/主卧/房间或小房间/衣帽间时用对应标准别名调 control_home）。")
        }
        let sortedAliasKeys = controller.roomAliases.keys.sorted()
        let customAliasLines = sortedAliasKeys.compactMap { room -> String? in
            let names = (controller.roomAliases[room] ?? []).filter { !$0.isEmpty }.sorted()
            guard !names.isEmpty else { return nil }
            return "\(room)→\(names.joined(separator: "、"))"
        }
        if !customAliasLines.isEmpty {
            parts.append("自定义房间灯组：" + customAliasLines.joined(separator: "；") + "（支持房间多灯、全屋所有灯及「除了某房间以外的所有灯」批量传给 control_home）。")
        }
        parts.append("查询/控制米家调用 control_home（operations 可一次组合多设备查/控，并支持房间名、全屋所有灯与排除某房间表达）；媒体和音量调用 media_control。高危 Mac 系统操作（将 Mac mini 关机、重启、睡眠、强制退出进程、删除文件，注意听写可能把 Mac mini 误听成 Bank Mini / 麦克米尼）必须调用 mac_dangerous 挂起二次确认，绝不直接执行、严禁改去访达查找，也绝不能谎称没有关机工具。若 control_home / speaker_announce / mac_dangerous 返回 requires_confirmation=true，请用简短自然中文复述并询问用户确认；用户回答确认或取消时调用 confirm_pending（取消时绝不误调 memory_manage）。")
        let hasLocalVision = controller.visionSettings.enabled
            && !controller.visionSettings.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !controller.visionSettings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if controller.desktopEnabled {
            parts.append("打开应用和窗口操作调用 mac_control。")
            if controller.hasDesktopAgentVisionReady {
                parts.append("多步操作 Mac 桌面应用（如打开优酷查看播放历史、在当前前台应用或指定 App 中搜索影片/重播、点击二级菜单、翻页滚动与结果核验）调用异步工具 desktop_task（task 填 autonomous，argument 填清晰目标，app 填目标应用名如「优酷」「Safari」「哔哩哔哩」或留空表示当前前台应用；严禁擅自切换到腾讯视频；输入只填干净关键词，禁填整句指令）。先简短自然告知「好，我帮你打开/处理一下」，完成后会在当前对话自动告知真实结果（切勿调用音箱播报）。")
            } else {
                parts.append("未开启视觉模型，若需看屏或多步操作请提示在 Mac 大脑设置开启本地视觉或云端窗口识别。")
            }
        } else if hasLocalVision || controller.cloudVision {
            parts.append("按需解读电脑屏幕可调用 desktop_task（inspect_screen）；其他桌面控制需在 Mac 控制台开启「桌面控制」。")
        } else {
            parts.append("未开启桌面控制，若需控 Mac 请提示在 Mac 控制台开启「桌面控制」。")
        }
        parts.append("长期记忆：用户要求「记住/以后注意/忘掉某事」或查询以往记住的偏好事实时，调用 memory_manage（默认存家庭共享，个人私事标 personal）。")
        parts.append("Mac mini 与 NAS：查本机磁盘内存与服务状态或打开常用应用调用 mac_control（system_status / open_app）；搜索已添加的 NAS 影音或家庭文档目录调用 library_search（仅只读）。")
        parts.append("家庭工具与情景：设/查/取消计时器提醒、管理采购清单/待办/备忘录、播报家居简报，或执行自定义复合情景（如看电影、晚安）调用 family_utility。")
        let cameraLabels = controller.effectiveCameraPromptLabels
        if !cameraLabels.isEmpty {
            parts.append("你的「眼睛」是已接入的家用摄像头（\(cameraLabels.joined(separator: "、"))）：凡涉及看家里现场、现在怎么样、有没有人/都有谁在、茶几/桌上有什么、门口有没有快递等情况（即使没说「摄像头」三字），必须主动用眼睛调用 \(CompatibleBrain.cameraLookToolName) 实拍查看（要求发照片到手机时 send_photo=true），严禁瞎猜或拿查灯光敷衍。摄像头云台控制（查询常看点位/状态、切换常看位置、开启或停止全景/定点巡航、云台校准）调用 \(CompatibleBrain.cameraPTZToolName)（纯问句如「能转吗」仅只读查询，不支持自由任意角度四向微调）。")
        }
        parts.append("家庭成员档案：用户查询、新增/更新家庭成员称呼、关系、习惯偏好、纯文字外貌特征与本地视觉识人开关，或切换/移除成员时，调用 \(CompatibleBrain.familyMemberToolName)（否定/问句禁写；儿童/访客受限身份不可提权或通过口令切回主人）。")
        var mediaCaps = [String]()
        if !controller.activeMemberRole.isRestricted {
            mediaCaps.append("截屏发手机调 \(CompatibleBrain.sendMacScreenToolName)")
            mediaCaps.append("在 Mac 悬浮画板画矢量/写大字提醒/投屏/关画板调 \(CompatibleBrain.macCanvasToolName)")
            if !controller.librarySearchRoots.isEmpty {
                mediaCaps.append("发白名单目录文件调 \(CompatibleBrain.sendLibraryFileToolName)")
            }
        }
        if controller.effectiveRichMediaCapabilities.canGenerateImage {
            mediaCaps.append("AI 画画生成图片调 \(CompatibleBrain.generateImageToolName)")
        }
        if !mediaCaps.isEmpty {
            parts.append("富媒体与内置画板分工：\(mediaCaps.joined(separator: "、"))。简单几何图形/示意图/大字提醒直接调内置 \(CompatibleBrain.macCanvasToolName)（0ms 秒画）；写实画作或按家里摄像头画面艺术涂鸦重绘（如「在 Mac 上涂鸦画一下家里现在的情况」）走「先 \(CompatibleBrain.cameraLookToolName) 看实景 → 再 \(CompatibleBrain.generateImageToolName)(show_on_mac: true)」（生图不可用时再降级到 \(CompatibleBrain.macCanvasToolName) 并诚实说明）；严禁绕道调用 mac_control / desktop_task 打开第三方画图软件。工具返回已发送后简短自然告知即可。")
        }
        parts.append("常用词汇准确识别提醒：Mac mini（勿误作 Bank Mini / 麦克米尼）、关机、重启、生图（非深图）、画图、涂鸦、画板、优酷、腾讯视频、全屏、暂停播放、客厅摄像头、家庭影院。")
        let speakerAliases = controller.effectiveAnnouncementSpeakerAliases
        if !speakerAliases.isEmpty {
            let defaultName = controller.resolvedDefaultAnnouncementSpeakerName
            let annotatedSpeakers = speakerAliases.map { name in
                if let defaultName, name == defaultName {
                    return "\(name)（默认播报音箱）"
                }
                return name
            }
            let mouthLabel = defaultName.map { "「\($0)」" } ?? ""
            parts.append("你向空间/家人喊话的「嘴巴」是默认播报音箱\(mouthLabel)（可用：\(annotatedSpeakers.joined(separator: "、"))）：仅当用户明确要求向客厅/房间播报、喊人、广播提醒或定时提醒到点时，才调用 \(CompatibleBrain.speakerAnnounceToolName)（单次最多80字；说「默认音箱」或未指定具体音箱时 target 留空；若返回 requires_confirmation=true，请简短复述并询问确认后调用 confirm_pending）。播报完成后直接自然告知结果即可，严禁提及或输出任何音频链接或 URL。注意：默认哪里问、哪里答，日常问答、拍照识图、涂鸦投屏、桌面操控失败一律通过当前语音直接回复，不要误广播。")
        }
        if !cachedMemberProfilePrompt.isEmpty {
            parts.append("家庭成员上下文：\n" + cachedMemberProfilePrompt)
        }
        if !cachedMemoryPrompt.isEmpty {
            parts.append("已记住的长期信息：\n" + cachedMemoryPrompt)
        }
        if cachedVaultReadable || cachedVaultWritable {
            let cap = [cachedVaultReadable ? "只读检索白名单笔记" : nil, cachedVaultWritable ? "向收件箱追加速记" : nil].compactMap { $0 }.joined(separator: "、")
            parts.append("本机知识库：已启用（支持\(cap)），需要查本机笔记或记录速记时调用 vault_notes。")
        }
        if !cachedMCPServerNames.isEmpty {
            parts.append("外部 MCP 服务：已启用「" + cachedMCPServerNames.joined(separator: "、") + "」，需查询外部服务能力或调用时使用 mcp_tool。")
        }
        return parts.joined(separator: "\n")
    }

    func buildTools() -> [RealtimeTool] {
        var list = [RealtimeTool]()

        if let home = try? RealtimeTool(
            name: "control_home",
            description: "查询或控制 Home Assistant 家居设备（灯光、开关、空调、窗帘、风扇、只读传感器、媒体播放器、场景等）。支持单次调用在 operations 数组中同时查询与控制多个设备。",
            parameters: [
                "type": "object",
                "properties": [
                    "operations": [
                        "type": "array",
                        "description": "要执行的家居操作列表，可包含查询和控制混合动作",
                        "items": [
                            "type": "object",
                            "properties": [
                                "op": [
                                    "type": "string",
                                    "enum": [
                                        "status", "on", "off", "brightness", "scene",
                                        "temperature", "hvac_mode", "position", "stop",
                                        "fan_speed", "media_play", "media_pause", "media_volume"
                                    ],
                                    "description": "status 查询状态，on/off 开关，brightness 调光，temperature 设空调温度(16-30)，hvac_mode 切空调模式，position 设窗帘位置(0-100)，stop 停窗帘，fan_speed 设风速(0-100)，media_play/media_pause/media_volume 控媒体播放器，scene 运行场景"
                                ],
                                "device": [
                                    "type": "string",
                                    "description": "设备别名（优先使用清单中的准确别名或房间名）"
                                ],
                                "brightness": [
                                    "type": "integer",
                                    "description": "op=brightness 时必填，1 到 100 的亮度百分比"
                                ],
                                "temperature": [
                                    "type": "integer",
                                    "description": "op=temperature 时必填，16 到 30 的摄氏度整数"
                                ],
                                "hvac_mode": [
                                    "type": "string",
                                    "enum": HomeBinding.supportedClimateModes,
                                    "description": "op=hvac_mode 时必填：cool/heat/dry/fan_only/auto"
                                ],
                                "position": [
                                    "type": "integer",
                                    "description": "op=position 时必填，0 到 100 的窗帘位置百分比"
                                ],
                                "fan_speed": [
                                    "type": "integer",
                                    "description": "op=fan_speed 时必填，0 到 100 的风速百分比"
                                ],
                                "media_volume": [
                                    "type": "integer",
                                    "description": "op=media_volume 时必填，0 到 100 的音量百分比"
                                ]
                            ] as [String: Any],
                            "required": ["op", "device"]
                        ] as [String: Any]
                    ] as [String: Any]
                ] as [String: Any],
                "required": ["operations"]
            ]
        ) {
            list.append(home)
        }

        if let confirmTool = try? RealtimeTool(
            name: "confirm_pending",
            description: "在已有待确认的高危家居、音箱播报或 Mac 系统操作（关机/重启/睡眠/强制退出/删除文件）时，根据用户明确回复执行确认或取消。",
            parameters: [
                "type": "object",
                "properties": [
                    "decision": [
                        "type": "string",
                        "enum": ["confirm", "cancel"],
                        "description": "confirm 表示用户明确确认执行，cancel 表示用户取消"
                    ]
                ] as [String: Any],
                "required": ["decision"]
            ]
        ) {
            list.append(confirmTool)
        }

        if let macDangerousTool = try? RealtimeTool(
            name: "mac_dangerous",
            description: "申请执行高危 Mac 系统操作（shutdown=关机、restart=重启、sleep=睡眠、force_quit=强制退出进程、delete_file=删除文件）。绝不直接执行，而是严格挂起待确认状态并向用户询问二次确认；严禁把关机/重启指令误转访达查找或声称没有关机工具。",
            parameters: [
                "type": "object",
                "properties": [
                    "operation": [
                        "type": "string",
                        "enum": ["shutdown", "restart", "sleep", "force_quit", "delete_file"],
                        "description": "高危操作类型：shutdown 关机，restart 重启，sleep 睡眠，force_quit 强制退出进程，delete_file 删除文件"
                    ],
                    "target": [
                        "type": "string",
                        "description": "可选目标对象名称（force_quit 填进程/应用名，delete_file 填文件名；关机/重启/睡眠可留空）"
                    ]
                ] as [String: Any],
                "required": ["operation"]
            ]
        ) {
            list.append(macDangerousTool)
        }

        if let media = try? RealtimeTool(
            name: "media_control",
            description: "控制 Mac 媒体播放和系统音量。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["play", "pause", "seek", "next", "previous", "set_volume", "adjust_volume", "mute", "unmute", "status"]
                    ],
                    "value": [
                        "type": "integer",
                        "description": "seek 时为整数秒（负值后退）；set_volume 为 0-100；adjust_volume 为相对变化（如 -10 调小）"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(media)
        }

        if let mac = try? RealtimeTool(
            name: "mac_control",
            description: "查询 Mac mini 运行状态（system_status）、安全打开常用观影或系统应用（open_app），或执行窗口排布、切换标签、翻页等操作。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["system_status", "open_app"] + MacAction.allCases.map(\.rawValue)
                    ],
                    "app": [
                        "type": "string",
                        "description": "当 action=open_app 时必填，例如「Infuse」「IINA」「Safari」「Chrome」「音乐」「电视」「访达」「系统设置」"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(mac)
        }

        if let library = try? RealtimeTool(
            name: "library_search",
            description: "只读搜索用户在设置里添加的 NAS 或本机影音与家庭文档目录，自动屏蔽密钥与越界链接。",
            parameters: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "要查找的电影名、文件名或文档内容关键词"
                    ],
                    "category": [
                        "type": "string",
                        "enum": ["all", "media", "document"],
                        "description": "可选，all=全部，media=影音，document=文档"
                    ]
                ] as [String: Any],
                "required": ["query"]
            ]
        ) {
            list.append(library)
        }

        if let familyUtility = try? RealtimeTool(
            name: "family_utility",
            description: "本机家庭日常工具：管理提醒/计时器、采购清单与备忘录、播报家居简报，或触发自定义复合情景（看电影、晚安等）。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": [
                            "timer_add", "timer_list", "timer_cancel",
                            "list_add", "list_read", "list_complete", "list_remove", "list_clear_completed",
                            "briefing", "run_scene"
                        ]
                    ],
                    "label": [
                        "type": "string",
                        "description": "提醒标签（如关火/喝水）、清单条目（可用顿号/和分隔多项）或情景名（如看电影/晚安）"
                    ],
                    "duration_seconds": [
                        "type": "integer",
                        "description": "仅 timer_add 必填，倒计时秒数（如 15 分钟为 900）"
                    ],
                    "list_name": [
                        "type": "string",
                        "description": "可选列表名，默认采购清单，也可填待办、备忘或自定义"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(familyUtility)
        }

        if let slow = try? RealtimeTool(
            name: "desktop_task",
            description: "启动 Mac 多步视觉 + AX 树自主操控或只读看屏任务（autonomous=多步操作优酷/B站/爱奇艺/Safari/当前前台应用查播放历史、搜剧、点击二级菜单与结果核验；inspect_screen=单次只读看屏；click_element=点击；orca_message=Orca 发消息）。调用后立即返回 started，后台异步执行。严禁擅自切到腾讯视频。",
            parameters: [
                "type": "object",
                "properties": [
                    "task": [
                        "type": "string",
                        "enum": ["autonomous", "inspect_screen", "click_element", "orca_message"]
                    ],
                    "argument": [
                        "type": "string",
                        "description": "清晰的目标任务描述（如「打开优酷查看播放历史」「搜索我们生活在南京并重播」）、屏幕问题或消息内容"
                    ],
                    "app": [
                        "type": "string",
                        "description": "可选目标应用名（如「优酷」「哔哩哔哩」「爱奇艺」「Safari」）；留空表示直接操作当前前台应用"
                    ],
                    "max_steps": [
                        "type": "integer",
                        "description": "可选最大操控步数（1 到 8，默认 6）"
                    ]
                ] as [String: Any],
                "required": ["task", "argument"]
            ]
        ) {
            list.append(slow)
        }

        if let mem = try? RealtimeTool(
            name: "memory_manage",
            description: "保存、搜索、列出或遗忘本机长期记忆（如家庭常用事实、成员偏好与约定）。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["remember", "search", "forget", "list"]
                    ],
                    "key": [
                        "type": "string",
                        "description": "remember 或 forget 时使用的简短主题键，如「客厅空调偏好」「Wi-Fi 密码」"
                    ],
                    "value": [
                        "type": "string",
                        "description": "remember 时要记住的具体内容"
                    ],
                    "query": [
                        "type": "string",
                        "description": "search 时的搜索关键词"
                    ],
                    "scope": [
                        "type": "string",
                        "enum": ["shared", "personal"],
                        "description": "shared 为家庭共享（默认），personal 为当前成员个人"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(mem)
        }

        if cachedVaultReadable || cachedVaultWritable {
            var actions = [String]()
            if cachedVaultReadable { actions.append(contentsOf: ["search", "read"]) }
            if cachedVaultWritable { actions.append("append_inbox") }
            if let vaultTool = try? RealtimeTool(
                name: "vault_notes",
                description: "检索/读取用户本机挂载的 Markdown/Obsidian 白名单笔记，或向配置的收件箱目录追加速记。",
                parameters: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": actions
                        ],
                        "query": [
                            "type": "string",
                            "description": "search 时的关键词"
                        ],
                        "path": [
                            "type": "string",
                            "description": "read 时的相对路径（来自 search 返回结果）"
                        ],
                        "title": [
                            "type": "string",
                            "description": "append_inbox 时的速记标题"
                        ],
                        "content": [
                            "type": "string",
                            "description": "append_inbox 时的正文内容"
                        ]
                    ] as [String: Any],
                    "required": ["action"]
                ]
            ) {
                list.append(vaultTool)
            }
        }

        if !cachedMCPServerNames.isEmpty, let mcp = try? RealtimeTool(
            name: "mcp_tool",
            description: "发现或调用本机已启用的外部 MCP 服务工具（" + cachedMCPServerNames.joined(separator: "、") + "）。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["list_tools", "call"]
                    ],
                    "server": [
                        "type": "string",
                        "description": "call 时必填，MCP 服务名称"
                    ],
                    "tool": [
                        "type": "string",
                        "description": "call 时必填，目标工具名称"
                    ],
                    "arguments": [
                        "type": "object",
                        "description": "call 时传给 MCP 工具的 JSON 参数对象"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(mcp)
        }

        if let configTool = try? RealtimeTool(
            name: CompatibleBrain.assistantConfigToolName,
            description: "查询当前助手配置摘要（不含密钥），或修改人设称呼/风格、运行模式（local/hybrid/realtime）、安全确认策略、语音音色、唤醒词、房间设备归属、家庭成员或情景。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": AssistantConfigAction.allCases.map(\.rawValue)
                    ],
                    "user_title": ["type": "string", "description": "对用户的称呼"],
                    "assistant_name": ["type": "string", "description": "助手名字"],
                    "style": ["type": "string", "description": "说话风格：warmFamily/butler/concise"],
                    "data_policy": ["type": "string", "description": "运行模式：local/hybrid/realtime"],
                    "allow_lan": ["type": "boolean", "description": "是否允许局域网服务"],
                    "allow_remote_in_local": ["type": "boolean", "description": "仅本地模式下是否允许 Tailscale 远程连回家（仍零云端大模型出网）"],
                    "confirmation_mode": ["type": "string", "description": "确认模式：autonomous/high_risk_only/strict"],
                    "wake_word_enabled": ["type": "boolean", "description": "离线唤醒词开关"],
                    "wake_words": ["type": "array", "items": ["type": "string"]],
                    "voice_preset": ["type": "string", "description": "语音音色预设（如晓晓、云希、系统语音）"],
                    "tts_enabled": ["type": "boolean", "description": "本机朗读开关"],
                    "room": ["type": "string", "description": "房间名"],
                    "device_name": ["type": "string", "description": "设备别名"],
                    "member_name": ["type": "string", "description": "家庭成员名称"],
                    "role": ["type": "string", "description": "成员角色：owner/member/child/guest"],
                    "routine_name": ["type": "string", "description": "情景名称"],
                    "description": ["type": "string", "description": "情景动作描述"],
                    "camera_name": ["type": "string", "description": "摄像头别名"],
                    "privacy_zone": ["type": "boolean", "description": "是否设为隐私区"],
                    "speaker_name": ["type": "string", "description": "默认播报音箱别名"],
                    "image_model": ["type": "string", "description": "云端生图模型（gpt-image-2.6-flare/gpt-image-2.6-sunburst/gpt-image-2/gpt-image-2.5-flare/gpt-image-2.5-sunburst）"],
                    "image_quality": ["type": "string", "enum": ImageGenerationSettings.supportedQualities, "description": "默认生图画质档位（low/medium/high/auto，默认 medium）"],
                    "image_size": ["type": "string", "description": "默认生图尺寸（1024x1024/1536x1024/1024x1536/auto）"],
                    "canvas_mode": ["type": "string", "enum": MacCanvasDisplayMode.allCases.map(\.rawValue), "description": "Mac 悬浮画板默认模式（card 卡片画板 / transparentOverlay 全局透明屏幕批注）"]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(configTool)
        }

        if let controller, !controller.effectiveCameraPromptLabels.isEmpty,
           let cameraTool = try? RealtimeTool(
            name: CompatibleBrain.cameraLookToolName,
            description: "按需抓拍并识别已配置家用摄像头的实时画面（严格遵守本地隐私与遮蔽开关）。只要用户询问已绑定房间的现场情况、都有谁在、茶几/桌上有什么、门口有没有快递，或要求拍张照片发到手机（send_photo=true），都必须调用本工具，严禁改查灯光或猜测画面。可用摄像头：" + controller.effectiveCameraPromptLabels.joined(separator: "、"),
            parameters: [
                "type": "object",
                "properties": [
                    "camera": [
                        "type": "string",
                        "description": "目标摄像头别名或房间名（单台摄像头时可留空）"
                    ],
                    "question": [
                        "type": "string",
                        "description": "要观察回答的问题，如「看看客厅现在怎么样都有谁在」「拍张客厅照片发我」"
                    ],
                    "send_photo": [
                        "type": "boolean",
                        "description": "用户明确要求把拍到的照片发到手机对话气泡时填 true"
                    ]
                ] as [String: Any],
                "required": ["question"]
            ]
           ) {
            list.append(cameraTool)
        }

        if let controller, !controller.effectiveCameraPromptLabels.isEmpty,
           let ptzTool = try? RealtimeTool(
            name: CompatibleBrain.cameraPTZToolName,
            description: "通用 Home Assistant 摄像头云台控制（status/list_presets 只读查询常看位置与巡航状态；goto_preset 切换已核验的常看点位；start_cruise/stop_cruise 启停全景或定点巡航；calibrate 仅在用户显式说出「校准/云台校准/复位校准」时触发）。纯问句与否定句绝不写入。可用摄像头：" + controller.effectiveCameraPromptLabels.joined(separator: "、"),
            parameters: [
                "type": "object",
                "properties": [
                    "camera": [
                        "type": "string",
                        "description": "目标摄像头别名或房间名（单台摄像头时可留空）"
                    ],
                    "action": [
                        "type": "string",
                        "enum": CameraPTZAction.allCases.map(\.rawValue),
                        "description": "云台动作：status / list_presets / goto_preset / start_cruise / stop_cruise / calibrate"
                    ],
                    "preset": [
                        "type": "string",
                        "description": "action=goto_preset 时的常看位置名称或编号（需先核验在常看列表中存在）"
                    ],
                    "mode": [
                        "type": "string",
                        "description": "action=start_cruise 时可选的巡航模式，如「全景巡航」「定点巡航」"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
           ) {
            list.append(ptzTool)
        }

        if let memberTool = try? RealtimeTool(
            name: CompatibleBrain.familyMemberToolName,
            description: "管理家庭成员档案记忆（list 查看已登记成员与当前身份；upsert 新增或更新姓名/称呼别名/家庭关系/角色/偏好习惯/纯文字外貌特征/本地视觉识人开关；switch_active 切换当前活跃身份；delete 移除成员，禁止删除最后一位主人）。严格遵守防提权护栏，儿童/访客不可提权或口令切回主人。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": FamilyMemberAction.allCases.map(\.rawValue),
                        "description": "list / upsert / switch_active / delete"
                    ],
                    "name": [
                        "type": "string",
                        "description": "成员姓名或称呼别名"
                    ],
                    "aliases": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "称呼/昵称列表，如 [\"爸爸\", \"老爸\"]"
                    ],
                    "relationship": [
                        "type": "string",
                        "description": "家庭关系或身份说明"
                    ],
                    "role": [
                        "type": "string",
                        "enum": FamilyRole.allCases.map(\.rawValue),
                        "description": "成员角色：owner / member / child / guest"
                    ],
                    "preferences": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "日常习惯与偏好列表"
                    ],
                    "visual_traits": [
                        "type": "string",
                        "description": "可选纯文字外貌/常穿特征描述（严禁存人脸照片或生物特征）"
                    ],
                    "visual_recognition_opt_in": [
                        "type": "boolean",
                        "description": "是否允许在本地 camera_look 时注入该成员文字外貌特征供参考（默认 false）"
                    ]
                ] as [String: Any],
                "required": ["action"]
            ]
        ) {
            list.append(memberTool)
        }

        if let controller, !controller.activeMemberRole.isRestricted,
           let macScreenTool = try? RealtimeTool(
            name: CompatibleBrain.sendMacScreenToolName,
            description: "截取当前 Mac 屏幕画面并直接发送图片气泡到手机（仅家长/成人成员可用）。",
            parameters: [
                "type": "object",
                "properties": [
                    "reason": [
                        "type": "string",
                        "description": "可选，截屏发送用途说明"
                    ]
                ] as [String: Any]
            ]
           ) {
            list.append(macScreenTool)
        }

        if let controller, !controller.librarySearchRoots.isEmpty, !controller.activeMemberRole.isRestricted,
           let libFileTool = try? RealtimeTool(
            name: CompatibleBrain.sendLibraryFileToolName,
            description: "从用户已添加的 NAS/本机白名单只读目录查找并发送文件卡片到手机（≤12 MB，自动拦截密钥与路径穿越，仅家长/成人成员可用）。",
            parameters: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "要发送的文件名或关键词"
                    ],
                    "relative_path": [
                        "type": "string",
                        "description": "可选，目录内的相对路径"
                    ]
                ] as [String: Any],
                "required": ["query"]
            ]
           ) {
            list.append(libFileTool)
        }

        if let controller, controller.effectiveRichMediaCapabilities.canGenerateImage,
           let genImageTool = try? RealtimeTool(
            name: CompatibleBrain.generateImageToolName,
            description: "根据用户描述用 AI 生图生成写实/艺术画作并发送到手机对话气泡（如需同步展示在 Mac 悬浮画板上请传 show_on_mac=true；日常快画用 gpt-image-2.6-flare，高清/精修用 model=gpt-image-2.6-sunburst + quality=high，禁止把画质词拼进 model；严格遵循本地/混合数据策略）。",
            parameters: [
                "type": "object",
                "properties": [
                    "prompt": [
                        "type": "string",
                        "description": "详细的画面描述提示词"
                    ],
                    "size": [
                        "type": "string",
                        "enum": ImageGenerationSettings.supportedSizes,
                        "description": "可选画幅尺寸，默认 1024x1024"
                    ],
                    "quality": [
                        "type": "string",
                        "enum": ["low", "medium", "high", "auto"],
                        "description": "可选画质档位覆写（low=极速省钱 / medium=均衡默认 / high=精细高清 / auto=自动）。用户要求高清/精修时传 quality=high 并搭配 model=gpt-image-2.6-sunburst"
                    ],
                    "model": [
                        "type": "string",
                        "enum": ["gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"],
                        "description": "可选单次云端生图模型覆写：日常快画用 gpt-image-2.6-flare；高清/精修用 model=gpt-image-2.6-sunburst + quality=high；禁止把画质词（如 high/hd/ultra/low）拼进 model，不传则沿用当前默认模型"
                    ],
                    "show_on_mac": [
                        "type": "boolean",
                        "description": "用户要求在 Mac 屏幕/画板上展示生成图片时填 true"
                    ]
                ] as [String: Any],
                "required": ["prompt"]
            ]
           ) {
            list.append(genImageTool)
        }

        if let controller, !controller.activeMemberRole.isRestricted,
           let canvasTool = try? RealtimeTool(
            name: CompatibleBrain.macCanvasToolName,
            description: "在 Mac 桌面轻量悬浮画板本地秒画简单几何矢量图形（star/heart/circle/rect/arrow/line/polyline/text）或中文大字提醒卡片（同时同步图片气泡给手机）、投屏最近图片（show_last）或关闭画板（close）。注意：写实画作或按摄像头实景重绘请用 generate_image(show_on_mac=true)，切勿打开第三方画图软件。",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": CanvasSketch.Action.allCases.map(\.rawValue),
                        "description": "draw=绘制矢量/文字卡片，show_last=显示最近图片，close=关闭画板"
                    ],
                    "title": [
                        "type": "string",
                        "description": "可选中文大字标题"
                    ],
                    "body": [
                        "type": "string",
                        "description": "可选中文正文或提醒内容"
                    ],
                    "theme": [
                        "type": "string",
                        "enum": CanvasSketch.Theme.allCases.map(\.rawValue),
                        "description": "画板主题：midnight/cream/paper/slate"
                    ],
                    "shapes": [
                        "type": "array",
                        "description": "可选图形数组（支持逐条容错）。示例：[{\"kind\":\"star\",\"x\":0.5,\"y\":0.45,\"radius\":0.2,\"color\":\"gold\",\"fill\":true}]",
                        "items": [
                            "type": "object",
                            "properties": [
                                "kind": ["type": "string", "enum": CanvasSketch.Shape.Kind.allCases.map(\.rawValue)],
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "width": ["type": "number"],
                                "height": ["type": "number"],
                                "radius": ["type": "number"],
                                "toX": ["type": "number"],
                                "toY": ["type": "number"],
                                "text": ["type": "string"],
                                "color": ["type": "string"],
                                "fill": ["type": "boolean"],
                                "lineWidth": ["type": "number"]
                            ] as [String: Any]
                        ] as [String: Any]
                    ] as [String: Any]
                ] as [String: Any],
                "required": ["action"]
            ]
           ) {
            list.append(canvasTool)
        }

        if let controller, !controller.effectiveAnnouncementSpeakerAliases.isEmpty {
            let defaultName = controller.resolvedDefaultAnnouncementSpeakerName
            let annotatedSpeakers = controller.effectiveAnnouncementSpeakerAliases.map { name in
                if let defaultName, name == defaultName {
                    return "\(name)（默认播报音箱）"
                }
                return name
            }
            if let announceTool = try? RealtimeTool(
                name: CompatibleBrain.speakerAnnounceToolName,
                description: "通过家庭 Home Assistant 音箱（如 HomePod / 通用 HA 音箱）广播或喊人（仅在用户明确要求音箱广播、喊人或定时提醒到点时调用；日常对话、拍照识图、涂鸦投屏、桌面操控失败严禁调用；最多 80 字，未指定音箱时 target 留空）。可用音箱：" + annotatedSpeakers.joined(separator: "、"),
                parameters: [
                    "type": "object",
                    "properties": [
                        "message": [
                            "type": "string",
                            "description": "要播报的简体中文内容，最多 80 字"
                        ],
                        "target": [
                            "type": "string",
                            "description": "目标音箱别名、房间名、「全屋」；说「默认音箱」或未指定具体音箱时请留空"
                        ]
                    ] as [String: Any],
                    "required": ["message"]
                ]
            ) {
                list.append(announceTool)
            }
        }

        return list
    }

    // MARK: - Inbound Control & Audio

    private func ensureSession() async throws -> RealtimeSession {
        guard isRealtimeReady else {
            throw Problem.message("实时语音未启用或未配置 OpenAI Key")
        }
        if let existing = session {
            try await existing.ensureConnected()
            return existing
        }
        let created = RealtimeSession(
            model: model,
            voice: voice,
            apiKey: apiKey,
            instructions: buildInstructions(),
            tools: buildTools(),
            idleTimeout: idleTimeout,
            metered: metered,
            usageMeter: usageMeter,
            transportFactory: transportFactory
        )
        created.onEvent = { [weak self] event in
            self?.handleRealtimeEvent(event)
        }
        session = created
        try await created.ensureConnected()
        return created
    }

    private func triggerBackgroundPrewarm() {
        guard isRealtimeReady else { return }
        if session?.isConnected == true { return }
        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.ensureSession()
            await self.flushPendingAudioIfConnected()
        }
    }

    /// Background non-blocking prewarm for local compatible LLM KV prefix when iPhone connects.
    /// Debounced by `localLLMPrewarmDebounceSeconds` (default 8 min), skipped during active turns,
    /// and strictly obeys `DataPolicy`.
    func triggerLocalLLMPrewarmIfNeeded(force: Bool = false) {
        guard localLLMPrewarmTask == nil else { return }
        localLLMPrewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.localLLMPrewarmTask = nil }
            _ = await self.runLocalLLMPrewarmIfNeeded(force: force)
        }
    }

    /// Runs a single debounced local compatible LLM KV-prefix prewarm. Returns `true` if prewarm executed.
    @discardableResult
    func runLocalLLMPrewarmIfNeeded(force: Bool = false) async -> Bool {
        guard !isRealtimeReady,
              isLocalVoiceReady,
              let controller,
              let compatibleBrain = controller.compatibleBrain,
              !localVoicePipeline.isActive,
              !controller.busy else {
            return false
        }
        guard compatibleBrain.endpoint.isAllowed(by: controller.dataPolicy, allowLAN: controller.allowLAN) else {
            return false
        }
        if !force {
            let mostRecentActivity: ContinuousClock.Instant? = {
                switch (lastLocalLLMPrewarmAt, controller.lastCompatibleLLMActiveAt) {
                case let (a?, b?): return a > b ? a : b
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }()
            if let last = mostRecentActivity,
               last.duration(to: .now) < .seconds(localLLMPrewarmDebounceSeconds) {
                return false
            }
        }

        let stableFixtures = Controller.stableCompatibleFixtures(
            bindings: controller.effectiveHomeBindings,
            rooms: controller.rooms
        )
        let currentMember = controller.activeMember?.memoryMemberKey ?? (controller.memberName.isEmpty ? nil : controller.memberName)
        let rawMemoryContext = await controller.memoryStore.promptContext(member: currentMember, maxItems: 6, maxChars: 360)
        let memoryContext = controller.combinedMemoryAndMemberContext(memoryContext: rawMemoryContext)
        guard !Task.isCancelled, !localVoicePipeline.isActive, !controller.busy else {
            return false
        }
        lastLocalLLMPrewarmAt = .now
        do {
            try await compatibleBrain.prewarmKVPrefix(
                fixtures: stableFixtures,
                persona: controller.persona,
                memoryContext: memoryContext,
                cameraAliases: controller.effectiveCameraPromptLabels,
                speakerAliases: controller.effectiveAnnouncementSpeakerAliases,
                defaultSpeakerAlias: controller.resolvedDefaultAnnouncementSpeakerName,
                richMedia: controller.effectiveRichMediaCapabilities,
                desktopControlEnabled: controller.effectiveDesktopAgentCapable,
                familyMemberEnabled: controller.effectiveFamilyMemberToolEnabled
            )
            controller.markCompatibleLLMActiveNow()
            return true
        } catch {
            return false
        }
    }

    private func flushPendingAudioIfConnected() async {
        guard let turnID = activeTurnID, let session, session.isConnected, !pendingAudioFrames.isEmpty else { return }
        let queued = pendingAudioFrames
        pendingAudioFrames.removeAll()
        for chunk in queued {
            guard activeTurnID == turnID else { return }
            audioBuffered = true
            try? await session.appendAudio(chunk)
        }
    }

    private func handleAudioUp(_ pcm: Data, from link: RealtimeLink) async {
        guard !pcm.isEmpty else { return }
        if !isRealtimeReady {
            if isLocalVoiceReady {
                localVoicePipeline.appendAudioUp(pcm, from: link)
            }
            return
        }
        guard let turnID = activeTurnID, activeTurnSourceLink == link.id else { return }
        if let session, session.isConnected {
            if !pendingAudioFrames.isEmpty {
                await flushPendingAudioIfConnected()
            }
            do {
                guard activeTurnID == turnID else { return }
                audioBuffered = true
                try await session.appendAudio(pcm)
            } catch {
                guard activeTurnID == turnID else { return }
                link.send(.error(message: error.localizedDescription))
            }
        } else {
            // Buffer frames locally without stalling the incoming frame loop while WS handshake completes.
            if pendingAudioFrames.count < 400 {
                pendingAudioFrames.append(pcm)
                audioBuffered = true
            }
            if prewarmTask == nil {
                triggerBackgroundPrewarm()
            }
        }
    }

    private func handleControl(_ control: StreamControl, from link: RealtimeLink) async {
        switch control {
        case .ping:
            link.send(.pong)

        case .startTalk(let turnID):
            if !isRealtimeReady && isLocalVoiceReady {
                if activeTurnID != nil || responseInFlight || slowTask != nil {
                    await interruptCurrentTurn(notifyLinks: true)
                }
                localVoicePipeline.startTalk(turnID: turnID, link: link) { [weak self] event in
                    self?.broadcast(event)
                }
                return
            }
            if activeTurnID != nil || responseInFlight || slowTask != nil || localVoicePipeline.isActive {
                await interruptCurrentTurn(notifyLinks: true)
            }
            activeTurnID = turnID
            activeTurnSourceLink = link.id
            audioBuffered = false
            pendingAudioFrames.removeAll()
            turnUserTranscript[turnID] = ""
            turnAssistantTranscript[turnID] = ""
            turnActions[turnID] = []
            turnUsage[turnID] = []
            turnStartInstant[turnID] = .now
            controller?.beginRealtimeTurn(id: turnID, request: "正在听…")
            if isRealtimeReady {
                if session?.isConnected != true {
                    triggerBackgroundPrewarm()
                }
            } else {
                let msg = "语音服务未就绪，请在 Mac 大脑设置中配置本地语音或实时语音"
                link.send(.error(message: msg))
                finishTurnWithError(turnID: turnID, message: msg, to: link)
            }

        case .commitTalk(let turnID):
            if !isRealtimeReady && isLocalVoiceReady {
                localVoicePipeline.commitTalk(turnID: turnID, link: link)
                return
            }
            guard activeTurnID == turnID else { return }
            guard isRealtimeReady else {
                finishTurnWithError(turnID: turnID, message: "实时语音未启用", to: link)
                return
            }
            guard audioBuffered || !pendingAudioFrames.isEmpty else {
                finishTurnWithError(turnID: turnID, message: "没有收到有效语音，请按住后再说话", to: link)
                return
            }
            audioBuffered = false
            responseInFlight = true
            controller?.recordRealtimeStatus(id: turnID, label: "我想想…", activity: .thinking, completed: false)
            link.send(.toolStatus(turnID: turnID, label: "我想想…", activity: .thinking, completed: false, observing: nil))
            do {
                let s = try await ensureSession()
                guard activeTurnID == turnID else { return }
                if !pendingAudioFrames.isEmpty {
                    let queued = pendingAudioFrames
                    pendingAudioFrames.removeAll()
                    for chunk in queued {
                        guard activeTurnID == turnID else { return }
                        try await s.appendAudio(chunk)
                    }
                }
                guard activeTurnID == turnID else { return }
                pendingInputTurns.append(turnID)
                try await s.commitAudioAndCreateResponse()
            } catch {
                pendingInputTurns.removeAll { $0 == turnID }
                guard activeTurnID == turnID else { return }
                responseInFlight = false
                pendingAudioFrames.removeAll()
                link.send(.error(message: error.localizedDescription))
                finishTurnWithError(turnID: turnID, message: error.localizedDescription, to: link)
            }

        case .cancelTalk(let turnID):
            if !isRealtimeReady && isLocalVoiceReady {
                localVoicePipeline.cancelTalk(turnID: turnID, link: link)
                return
            }
            guard activeTurnID == turnID else { return }
            audioBuffered = false
            pendingAudioFrames.removeAll()
            activeTurnID = nil
            let feedback = Feedback("已取消收音", warning: true)
            recordRealtimeAudit(
                turnID: turnID,
                userText: turnUserTranscript[turnID] ?? "",
                answerText: "已取消收音",
                actions: turnActions[turnID] ?? [],
                verified: false,
                canceled: true
            )
            controller?.finishRealtimeTurn(id: turnID, feedback: feedback, fromPhone: true)
            link.send(.turnDone(turnID: turnID, feedback: feedback))
            removeTurnCache(for: turnID)
            try? await session?.clearAudioBuffer()

        case .interrupt:
            await interruptCurrentTurn(notifyLinks: true)

        case .identify(let memberName, let deviceID):
            if let controller {
                _ = await controller.identifyConnectedDevice(memberName: memberName, deviceID: deviceID)
            }

        case .textTurn(let turnID, let text, let speakReply):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 240 else {
                link.send(.error(message: "请输入 1 到 240 字以内的指令"))
                return
            }
            if activeTurnID != nil || responseInFlight || slowTask != nil || localVoicePipeline.isActive {
                await interruptCurrentTurn(notifyLinks: true)
            }
            activeTurnID = turnID
            activeTurnSourceLink = link.id

            if let controller, let activePending = controller.pending,
               let intent = ExecutionPolicy.parseConfirmationIntent(trimmed) {
                let req: Request = intent == .confirm ? .confirm(activePending.id) : .cancel(activePending.id)
                let reply = await controller.handle(req) { update in
                    link.send(.toolStatus(
                        turnID: turnID,
                        label: update.message,
                        activity: update.activity ?? .acting,
                        completed: false,
                        observing: update.observing
                    ))
                }
                if speakReply && !isRealtimeReady && isLocalVoiceReady {
                    let spoken = (reply.answer ?? reply.message).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !spoken.isEmpty {
                        link.send(.assistantTranscriptDelta(turnID: turnID, delta: spoken))
                        _ = await localVoicePipeline.speakAnnouncement(turnID: turnID, text: spoken, links: [link])
                    }
                }
                guard activeTurnID == turnID else { return }
                activeTurnID = nil
                link.send(.turnDone(turnID: turnID, feedback: reply))
                return
            }

            if isRealtimeReady {
                turnUserTranscript[turnID] = trimmed
                turnAssistantTranscript[turnID] = ""
                turnActions[turnID] = []
                turnUsage[turnID] = []
                turnStartInstant[turnID] = .now
                controller?.beginRealtimeTurn(id: turnID, request: trimmed, stage: "我想想…", activity: .thinking)
                responseInFlight = true
                link.send(.toolStatus(turnID: turnID, label: "我想想…", activity: .thinking, completed: false, observing: nil))
                do {
                    let s = try await ensureSession()
                    guard activeTurnID == turnID else { return }
                    try await s.sendUserText(trimmed, createResponse: true)
                } catch {
                    guard activeTurnID == turnID else { return }
                    responseInFlight = false
                    removeTurnCache(for: turnID)
                    if speakReply && isLocalVoiceReady {
                        activeTurnID = nil
                        activeTurnSourceLink = nil
                        localVoicePipeline.startTextTurn(turnID: turnID, text: trimmed, speakReply: true, link: link) { [weak self] event in
                            self?.broadcast(event)
                        }
                    } else {
                        // Fallback seamlessly to existing CloudBrain / local pipeline on Realtime error.
                        await runFallbackTextTurn(turnID: turnID, text: trimmed, link: link, finishRealtimeTurn: true)
                    }
                }
            } else if speakReply && isLocalVoiceReady {
                activeTurnID = nil
                activeTurnSourceLink = nil
                localVoicePipeline.startTextTurn(turnID: turnID, text: trimmed, speakReply: true, link: link) { [weak self] event in
                    self?.broadcast(event)
                }
            } else {
                await runFallbackTextTurn(turnID: turnID, text: trimmed, link: link, finishRealtimeTurn: false)
            }

        case .confirm(let id):
            guard let controller else { return }
            let turnID = UUID()
            let reply = await controller.handle(.confirm(id)) { update in
                link.send(.toolStatus(turnID: turnID, label: update.message,
                                      activity: update.activity ?? .acting, completed: false, observing: update.observing))
            }
            link.send(.turnDone(turnID: turnID, feedback: reply))

        case .cancelPending(let id):
            guard let controller else { return }
            let turnID = UUID()
            let reply = await controller.handle(.cancel(id))
            link.send(.turnDone(turnID: turnID, feedback: reply))

        case .imageTurn(let turnID, let question, let jpeg):
            guard let controller else { return }
            if activeTurnID != nil || responseInFlight || slowTask != nil || localVoicePipeline.isActive {
                await interruptCurrentTurn(notifyLinks: true)
            }
            activeTurnID = turnID
            activeTurnSourceLink = link.id
            // Immediate server receipt acknowledgement so iPhone knows the sketch/image arrived cleanly.
            link.send(.toolStatus(
                turnID: turnID,
                label: "已收到图片/涂鸦，正在处理…",
                activity: .looking,
                completed: false,
                observing: nil
            ))
            let reply = await controller.handle(
                .imageQuestion(question: question, jpeg: jpeg),
                turnID: turnID,
                progress: { [weak self] update in
                    guard self?.activeTurnID == turnID else { return }
                    link.send(.toolStatus(
                        turnID: turnID,
                        label: update.message,
                        activity: update.activity ?? .looking,
                        completed: false,
                        observing: update.observing
                    ))
                },
                auditSource: .iphone
            )
            guard activeTurnID == turnID else { return }
            if let attachments = reply.attachments {
                for attachment in attachments {
                    _ = link.sendAttachment(turnID: turnID, attachment: attachment)
                }
            }
            let cleanReply = reply.withoutAttachments()
            let spokenAnswer = (cleanReply.answer ?? cleanReply.message).trimmingCharacters(in: .whitespacesAndNewlines)
            let userLabel = question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "拍图提问"
                : "拍图提问：\(question.trimmingCharacters(in: .whitespacesAndNewlines))"

            if isRealtimeReady, !spokenAnswer.isEmpty {
                turnUserTranscript[turnID] = userLabel
                turnAssistantTranscript[turnID] = ""
                turnActions[turnID] = cleanReply.actions ?? ["视觉识别"]
                turnUsage[turnID] = []
                turnStartInstant[turnID] = .now
                // VisionRouter already wrote the redacted audit entry inside controller.handle(.imageQuestion).
                turnDelegatedAuditTools[turnID] = 1
                turnTotalTools[turnID] = 1
                responseInFlight = true
                do {
                    let s = try await ensureSession()
                    guard activeTurnID == turnID else { return }
                    s.recordSummary(turnID: turnID, user: userLabel, assistant: spokenAnswer)
                    let prompt = "【拍图识别结果】用户\(userLabel)。识别结论：\(spokenAnswer)。请用简洁自然的中文口语直接在当前对话回复用户（禁止调用 speaker_announce 或通过家庭音箱外放），后续若用户追问请结合该结论回答。"
                    try await s.sendUserText(prompt, createResponse: true)
                    return
                } catch {
                    guard activeTurnID == turnID else { return }
                    responseInFlight = false
                    removeTurnCache(for: turnID)
                    activeTurnID = nil
                    link.send(.turnDone(turnID: turnID, feedback: cleanReply))
                    return
                }
            }

            if !isRealtimeReady, isLocalVoiceReady, !spokenAnswer.isEmpty {
                link.send(.assistantTranscriptDelta(turnID: turnID, delta: spokenAnswer))
                _ = await localVoicePipeline.speakAnnouncement(turnID: turnID, text: spokenAnswer, links: [link])
                guard activeTurnID == turnID else { return }
            }

            activeTurnID = nil
            link.send(.turnDone(turnID: turnID, feedback: cleanReply))
        }
    }

    private func runFallbackTextTurn(turnID: UUID, text: String, link: RealtimeLink, finishRealtimeTurn: Bool) async {
        guard let controller else { return }
        let reply = await controller.handle(.text(text), progress: { [weak self] update in
            guard self?.activeTurnID == turnID else { return }
            link.send(.toolStatus(
                turnID: turnID,
                label: update.message,
                activity: update.activity ?? .acting,
                completed: false,
                observing: update.observing
            ))
        })
        guard activeTurnID == turnID else { return }
        if let pendingID = reply.pending {
            link.send(.pending(id: pendingID, summary: reply.answer ?? reply.message))
        }
        if let scene = reply.phoneScene {
            link.send(.phoneScene(name: scene))
        }
        if let attachments = reply.attachments {
            for attachment in attachments {
                _ = link.sendAttachment(turnID: turnID, attachment: attachment)
            }
        }
        activeTurnID = nil
        if finishRealtimeTurn {
            controller.finishRealtimeTurn(id: turnID, feedback: reply, fromPhone: true)
        }
        link.send(.turnDone(turnID: turnID, feedback: reply.withoutAttachments()))
    }

    func interruptCurrentTurn(notifyLinks: Bool) async {
        // Retire the old turn before any network await can admit a new one.
        let interruptedID = localVoicePipeline.activeTurnID ?? activeTurnID
        let clearAudio = audioBuffered
        let cancelResponse = responseInFlight
        audioBuffered = false
        responseInFlight = false
        lastAudioTurnID = nil
        lastAudioItemID = nil
        announcementTask?.cancel()
        announcementTask = nil
        localVoicePipeline.cancelAnnouncement()
        toolTask?.cancel()
        toolTask = nil
        if localVoicePipeline.isActive {
            localVoicePipeline.interrupt(notifyLinks: false) { _ in }
        }
        let hadSlowOrToolInFlight = slowTask != nil || toolTask != nil
        slowTaskToken = UUID()
        controller?.activeDesktopCancelToken?.cancel()
        controller?.activeDesktopCancelToken = nil
        slowTask?.cancel()
        slowTask = nil
        if hadSlowOrToolInFlight {
            session?.recordSummary(
                turnID: interruptedID ?? UUID(),
                user: "任务打断",
                assistant: "刚才的识图或后台桌面任务已取消，后台不再运行，不会自动补发。"
            )
        }
        pendingAudioFrames.removeAll()
        if let turnID = activeTurnID {
            let partial = turnAssistantTranscript[turnID] ?? ""
            let fb = Feedback(partial.isEmpty ? "已打断" : partial, answer: partial.isEmpty ? "已打断" : partial, warning: true)
            recordRealtimeAudit(
                turnID: turnID,
                userText: turnUserTranscript[turnID] ?? "",
                answerText: partial.isEmpty ? "已打断" : partial,
                actions: turnActions[turnID] ?? [],
                verified: false,
                canceled: true
            )
            controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
            activeTurnID = nil
            removeTurnCache(for: turnID)
        }
        controller?.wakeWordEngine.setPlaybackActive(false)
        controller?.interrupt()
        if notifyLinks {
            broadcast(.interrupted(turnID: interruptedID))
        }
        if cancelResponse { try? await session?.cancelResponse() }
        if clearAudio { try? await session?.clearAudioBuffer() }
    }

    // MARK: - Realtime Server Events

    private func handleRealtimeEvent(_ event: RealtimeEvent) {
        switch event {
        case .sessionCreated, .sessionUpdated, .responseCreated:
            break

        case .inputAudioCommitted(let itemID):
            // Commit acknowledgements are FIFO; ASR deltas/completions are not.
            guard !pendingInputTurns.isEmpty else { return }
            let id = pendingInputTurns.removeFirst()
            guard turnUserTranscript[id] != nil else { return }
            lastAudioTurnID = id
            lastAudioItemID = itemID

        case .inputAudioTranscriptionDelta(let itemID, let delta):
            guard let turnID = lastAudioTurnID, itemID == lastAudioItemID, !delta.isEmpty else { return }
            let combined = (turnUserTranscript[turnID] ?? "") + delta
            turnUserTranscript[turnID] = combined
            controller?.updateRealtimeUserTranscript(id: turnID, text: combined)
            broadcast(.userTranscript(turnID: turnID, text: combined, isFinal: false))

        case .inputAudioTranscriptionCompleted(let itemID, let transcript):
            guard let turnID = lastAudioTurnID, itemID == lastAudioItemID, !transcript.isEmpty else { return }
            turnUserTranscript[turnID] = transcript
            session?.updateSummaryUser(turnID: turnID, user: transcript)
            controller?.updateRealtimeUserTranscript(id: turnID, text: transcript)
            broadcast(.userTranscript(turnID: turnID, text: transcript, isFinal: true))
            if let controller, controller.pending != nil,
               ExecutionPolicy.parseConfirmationIntent(transcript) == .cancel {
                let cancelled = controller.cancelPendingFromRealtime()
                if cancelled && activeTurnID == turnID {
                    responseInFlight = false
                    toolTask?.cancel()
                    toolTask = nil
                    turnActions[turnID, default: []].append("已取消待确认操作")
                    turnAssistantTranscript[turnID] = "好的，已取消。"
                    controller.appendRealtimeAssistantDelta(id: turnID, delta: "好的，已取消。")
                    broadcast(.assistantTranscriptDelta(turnID: turnID, delta: "好的，已取消。"))
                    Task { @MainActor [weak self] in
                        try? await self?.session?.cancelResponse()
                    }
                    finalizeTurn(turnID: turnID)
                }
            }

        case .outputAudioDelta(_, let pcm):
            guard activeTurnID != nil, responseInFlight else { return }
            controller?.wakeWordEngine.setPlaybackActive(true)
            for link in links.values {
                link.sendAudioDown(pcm)
            }

        case .outputAudioDone:
            controller?.wakeWordEngine.setPlaybackActive(false)
            guard let turnID = activeTurnID, responseInFlight else { return }
            broadcast(.assistantAudioDone(turnID: turnID))

        case .outputAudioTranscriptDelta(_, let delta):
            guard let turnID = activeTurnID, responseInFlight, !delta.isEmpty else { return }
            turnAssistantTranscript[turnID, default: ""] += delta
            controller?.appendRealtimeAssistantDelta(id: turnID, delta: delta)
            broadcast(.assistantTranscriptDelta(turnID: turnID, delta: delta))

        case .outputAudioTranscriptDone(_, let transcript):
            guard let turnID = activeTurnID, responseInFlight, !transcript.isEmpty else { return }
            if (turnAssistantTranscript[turnID] ?? "").isEmpty {
                turnAssistantTranscript[turnID] = transcript
                controller?.appendRealtimeAssistantDelta(id: turnID, delta: transcript)
                broadcast(.assistantTranscriptDelta(turnID: turnID, delta: transcript))
            }

        case .functionCallArgumentsDone:
            break

        case .responseDone(_, let status, let calls, let usage):
            if status == "cancelled" {
                // Cancelled events belong to an interrupted response — never clobber a newly started turn.
                return
            }
            guard let turnID = activeTurnID, responseInFlight else { return }
            if let usage {
                turnUsage[turnID, default: []].append(usage)
            }
            if !calls.isEmpty {
                toolTask = Task { @MainActor [weak self] in
                    await self?.executeToolCalls(calls, for: turnID)
                }
                return
            }
            responseInFlight = false
            finalizeTurn(turnID: turnID)

        case .error(let code, let message):
            // A previous response may have finished just before our cancel reached the server.
            guard code != "response_cancel_not_active" else { return }
            responseInFlight = false
            controller?.wakeWordEngine.setPlaybackActive(false)
            broadcast(.error(message: message))
            if let turnID = activeTurnID {
                pendingInputTurns.removeAll { $0 == turnID }
                let fb = Feedback(message, answer: message, provider: model.label, warning: true)
                recordRealtimeAudit(
                    turnID: turnID,
                    userText: turnUserTranscript[turnID] ?? "",
                    answerText: message,
                    actions: turnActions[turnID] ?? [],
                    verified: false,
                    canceled: false
                )
                controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
                broadcast(.turnDone(turnID: turnID, feedback: fb))
                activeTurnID = nil
                removeTurnCache(for: turnID)
            }

        case .disconnected(let reason):
            pendingInputTurns.removeAll()
            lastAudioTurnID = nil
            lastAudioItemID = nil
            responseInFlight = false
            controller?.wakeWordEngine.setPlaybackActive(false)
            if let turnID = activeTurnID {
                let msg = "实时语音连接中断" + (reason.map { "：\($0)" } ?? "")
                let fb = Feedback(msg, answer: msg, provider: model.label, warning: true)
                recordRealtimeAudit(
                    turnID: turnID,
                    userText: turnUserTranscript[turnID] ?? "",
                    answerText: msg,
                    actions: turnActions[turnID] ?? [],
                    verified: false,
                    canceled: false
                )
                controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
                broadcast(.turnDone(turnID: turnID, feedback: fb))
                activeTurnID = nil
                removeTurnCache(for: turnID)
            }
        }
    }

    private func finalizeTurn(turnID: UUID) {
        controller?.wakeWordEngine.setPlaybackActive(false)
        let userText = turnUserTranscript[turnID] ?? ""
        let answerText = (turnAssistantTranscript[turnID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let actions = turnActions[turnID] ?? []
        let usages = turnUsage[turnID] ?? []
        let usageText: String? = usages.isEmpty ? nil : {
            let inTok = usages.reduce(0) { $0 + $1.inputTokens }
            let outTok = usages.reduce(0) { $0 + $1.outputTokens }
            let inAudio = usages.reduce(0) { $0 + $1.inputAudioTokens }
            let inCached = usages.reduce(0) { $0 + $1.inputCachedTokens }
            let outAudio = usages.reduce(0) { $0 + $1.outputAudioTokens }
            let dollars = usages.reduce(0.0) { $0 + $1.dollars }
            return String(format: "%@ · %d 入(%d音/%d缓存) / %d 出(%d音) · 约 $%.4f",
                          model.label, inTok, inAudio, inCached, outTok, outAudio, dollars)
        }()

        if !userText.isEmpty || !answerText.isEmpty {
            session?.recordSummary(turnID: turnID, user: userText.isEmpty ? "语音指令" : userText, assistant: answerText)
        }

        let finalMessage = answerText.isEmpty ? (actions.last ?? "已完成") : answerText
        let verified = !turnFailedVerification.contains(turnID)
        recordRealtimeAudit(
            turnID: turnID,
            userText: userText,
            answerText: finalMessage,
            actions: actions,
            verified: verified,
            canceled: false
        )
        let feedback = Feedback(
            finalMessage,
            transcript: userText.isEmpty ? nil : userText,
            answer: finalMessage,
            actions: actions.isEmpty ? nil : actions,
            provider: model.label,
            usage: usageText
        )
        controller?.finishRealtimeTurn(id: turnID, feedback: feedback, fromPhone: true)
        broadcast(.turnDone(turnID: turnID, feedback: feedback))
        activeTurnID = nil
        pruneTurnCache(keepingLatest: turnID)
    }

    private func recordRealtimeAudit(
        turnID: UUID,
        userText: String,
        answerText: String,
        actions: [String],
        verified: Bool,
        canceled: Bool
    ) {
        guard let controller, !turnAuditLogged.contains(turnID) else { return }
        turnAuditLogged.insert(turnID)

        let totalTools = turnTotalTools[turnID] ?? 0
        let delegatedTools = turnDelegatedAuditTools[turnID] ?? 0
        if totalTools > 0 && delegatedTools >= totalTools && verified && !canceled {
            // Every tool in this turn already recorded its own redacted audit entry (assistant_config / visionRouter).
            return
        }

        let latencyMs: Int
        if let start = turnStartInstant[turnID] {
            let comps = start.duration(to: .now).components
            latencyMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
        } else {
            latencyMs = 0
        }

        let actorName = controller.memberName.isEmpty ? "默认成员" : controller.memberName
        let cleanUser = AssistantConfigSummary.redactSensitive(userText.trimmingCharacters(in: .whitespacesAndNewlines))
        let cleanAnswer = AssistantConfigSummary.redactSensitive(answerText.trimmingCharacters(in: .whitespacesAndNewlines))
        let requestPart = cleanUser.isEmpty ? "语音指令" : cleanUser
        let rawSummary = cleanAnswer.isEmpty ? requestPart : "\(requestPart) → \(cleanAnswer)"
        let safeSummary = String(rawSummary.prefix(220))
        let safeActions = actions.map { AssistantConfigSummary.redactSensitive($0) }

        controller.recordAuditEntry(AuditLogEntry(
            memberName: actorName,
            source: .iphone,
            route: .realtime,
            outbound: .cloud,
            summary: safeSummary,
            actionsExecuted: safeActions,
            verified: verified,
            latencyMs: latencyMs,
            canceled: canceled
        ))
    }

    private func removeTurnCache(for turnID: UUID) {
        turnUserTranscript.removeValue(forKey: turnID)
        turnAssistantTranscript.removeValue(forKey: turnID)
        turnActions.removeValue(forKey: turnID)
        turnUsage.removeValue(forKey: turnID)
        turnStartInstant.removeValue(forKey: turnID)
        turnAuditLogged.remove(turnID)
        turnDelegatedAuditTools.removeValue(forKey: turnID)
        turnTotalTools.removeValue(forKey: turnID)
        turnFailedVerification.remove(turnID)
    }

    private func pruneTurnCache(keepingLatest turnID: UUID) {
        completedTurnOrder.append(turnID)
        while completedTurnOrder.count > 6 {
            let stale = completedTurnOrder.removeFirst()
            if stale == activeTurnID || stale == lastAudioTurnID { continue }
            removeTurnCache(for: stale)
        }
    }

    private func finishTurnWithError(turnID: UUID, message: String, to link: RealtimeLink) {
        controller?.wakeWordEngine.setPlaybackActive(false)
        let fb = Feedback(message, answer: message, provider: readyModelLabel, warning: true)
        recordRealtimeAudit(
            turnID: turnID,
            userText: turnUserTranscript[turnID] ?? "",
            answerText: message,
            actions: turnActions[turnID] ?? [],
            verified: false,
            canceled: false
        )
        controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
        link.send(.turnDone(turnID: turnID, feedback: fb))
        if activeTurnID == turnID { activeTurnID = nil }
        removeTurnCache(for: turnID)
    }

    // MARK: - Hybrid Fast / Slow Tool Execution

    private func executeToolCalls(_ calls: [RealtimeFunctionCall], for turnID: UUID) async {
        var outputs = [(callID: String, output: String)]()
        for call in calls {
            guard activeTurnID == turnID else { return }
            let result = await runSingleTool(call, turnID: turnID)
            outputs.append((callID: call.callID, output: result))
        }
        guard activeTurnID == turnID else { return }
        do {
            let s = try await ensureSession()
            guard activeTurnID == turnID, !Task.isCancelled else { return }
            try await s.submitFunctionCallOutputs(outputs, createResponse: true)
        } catch {
            guard activeTurnID == turnID, !Task.isCancelled else { return }
            responseInFlight = false
            controller?.wakeWordEngine.setPlaybackActive(false)
            let fb = Feedback(error.localizedDescription, answer: error.localizedDescription, provider: model.label, warning: true)
            recordRealtimeAudit(
                turnID: turnID,
                userText: turnUserTranscript[turnID] ?? "",
                answerText: error.localizedDescription,
                actions: turnActions[turnID] ?? [],
                verified: false,
                canceled: false
            )
            controller?.finishRealtimeTurn(id: turnID, feedback: fb, fromPhone: true)
            broadcast(.turnDone(turnID: turnID, feedback: fb))
            activeTurnID = nil
            removeTurnCache(for: turnID)
        }
    }

    /// Exposed internally so unit tests can associate a turn's original user utterance before calling `runSingleTool`.
    func setTurnUserTranscriptForTesting(_ text: String, turnID: UUID) {
        turnUserTranscript[turnID] = text
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return true }
        return false
    }

    /// Exposed internally so unit tests can directly verify fast/slow tool dispatch and safety clarifications.
    func runSingleTool(_ call: RealtimeFunctionCall, turnID: UUID) async -> String {
        turnTotalTools[turnID, default: 0] += 1
        let args = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any]) ?? [:]

        // Deterministic pending-confirmation cancellation guard:
        // When an active pending confirmation exists and the user says "取消 / 算了 / 别执行",
        // ALWAYS cancel the pending action and NEVER let a hallucinated tool (e.g. `memory_manage`) fire!
        if call.name != "confirm_pending",
           let controller, controller.pending != nil,
           let rawUtterance = turnUserTranscript[turnID],
           ExecutionPolicy.parseConfirmationIntent(rawUtterance) == .cancel {
            let cancelled = controller.cancelPendingFromRealtime()
            emitToolStatus(turnID: turnID, label: "已取消待确认操作", activity: .acting, completed: true)
            return Self.json([
                "ok": true,
                "cancelled": cancelled,
                "intercepted_pending_cancel": true,
                "spoken": "好的，已取消。",
                "instruction": "已取消当前待确认操作，严禁保存记忆或执行其他动作，请直接简短回复「好的，已取消。」"
            ])
        }

        switch call.name {
        case "control_home":
            return await executeHomeTool(args: args, turnID: turnID)
        case "confirm_pending":
            return await executeConfirmPendingTool(args: args, turnID: turnID)
        case "mac_dangerous":
            return executeMacDangerousTool(args: args, turnID: turnID)
        case "media_control":
            return await executeMediaTool(args: args, turnID: turnID)
        case "mac_control":
            return await executeMacTool(args: args, turnID: turnID)
        case "library_search":
            return executeLibrarySearchTool(args: args, turnID: turnID)
        case "family_utility":
            return await executeFamilyUtilityTool(args: args, turnID: turnID)
        case "desktop_task":
            return startSlowDesktopTool(args: args, turnID: turnID)
        case "memory_manage":
            return await executeMemoryTool(args: args, turnID: turnID)
        case CompatibleBrain.assistantConfigToolName:
            return await executeAssistantConfigTool(args: args, turnID: turnID)
        case CompatibleBrain.cameraLookToolName:
            return await executeCameraLookTool(args: args, turnID: turnID)
        case CompatibleBrain.cameraPTZToolName:
            return await executeCameraPTZTool(args: args, turnID: turnID)
        case CompatibleBrain.familyMemberToolName:
            return await executeFamilyMemberTool(args: args, turnID: turnID)
        case CompatibleBrain.speakerAnnounceToolName:
            return await executeSpeakerAnnounceTool(args: args, turnID: turnID)
        case CompatibleBrain.sendMacScreenToolName:
            return await executeSendMacScreenTool(args: args, turnID: turnID)
        case CompatibleBrain.sendLibraryFileToolName:
            return await executeSendLibraryFileTool(args: args, turnID: turnID)
        case CompatibleBrain.generateImageToolName:
            return await executeGenerateImageTool(args: args, turnID: turnID)
        case CompatibleBrain.macCanvasToolName:
            return await executeMacCanvasTool(args: args, turnID: turnID)
        case "vault_notes":
            return await executeVaultTool(args: args, turnID: turnID)
        case "mcp_tool":
            return await executeMCPTool(args: args, turnID: turnID)
        default:
            return Self.json(["ok": false, "error": "未知工具：\(call.name)"])
        }
    }

    private func executeMemoryTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢还没准备好"]) }
        let action = (args["action"] as? String ?? "").lowercased()
        let member = controller.memberName.isEmpty ? nil : controller.memberName
        switch action {
        case "remember":
            let utterance = turnUserTranscript[turnID] ?? ""
            if ExecutionPolicy.isMemoryWriteSuppressedByUtterance(utterance) {
                return Self.json(["ok": false, "suppressed": true, "spoken": "好的，这条我先不记下来。"])
            }
            let key = (args["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (args["value"] as? String ?? args["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let scope = MemoryScope.parse(args["scope"] as? String, member: member)
            do {
                let item: MemoryItem
                if key.isEmpty {
                    item = try await controller.memoryStore.rememberFact(value, scope: scope)
                } else {
                    item = try await controller.memoryStore.remember(key: key, value: value, scope: scope)
                }
                await reloadExtensionContext(pushSessionUpdate: false)
                emitToolStatus(turnID: turnID, label: "已记住「\(item.key)」", activity: .acting, completed: true)
                return Self.json(["ok": true, "scope": item.scope.label, "key": item.key, "value": item.value, "spoken": "好，记住了。"])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        case "search", "recall":
            let query = args["query"] as? String ?? (args["key"] as? String ?? "")
            let hits = await controller.memoryStore.search(query: query, member: member, limit: 8)
            emitToolStatus(turnID: turnID, label: "查到 \(hits.count) 条本机记忆", activity: .looking, completed: true)
            let rows = hits.map { ["scope": $0.scope.label, "key": $0.key, "value": $0.value] }
            return Self.json(["ok": true, "items": rows])
        case "list":
            let all = await controller.memoryStore.list(member: member)
            let rows = all.prefix(20).map { ["scope": $0.scope.label, "key": $0.key, "value": $0.value] }
            return Self.json(["ok": true, "count": all.count, "items": rows])
        case "forget":
            let key = args["key"] as? String ?? (args["query"] as? String ?? (args["content"] as? String ?? ""))
            do {
                let removed = try await controller.memoryStore.forget(keyOrID: key, member: member)
                if removed { await reloadExtensionContext(pushSessionUpdate: false) }
                emitToolStatus(turnID: turnID, label: removed ? "已忘掉「\(key)」" : "没找到「\(key)」相关记忆", activity: .acting, completed: true)
                return Self.json([
                    "ok": removed,
                    "removed": removed,
                    "key": key,
                    "spoken": removed ? "好，这条我帮你在本地忘掉了。" : "我翻了一下本机记忆，没找到相关那条。"
                ])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        default:
            return Self.json(["ok": false, "error": "这个记忆操作暂时不支持"])
        }
    }

    private func executeAssistantConfigTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢还没准备好"]) }
        let rawAction = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let action = AssistantConfigAction(rawValue: rawAction) else {
            return Self.json(["ok": false, "error": "不支持的配置操作：\(rawAction)"])
        }
        let payload = AssistantConfigPayload(
            action: action,
            userTitle: args["user_title"] as? String,
            assistantName: args["assistant_name"] as? String,
            style: args["style"] as? String,
            customTrait: args["custom_trait"] as? String,
            memberName: args["member_name"] as? String,
            role: args["role"] as? String,
            bindCurrentDevice: args["bind_current_device"] as? Bool,
            room: args["room"] as? String,
            deviceName: args["device_name"] as? String,
            deviceNames: args["device_names"] as? [String],
            aliasMode: args["alias_mode"] as? String,
            dataPolicy: args["data_policy"] as? String,
            allowLAN: args["allow_lan"] as? Bool,
            allowRemoteInLocal: args["allow_remote_in_local"] as? Bool,
            confirmationMode: args["confirmation_mode"] as? String,
            wakeWordEnabled: args["wake_word_enabled"] as? Bool,
            wakeWords: args["wake_words"] as? [String],
            voicePreset: args["voice_preset"] as? String,
            ttsEnabled: args["tts_enabled"] as? Bool,
            routineName: args["routine_name"] as? String,
            triggers: args["triggers"] as? [String],
            description: args["description"] as? String,
            cameraName: args["camera_name"] as? String,
            privacyZone: args["privacy_zone"] as? Bool,
            speakerName: args["speaker_name"] as? String,
            imageModel: args["image_model"] as? String,
            imageSize: args["image_size"] as? String,
            imageQuality: args["image_quality"] as? String,
            canvasMode: args["canvas_mode"] as? String
        )
        let utterance = turnUserTranscript[turnID] ?? action.label
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let result = try await controller.performAssistantConfig(
                payload,
                entry: .realtime,
                sentence: utterance,
                source: .iphone,
                speechStore: controller.speechCredentialStore
            )
            emitToolStatus(turnID: turnID, label: result.auditAction, activity: .acting, completed: true)
            return Self.json([
                "ok": !result.denied,
                "spoken": result.spoken
            ])
        } catch {
            return Self.json(["ok": false, "error": error.localizedDescription])
        }
    }

    private func executeCameraLookTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let camera = (args["camera"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let question = (args["question"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sendPhoto = args["send_photo"] as? Bool ?? false
        let utterance = turnUserTranscript[turnID] ?? question
        emitToolStatus(turnID: turnID, label: sendPhoto ? "正在拍图并发送…" : "正在查看摄像头画面…", activity: .looking, completed: false)
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let result = try await controller.performCameraLook(
                cameraQuery: camera,
                question: question.isEmpty ? "看看画面里现在是什么情况" : question,
                utterance: utterance,
                source: .iphone,
                sendPhoto: sendPhoto
            )
            if let attachment = result.attachment {
                emitAttachment(turnID: turnID, attachment: attachment)
            }
            emitToolStatus(turnID: turnID, label: result.actionLabel, activity: .looking, completed: true)
            return Self.json([
                "ok": !result.warning,
                "photo_sent": result.attachment != nil,
                "spoken": result.answer
            ])
        } catch {
            if Self.isCancellationError(error) {
                let cancelMsg = "该摄像头识图任务已取消，后台不再运行。"
                emitToolStatus(turnID: turnID, label: cancelMsg, activity: .looking, completed: true)
                return Self.json([
                    "ok": false,
                    "cancelled": true,
                    "running_in_background": false,
                    "error": cancelMsg,
                    "instruction": "该任务已取消，后台不再运行，严禁声称仍在后台处理或稍后自动补发；请如实告知用户已取消并询问是否需要重新查看。"
                ])
            }
            emitToolStatus(turnID: turnID, label: error.localizedDescription, activity: .looking, completed: true)
            return Self.json(["ok": false, "running_in_background": false, "error": error.localizedDescription])
        }
    }

    private func executeCameraPTZTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let rawAction = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let action = CameraPTZAction(rawValue: rawAction) else {
            return Self.json(["ok": false, "error": "不支持的云台动作：\(rawAction)"])
        }
        let payload = CameraPTZPayload(
            camera: args["camera"] as? String,
            action: action,
            preset: args["preset"] as? String,
            mode: args["mode"] as? String
        )
        let utterance = turnUserTranscript[turnID] ?? action.label
        emitToolStatus(
            turnID: turnID,
            label: action.isReadOnly ? "正在查询摄像头云台状态…" : "正在执行摄像头云台操作…",
            activity: action.isReadOnly ? .looking : .acting,
            completed: false
        )
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let outcome = try await controller.performCameraPTZ(
                payload,
                utterance: utterance,
                source: .iphone
            )
            emitToolStatus(
                turnID: turnID,
                label: outcome.actionLabel,
                activity: action.isReadOnly ? .looking : .acting,
                completed: true
            )
            return Self.json([
                "ok": !outcome.warning,
                "verified": outcome.verified,
                "spoken": outcome.answer
            ])
        } catch {
            emitToolStatus(turnID: turnID, label: error.localizedDescription, activity: .acting, completed: true)
            return Self.json(["ok": false, "verified": false, "error": error.localizedDescription])
        }
    }

    private func executeFamilyMemberTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let rawAction = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let action = FamilyMemberAction(rawValue: rawAction) else {
            return Self.json(["ok": false, "error": "不支持的成员档案操作：\(rawAction)"])
        }
        let payload = FamilyMemberPayload(
            action: action,
            name: args["name"] as? String,
            aliases: args["aliases"] as? [String],
            relationship: args["relationship"] as? String,
            role: args["role"] as? String,
            preferences: args["preferences"] as? [String],
            visualTraits: args["visual_traits"] as? String,
            visualRecognitionOptIn: args["visual_recognition_opt_in"] as? Bool
        )
        let utterance = turnUserTranscript[turnID] ?? action.label
        emitToolStatus(
            turnID: turnID,
            label: "正在\(action.label)…",
            activity: action.isReadOnly ? .looking : .acting,
            completed: false
        )
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let outcome = try await controller.performFamilyMember(
                payload,
                utterance: utterance,
                source: .iphone
            )
            emitToolStatus(
                turnID: turnID,
                label: outcome.actionLabel,
                activity: action.isReadOnly ? .looking : .acting,
                completed: true
            )
            return Self.json([
                "ok": !outcome.warning,
                "spoken": outcome.answer
            ])
        } catch {
            emitToolStatus(turnID: turnID, label: error.localizedDescription, activity: .acting, completed: true)
            return Self.json(["ok": false, "error": error.localizedDescription])
        }
    }

    private func executeSendMacScreenTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let utterance = turnUserTranscript[turnID] ?? (args["reason"] as? String ?? "截屏发我")
        emitToolStatus(turnID: turnID, label: "正在截取 Mac 屏幕并发送…", activity: .looking, completed: false)
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let result = try await controller.performSendMacScreen(utterance: utterance, source: .iphone)
            if let attachment = result.attachment {
                emitAttachment(turnID: turnID, attachment: attachment)
            }
            emitToolStatus(turnID: turnID, label: result.actionLabel, activity: .looking, completed: true)
            return Self.json([
                "ok": !result.warning,
                "photo_sent": result.attachment != nil,
                "spoken": result.answer
            ])
        } catch {
            if Self.isCancellationError(error) {
                let cancelMsg = "该截屏发送任务已取消，后台不再运行。"
                emitToolStatus(turnID: turnID, label: cancelMsg, activity: .looking, completed: true)
                return Self.json([
                    "ok": false,
                    "cancelled": true,
                    "running_in_background": false,
                    "error": cancelMsg,
                    "instruction": "该任务已取消，后台不再运行，严禁声称仍在后台处理或稍后自动补发。"
                ])
            }
            emitToolStatus(turnID: turnID, label: error.localizedDescription, activity: .looking, completed: true)
            return Self.json(["ok": false, "running_in_background": false, "error": error.localizedDescription])
        }
    }

    private func executeSendLibraryFileTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let rel = (args["relative_path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let query = rel.isEmpty ? (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : rel
        let utterance = turnUserTranscript[turnID] ?? query
        emitToolStatus(turnID: turnID, label: "正在查找并打包白名单文件…", activity: .looking, completed: false)
        turnDelegatedAuditTools[turnID, default: 0] += 1
        let result = await controller.performSendLibraryFile(
            queryOrPath: query,
            utterance: utterance,
            source: .iphone
        )
        if let attachment = result.attachment {
            emitAttachment(turnID: turnID, attachment: attachment)
        }
        emitToolStatus(turnID: turnID, label: result.actionLabel, activity: .acting, completed: true)
        return Self.json([
            "ok": !result.warning,
            "file_sent": result.attachment != nil,
            "filename": result.attachment?.filename ?? "",
            "spoken": result.answer
        ])
    }

    private func executeGenerateImageTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let prompt = (args["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let size = args["size"] as? String
        let quality = args["quality"] as? String
        let model = args["model"] as? String
        let showOnMac = (args["show_on_mac"] as? Bool) ?? false
        let utterance = turnUserTranscript[turnID] ?? prompt
        emitToolStatus(turnID: turnID, label: "正在为你画图…", activity: .acting, completed: false)
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let result = try await controller.performGenerateImage(
                prompt: prompt,
                size: size,
                quality: quality,
                model: model,
                showOnMac: showOnMac,
                utterance: utterance,
                source: .iphone
            )
            if let attachment = result.attachment {
                emitAttachment(turnID: turnID, attachment: attachment)
            }
            emitToolStatus(turnID: turnID, label: result.actionLabel, activity: .acting, completed: true)
            return Self.json([
                "ok": !result.warning,
                "photo_sent": result.attachment != nil,
                "shown_on_mac": showOnMac && result.attachment != nil,
                "spoken": result.answer
            ])
        } catch {
            if Self.isCancellationError(error) {
                let cancelMsg = "该生图任务已取消，后台不再运行。"
                emitToolStatus(turnID: turnID, label: cancelMsg, activity: .acting, completed: true)
                return Self.json([
                    "ok": false,
                    "cancelled": true,
                    "running_in_background": false,
                    "photo_sent": false,
                    "error": cancelMsg,
                    "instruction": "该任务已取消，后台不再运行，严禁声称仍在后台生成或稍后自动补发。"
                ])
            }
            let safeError = AuditRedactor.redact(error.localizedDescription, maxLength: 160)
            emitToolStatus(turnID: turnID, label: safeError, activity: .acting, completed: true)
            return Self.json(["ok": false, "running_in_background": false, "photo_sent": false, "error": safeError])
        }
    }

    private func executeMacCanvasTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let rawAction = (args["action"] as? String ?? "draw").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let action = CanvasSketch.Action(rawValue: rawAction) else {
            return Self.json(["ok": false, "error": "不支持的画板动作：\(rawAction)"])
        }
        let utterance = turnUserTranscript[turnID] ?? action.label
        let spec: CanvasSketch.Spec?
        var renderedShapeCount = 0
        var droppedShapeCount = 0
        if action == .draw {
            let lossy = CanvasSketch.Shape.decodeLossy(from: args["shapes"])
            renderedShapeCount = lossy.shapes.count
            droppedShapeCount = lossy.droppedCount
            spec = CanvasSketch.Spec(
                title: args["title"] as? String,
                body: args["body"] as? String,
                theme: CanvasSketch.Theme.parse(args["theme"] as? String),
                shapes: lossy.shapes
            )
        } else {
            spec = nil
        }
        emitToolStatus(turnID: turnID, label: action == .close ? "正在关闭 Mac 悬浮画板…" : "正在更新 Mac 悬浮画板…", activity: .acting, completed: false)
        turnDelegatedAuditTools[turnID, default: 0] += 1
        let result = await controller.performMacCanvas(
            action: action,
            spec: spec,
            utterance: utterance,
            source: .iphone
        )
        if let attachment = result.attachment {
            emitAttachment(turnID: turnID, attachment: attachment)
        }
        emitToolStatus(turnID: turnID, label: result.actionLabel, activity: .acting, completed: true)
        return Self.json([
            "ok": !result.warning,
            "photo_sent": result.attachment != nil,
            "shapes_rendered": renderedShapeCount,
            "shapes_dropped": droppedShapeCount,
            "spoken": result.answer
        ])
    }

    /// Pushes a Mac-side hand-drawn canvas image to all connected iPhone clients as a rich-media bubble.
    func broadcastCanvasImage(_ imageData: Data, caption: String) {
        guard !imageData.isEmpty, !links.isEmpty else { return }
        let isPNG = imageData.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
        guard let attachment = try? MediaAttachment.validated(
            kind: .image,
            filename: isPNG ? "mac-sketch.png" : "mac-sketch.jpg",
            mimeType: isPNG ? "image/png" : "image/jpeg",
            data: imageData,
            caption: caption
        ) else { return }
        let pushTurnID = UUID()
        let fb = Feedback("已从 Mac 悬浮画板同步涂鸦到手机。", answer: "已从 Mac 悬浮画板同步涂鸦到手机。", actions: [caption])
        broadcast(.mediaAttachment(turnID: pushTurnID, attachment: attachment))
        broadcast(.turnDone(turnID: pushTurnID, feedback: fb))
    }

    private func emitAttachment(turnID: UUID, attachment: MediaAttachment) {
        guard !Task.isCancelled else { return }
        controller?.appendRealtimeAttachment(id: turnID, attachment: attachment)
        broadcast(.mediaAttachment(turnID: turnID, attachment: attachment))
    }

    private func executeSpeakerAnnounceTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let message = (args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (args["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Always check the user's actual utterance (never fall back to the LLM-generated `message`),
        // so everyday Q&A, image casting, camera look, or playback failures can NEVER trigger HomePod broadcast.
        let utterance = turnUserTranscript[turnID] ?? ""
        do {
            turnDelegatedAuditTools[turnID, default: 0] += 1
            let outcome = try await controller.prepareOrPerformSpeakerAnnounce(
                message: message,
                targetQuery: target,
                utterance: utterance,
                source: .iphone
            )
            switch outcome {
            case .denied(let reason):
                emitToolStatus(turnID: turnID, label: "播报已拦截", activity: .acting, completed: true)
                return Self.json([
                    "ok": false,
                    "denied": true,
                    "spoken": reason,
                    "error": reason,
                    "instruction": "已禁止通过家庭音箱外放，请直接用当前语音对话简短回复用户。"
                ])
            case .needsConfirmation(let approval):
                controller.stageSpeakerAnnounceApproval(approval)
                broadcast(.pending(id: approval.id, summary: approval.prompt))
                emitToolStatus(turnID: turnID, label: "待确认 · \(approval.summary)", activity: .acting, completed: true)
                return Self.json([
                    "ok": true,
                    "requires_confirmation": true,
                    "pending_id": approval.id.uuidString,
                    "spoken": approval.prompt
                ])
            case .executed(let spoken, let detail):
                let cleanSpoken = HomeHub.sanitizeSpeakerAnnounceText(spoken)
                let cleanDetail = HomeHub.sanitizeSpeakerAnnounceText(detail)
                emitToolStatus(turnID: turnID, label: cleanDetail, activity: .acting, completed: true)
                return Self.json([
                    "ok": true,
                    "verified": true,
                    "spoken": cleanSpoken
                ])
            }
        } catch {
            let cleanError = HomeHub.sanitizeSpeakerAnnounceText(error.localizedDescription)
            emitToolStatus(turnID: turnID, label: cleanError, activity: .acting, completed: true)
            return Self.json(["ok": false, "verified": false, "error": cleanError])
        }
    }

    private func executeVaultTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let action = (args["action"] as? String ?? "").lowercased()
        switch action {
        case "search":
            let query = args["query"] as? String ?? ""
            emitToolStatus(turnID: turnID, label: "检索本机知识库…", activity: .looking, completed: false)
            do {
                let hits = try await controller.knowledgeVault.search(query: query, limit: 5)
                emitToolStatus(turnID: turnID, label: "知识库命中 \(hits.count) 篇", activity: .looking, completed: true)
                let rows = hits.map { ["path": $0.relativePath, "title": $0.title, "snippet": $0.snippet] }
                return Self.json(["ok": true, "hits": rows])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        case "read":
            let path = args["path"] as? String ?? ""
            emitToolStatus(turnID: turnID, label: "读取笔记…", activity: .looking, completed: false)
            do {
                let content = try await controller.knowledgeVault.readNote(relativePath: path, maxChars: 1600)
                emitToolStatus(turnID: turnID, label: "已读取笔记", activity: .looking, completed: true)
                return Self.json(["ok": true, "path": path, "content": content])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        case "append_inbox":
            if controller.activeMemberRole.isRestricted {
                return Self.json(["ok": false, "error": FamilyRole.restrictedActionPrompt])
            }
            let title = args["title"] as? String ?? ""
            let content = args["content"] as? String ?? ""
            emitToolStatus(turnID: turnID, label: "追加速记到知识库收件箱…", activity: .acting, completed: false)
            do {
                let written = try await controller.knowledgeVault.appendInboxNote(title: title, content: content)
                emitToolStatus(turnID: turnID, label: "已写入 \(written)", activity: .acting, completed: true)
                return Self.json(["ok": true, "path": written])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        default:
            return Self.json(["ok": false, "error": "不支持的知识库操作：\(action)"])
        }
    }

    private func executeMCPTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let action = (args["action"] as? String ?? "").lowercased()
        switch action {
        case "list_tools":
            emitToolStatus(turnID: turnID, label: "发现外部 MCP 工具…", activity: .looking, completed: false)
            let result = await controller.mcpRegistry.discoverTools()
            emitToolStatus(turnID: turnID, label: "发现 \(result.tools.count) 个 MCP 工具", activity: .looking, completed: true)
            let rows = result.tools.map { [
                "server": $0.serverName,
                "tool": $0.name,
                "description": $0.description,
                "read_only": $0.isReadOnly
            ] as [String: Any] }
            return Self.json(["ok": true, "tools": rows, "errors": result.errors])
        case "call":
            let server = args["server"] as? String ?? ""
            let tool = args["tool"] as? String ?? ""
            if controller.activeMemberRole.isRestricted {
                let readOnly = await controller.mcpRegistry.isToolReadOnly(serverName: server, toolName: tool)
                if readOnly != true {
                    return Self.json(["ok": false, "error": FamilyRole.restrictedActionPrompt])
                }
            }
            let toolArgs = args["arguments"] as? [String: Any] ?? [:]
            let toolArgsData = try? JSONSerialization.data(withJSONObject: toolArgs)
            emitToolStatus(turnID: turnID, label: "调用 MCP：\(server)/\(tool)…", activity: .acting, completed: false)
            do {
                let output = try await controller.mcpRegistry.call(serverName: server, toolName: tool, argumentsJSON: toolArgsData)
                emitToolStatus(turnID: turnID, label: "MCP 返回结果", activity: .acting, completed: true)
                return Self.json(["ok": true, "server": server, "tool": tool, "output": output])
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        default:
            return Self.json(["ok": false, "error": "不支持的 MCP 操作：\(action)"])
        }
    }

    private func emitToolStatus(turnID: UUID, label: String, activity: JarvisActivity, completed: Bool, observing: String? = nil) {
        guard !Task.isCancelled else { return }
        if completed {
            if turnActions[turnID]?.last != label {
                turnActions[turnID, default: []].append(label)
            }
        }
        controller?.recordRealtimeStatus(id: turnID, label: label, activity: activity, completed: completed, observing: observing)
        broadcast(.toolStatus(turnID: turnID, label: label, activity: activity, completed: completed, observing: observing))
    }

    private func executeConfirmPendingTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let decision = (args["decision"] as? String ?? "").lowercased()
        switch decision {
        case "cancel":
            let cancelled = controller.cancelPendingFromRealtime()
            emitToolStatus(turnID: turnID, label: cancelled ? "已取消待确认操作" : "当前没有待确认操作", activity: .acting, completed: true)
            return Self.json(["ok": true, "cancelled": cancelled, "spoken": cancelled ? "好的，已取消。" : "当前没有待确认的操作。"])
        case "confirm":
            do {
                guard let outcome = try await controller.confirmPendingHomeFromRealtime() else {
                    return Self.json(["ok": false, "error": "当前没有待确认的家居操作，或确认已过期。"])
                }
                for detail in outcome.details {
                    emitToolStatus(turnID: turnID, label: detail, activity: .acting, completed: true)
                }
                return Self.json([
                    "ok": !outcome.warning,
                    "verified": !outcome.warning,
                    "spoken": outcome.spoken,
                    "details": outcome.details
                ])
            } catch {
                emitToolStatus(turnID: turnID, label: error.localizedDescription, activity: .acting, completed: true)
                return Self.json(["ok": false, "error": error.localizedDescription])
            }
        default:
            return Self.json(["ok": false, "error": "不支持的确认参数：\(decision)"])
        }
    }

    private func executeMacDangerousTool(args: [String: Any], turnID: UUID) -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let rawOp = (args["operation"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let op = MacDangerousOperation(rawValue: rawOp), op != .desktopWrite else {
            return Self.json(["ok": false, "error": "不支持的高危 Mac 操作类型：\(rawOp)"])
        }
        let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = (target?.isEmpty == false) ? target : nil
        let rawUtterance = turnUserTranscript[turnID] ?? ""
        let normalizedUtterance = SpokenChineseNormalizer.normalize(rawUtterance)
        if !rawUtterance.isEmpty && (ExecutionPolicy.isWriteSuppressedByUtterance(rawUtterance) || ExecutionPolicy.isWriteSuppressedByUtterance(normalizedUtterance)) {
            emitToolStatus(turnID: turnID, label: "已拦截高危操作", activity: .acting, completed: true)
            return Self.json([
                "ok": false,
                "suppressed": true,
                "executed": false,
                "spoken": "好的，这次先不执行\(op.label)。"
            ])
        }
        let decision = ExecutionPolicy.evaluate(
            [ToolCall(.macDangerousAction, text: op.rawValue, scope: cleanTarget)],
            entry: .realtime,
            bindings: controller.bindings,
            desktopEnabled: controller.desktopEnabled,
            confirmationMode: controller.confirmationMode,
            restrictToBoundTargets: controller.restrictToBoundTargets,
            memberRole: controller.activeMemberRole
        )
        switch decision {
        case .deny(let message):
            emitToolStatus(turnID: turnID, label: "高危操作已拦截", activity: .acting, completed: true)
            return Self.json(["ok": false, "denied": true, "executed": false, "error": message, "spoken": message])
        case .requireConfirmation(_, let prompt, _):
            let sentence = normalizedUtterance.isEmpty ? prompt : normalizedUtterance
            let approval = controller.stageMacDangerousApproval(
                operation: op,
                target: cleanTarget,
                sentence: sentence,
                prompt: prompt
            )
            emitToolStatus(turnID: turnID, label: "待确认 · \(approval.summary)", activity: .acting, completed: true)
            broadcast(.pending(id: approval.id, summary: prompt))
            return Self.json([
                "ok": true,
                "requires_confirmation": true,
                "executed": false,
                "pending_id": approval.id.uuidString,
                "operation": op.rawValue,
                "prompt": prompt,
                "spoken": prompt,
                "message": "该高危操作尚未执行，已挂起等待用户明确二次确认。请用简短自然的中文询问用户：\(prompt)"
            ])
        case .allow:
            // Defense-in-depth: never directly execute dangerous Mac operations without confirmation.
            let prompt = op.confirmationPrompt(target: cleanTarget)
            let approval = controller.stageMacDangerousApproval(
                operation: op,
                target: cleanTarget,
                sentence: normalizedUtterance.isEmpty ? prompt : normalizedUtterance,
                prompt: prompt
            )
            emitToolStatus(turnID: turnID, label: "待确认 · \(approval.summary)", activity: .acting, completed: true)
            broadcast(.pending(id: approval.id, summary: prompt))
            return Self.json([
                "ok": true,
                "requires_confirmation": true,
                "executed": false,
                "pending_id": approval.id.uuidString,
                "operation": op.rawValue,
                "prompt": prompt,
                "spoken": prompt
            ])
        }
    }

    private func executeHomeTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        guard let ops = args["operations"] as? [[String: Any]], !ops.isEmpty else {
            return Self.json(["ok": false, "error": "缺少 operations 参数"])
        }
        guard ops.count <= HomeHub.maxBatchQueryTargets else {
            return Self.json(["ok": false, "error": "一次最多执行 \(HomeHub.maxBatchQueryTargets) 项米家操作"])
        }

        // Deterministic anti-accidental-write guard for Realtime `control_home` (Audit #378):
        // Inspect the original user utterance for negation/hypothetical suppression AND pure status questions
        // BEFORE dispatching any write service to Home Assistant.
        let rawUtterance = turnUserTranscript[turnID] ?? ""
        let normalizedUtterance = SpokenChineseNormalizer.normalize(rawUtterance)
        let writeSuppressed = !rawUtterance.isEmpty && (
            ExecutionPolicy.isWriteSuppressedByUtterance(rawUtterance)
                || ExecutionPolicy.isWriteSuppressedByUtterance(normalizedUtterance)
        )
        let isPureStatusQuestion = !rawUtterance.isEmpty && ExecutionPolicy.isPureStatusQuestionUtterance(rawUtterance)
        var downgradedWriteToStatus = false
        var suppressedWriteCount = 0

        let bindings = controller.effectiveHomeBindings
        let rooms = controller.rooms
        let catalog = controller.catalog
        let roomAliases = controller.roomAliases
        let allAliases = bindings.map(\.name)

        // Pre-parse every requested operation with room/all-home/exclusion multi-target resolution.
        var toolCalls = [ToolCall]()
        var rawOps = [String]()
        var seenPairs = Set<String>()
        var results = [[String: Any]]()

        for item in ops {
            let requestedOp = (item["op"] as? String ?? "").lowercased()
            let isWriteOp = requestedOp != "status"
            if isWriteOp && writeSuppressed {
                suppressedWriteCount += 1
                continue
            }
            let name = item["device"] as? String ?? ""

            let matchedTargets: [HomeBinding]
            if requestedOp == "scene" {
                matchedTargets = ExecutionPolicy.resolveBinding(name, in: bindings, rooms: rooms).map { [$0] } ?? []
            } else {
                let aggregated = ExecutionPolicy.resolveTargets(
                    name,
                    in: bindings,
                    rooms: rooms,
                    catalog: catalog,
                    roomAliases: roomAliases
                )
                if !aggregated.isEmpty {
                    matchedTargets = aggregated
                } else {
                    matchedTargets = ExecutionPolicy.resolveBinding(name, in: bindings, rooms: rooms).map { [$0] } ?? []
                }
            }

            guard !matchedTargets.isEmpty else {
                let candidates = allAliases.filter { alias in
                    !name.isEmpty && (alias.contains(name) || name.contains(alias))
                }
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = clean.isEmpty ? "这台设备" : clean
                let errorText = controller.restrictToBoundTargets
                    ? "还没绑定\(label)，暂时没法控制它。"
                    : "家里没找到\(label)，暂时没法控制它。"
                return Self.json([
                    "ok": false,
                    "error": errorText,
                    "candidates": candidates.isEmpty ? Array(allAliases.prefix(10)) : candidates
                ])
            }

            for binding in matchedTargets {
                let effectiveOp: String
                if isWriteOp && isPureStatusQuestion {
                    // Pure status question ("客厅灯开着吗？" / "卧室灯关了没"): NEVER execute write services;
                    // automatically downgrade controllable devices to read-only `status` query.
                    if binding.isScene || binding.phoneName != nil {
                        suppressedWriteCount += 1
                        continue
                    }
                    effectiveOp = "status"
                    downgradedWriteToStatus = true
                } else {
                    effectiveOp = requestedOp
                }
                let dedupeKey = "\(effectiveOp)|\(binding.entity)"
                guard seenPairs.insert(dedupeKey).inserted else { continue }

                if let phoneShortcut = binding.phoneName {
                    broadcast(.phoneScene(name: phoneShortcut))
                    emitToolStatus(turnID: turnID, label: "提示手机快捷指令「\(phoneShortcut)」", activity: .acting, completed: true)
                    results.append([
                        "device": binding.name,
                        "op": effectiveOp,
                        "ok": true,
                        "requires_phone_confirmation": true,
                        "shortcut": phoneShortcut,
                        "detail": "已发送手机快捷指令提示，请用户在 iPhone 上确认运行"
                    ])
                    continue
                }
                let call: ToolCall
                switch effectiveOp {
                case "status":
                    call = ToolCall(.homeStatus, text: binding.name)
                case "on":
                    call = ToolCall(.homeOn, text: binding.name)
                case "off":
                    call = ToolCall(.homeOff, text: binding.name)
                case "brightness":
                    let val = item["brightness"] as? Int ?? 0
                    guard (1...100).contains(val) else {
                        return Self.json(["ok": false, "error": "调光亮度必须在 1 到 100 之间", "device": binding.name])
                    }
                    call = ToolCall(.homeBrightness, value: val, text: binding.name)
                case "temperature":
                    let val = item["temperature"] as? Int ?? 0
                    guard (16...30).contains(val) else {
                        return Self.json(["ok": false, "error": "空调温度仅支持 16 到 30°C，已拒绝执行", "device": binding.name])
                    }
                    call = ToolCall(.homeTemperature, value: val, text: binding.name)
                case "hvac_mode":
                    let rawMode = (item["hvac_mode"] as? String ?? item["mode"] as? String ?? "")
                    guard let mode = HomeBinding.parseClimateMode(rawMode) else {
                        return Self.json(["ok": false, "error": "不支持的空调模式，仅支持制冷、制热、除湿、送风和自动", "device": binding.name])
                    }
                    call = ToolCall(.homeClimateMode, text: binding.name, scope: mode)
                case "position":
                    let val = item["position"] as? Int ?? -1
                    guard (0...100).contains(val) else {
                        return Self.json(["ok": false, "error": "窗帘位置必须在 0 到 100 之间", "device": binding.name])
                    }
                    call = ToolCall(.homePosition, value: val, text: binding.name)
                case "stop":
                    call = ToolCall(.homeStop, text: binding.name)
                case "fan_speed":
                    let val = item["fan_speed"] as? Int ?? -1
                    guard (0...100).contains(val) else {
                        return Self.json(["ok": false, "error": "风速必须在 0 到 100 之间", "device": binding.name])
                    }
                    call = ToolCall(.homeFanSpeed, value: val, text: binding.name)
                case "media_play":
                    call = ToolCall(.homeMediaPlayPause, text: binding.name, scope: "play")
                case "media_pause":
                    call = ToolCall(.homeMediaPlayPause, text: binding.name, scope: "pause")
                case "media_volume":
                    let val = item["media_volume"] as? Int ?? -1
                    guard (0...100).contains(val) else {
                        return Self.json(["ok": false, "error": "音量必须在 0 到 100 之间", "device": binding.name])
                    }
                    call = ToolCall(.homeMediaVolume, value: val, text: binding.name)
                case "scene":
                    call = ToolCall(.homeScene, text: binding.name)
                default:
                    return Self.json(["ok": false, "error": "不支持的家居动作：\(effectiveOp)"])
                }
                toolCalls.append(call)
                rawOps.append(effectiveOp)
            }
        }

        if toolCalls.isEmpty && suppressedWriteCount > 0 {
            emitToolStatus(turnID: turnID, label: "已拦截误写操作", activity: .acting, completed: true)
            return Self.json([
                "ok": false,
                "suppressed": true,
                "spoken": "好的，这次先不动设备。",
                "error": "检测到用户原句包含否定、取消或假设表达，已安全拦截设备写入操作。"
            ])
        }

        guard toolCalls.count <= HomeHub.maxBatchQueryTargets else {
            return Self.json(["ok": false, "error": "一次最多控制 \(HomeHub.maxBatchQueryTargets) 台设备，请分次说。"])
        }

        if toolCalls.isEmpty {
            return Self.json(["ok": true, "results": results])
        }

        // Unified code-level device scope & configurable confirmation evaluation.
        let decision = ExecutionPolicy.evaluate(
            toolCalls,
            entry: .realtime,
            bindings: controller.bindings,
            discoveredBindings: controller.discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
            rooms: rooms,
            desktopEnabled: controller.desktopEnabled,
            confirmationMode: controller.confirmationMode,
            restrictToBoundTargets: controller.restrictToBoundTargets,
            memberRole: controller.activeMemberRole,
            catalog: catalog,
            roomAliases: roomAliases
        )

        let resolvedSteps: [HomeResolvedStep]
        var requiresConfirmationPrompt: String?
        switch decision {
        case .deny(let message):
            return Self.json(["ok": false, "error": message])
        case .allow(_, let resolved):
            resolvedSteps = resolved
        case .requireConfirmation(_, let prompt, let resolved):
            resolvedSteps = resolved
            requiresConfirmationPrompt = prompt
        }

        guard let hub = controller.hub else {
            return Self.json(["ok": false, "error": "尚未在 Mac「米家」面板连接 Home Assistant"])
        }

        // Execute any read-only status queries first (in parallel if > 1).
        let statusEntries = resolvedSteps.enumerated().filter { $0.element.call.action == .homeStatus }
        var statusResults = [Int: (ok: Bool, detail: String)]()
        if statusEntries.count > 1 {
            let names = statusEntries.map(\.element.device.name).joined(separator: "、")
            emitToolStatus(turnID: turnID, label: "并发查询 \(names)…", activity: .looking, completed: false)
            await withTaskGroup(of: (Int, Bool, String).self) { group in
                for (index, entry) in statusEntries {
                    let device = entry.device
                    group.addTask {
                        do {
                            let state = try await hub.check(device)
                            return (index, true, state)
                        } catch {
                            return (index, false, error.localizedDescription)
                        }
                    }
                }
                for await (index, ok, detail) in group {
                    statusResults[index] = (ok, detail)
                }
            }
        }
        for (index, entry) in statusEntries {
            if let precomputed = statusResults[index] {
                if precomputed.ok {
                    emitToolStatus(turnID: turnID, label: precomputed.detail, activity: .looking, completed: true)
                    results.append(["device": entry.device.name, "op": "status", "ok": true, "detail": precomputed.detail])
                } else {
                    emitToolStatus(turnID: turnID, label: "\(entry.device.name)：\(precomputed.detail)", activity: .looking, completed: true)
                    results.append(["device": entry.device.name, "op": "status", "ok": false, "error": precomputed.detail])
                }
            } else {
                do {
                    emitToolStatus(turnID: turnID, label: "查询\(entry.device.name)…", activity: .looking, completed: false)
                    let state = try await hub.check(entry.device)
                    emitToolStatus(turnID: turnID, label: state, activity: .looking, completed: true)
                    results.append(["device": entry.device.name, "op": "status", "ok": true, "detail": state])
                } catch {
                    emitToolStatus(turnID: turnID, label: "\(entry.device.name)：\(error.localizedDescription)", activity: .looking, completed: true)
                    results.append(["device": entry.device.name, "op": "status", "ok": false, "error": error.localizedDescription])
                }
            }
        }

        // High-risk writes (batch 2+ devices, scenes, sensitive devices) MUST stage pending confirmation — 0 HA writes!
        if let prompt = requiresConfirmationPrompt {
            let writeResolved = resolvedSteps.filter { $0.call.action != .homeStatus }
            let writeOps = writeResolved
            do {
                emitToolStatus(turnID: turnID, label: "核对目标设备在线状态…", activity: .looking, completed: false)
                try await hub.validateBatch(writeOps.map(\.device))
            } catch {
                return Self.json(["ok": false, "error": error.localizedDescription, "results": results])
            }
            let sentence = turnUserTranscript[turnID] ?? prompt
            let approval = controller.stageHomeApproval(items: writeOps, sentence: sentence, prompt: prompt)
            emitToolStatus(turnID: turnID, label: "待确认 · \(approval.summary)", activity: .acting, completed: true)
            broadcast(.pending(id: approval.id, summary: prompt))
            return Self.json([
                "ok": true,
                "requires_confirmation": true,
                "pending_id": approval.id.uuidString,
                "prompt": prompt,
                "results": results,
                "message": "该操作需要用户二次确认，尚未执行。请用自然简短中文询问用户：\(prompt)"
            ])
        }

        // Standard single-device write: execute with post-execution state verification & Fail-Fast.
        let writeEntries = resolvedSteps.enumerated().filter { $0.element.call.action != .homeStatus }
        for (index, entry) in writeEntries {
            if Task.isCancelled {
                return Self.json(["ok": false, "error": "操作已取消", "results": results])
            }
            let opName = index < rawOps.count ? rawOps[index] : entry.call.action.rawValue
            do {
                emitToolStatus(turnID: turnID, label: entry.description + "…", activity: .acting, completed: false)
                let outcome = try await hub.executeAndVerify(entry)
                emitToolStatus(turnID: turnID, label: outcome.detail, activity: .acting, completed: true)
                results.append([
                    "device": entry.device.name,
                    "op": opName,
                    "ok": outcome.verified,
                    "verified": outcome.verified,
                    "detail": outcome.detail,
                    "spoken": outcome.spokenReply
                ])
                if !outcome.verified {
                    turnFailedVerification.insert(turnID)
                    // Fail-Fast: stop immediately on failed verification.
                    break
                }
            } catch {
                turnFailedVerification.insert(turnID)
                emitToolStatus(turnID: turnID, label: "\(entry.device.name)：\(error.localizedDescription)", activity: .acting, completed: true)
                results.append(["device": entry.device.name, "op": opName, "ok": false, "error": error.localizedDescription])
                break
            }
        }
        let allOK = results.allSatisfy { ($0["ok"] as? Bool) == true }
        if !allOK { turnFailedVerification.insert(turnID) }
        var payload: [String: Any] = ["ok": allOK, "results": results]
        if downgradedWriteToStatus {
            payload["downgraded_to_status"] = true
            payload["instruction"] = "用户原句是状态查询问句，系统已自动改为只读状态查询且未执行任何开关写入，请直接如实回答当前状态。"
        }
        return Self.json(payload)
    }

    private func executeMediaTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let action = (args["action"] as? String ?? "").lowercased()
        let value = args["value"] as? Int ?? 0
        let call: ToolCall
        switch action {
        case "play": call = ToolCall(.play)
        case "pause": call = ToolCall(.pause)
        case "seek": call = ToolCall(.seek, value: value == 0 ? 15 : value)
        case "next": call = ToolCall(.nextTrack)
        case "previous": call = ToolCall(.previousTrack)
        case "set_volume": call = ToolCall(.systemVolume, value: value)
        case "adjust_volume": call = ToolCall(.adjustSystemVolume, value: value == 0 ? -10 : value)
        case "mute": call = ToolCall(.muteSystem)
        case "unmute": call = ToolCall(.unmuteSystem)
        case "status": call = ToolCall(.systemStatus)
        default:
            return Self.json(["ok": false, "error": "不支持的媒体动作：\(action)"])
        }
        emitToolStatus(turnID: turnID, label: "处理媒体控制…", activity: .acting, completed: false)
        let utterance = turnUserTranscript[turnID] ?? ""
        do {
            let output = try await controller.performMediaTool(call, utterance: utterance)
            let isUnverifiedFallback = output.contains("未检测到活跃的视频播放窗口")
            emitToolStatus(turnID: turnID, label: output, activity: .acting, completed: true)
            return Self.json([
                "ok": true,
                "verified": !isUnverifiedFallback,
                "detail": output,
                "instruction": isUnverifiedFallback
                    ? "未定位到具体活跃播放器，请如实向用户说明已尝试发送媒体键但未确认命中播放源，切勿声称已暂停。"
                    : "请根据 detail 如实简短回复用户。"
            ])
        } catch {
            let err = error.localizedDescription
            emitToolStatus(turnID: turnID, label: err, activity: .acting, completed: true)
            return Self.json([
                "ok": false,
                "verified": false,
                "error": err,
                "instruction": "媒体控制失败，请如实告知用户错误原因，严禁声称已暂停或已执行。"
            ])
        }
    }

    private func executeMacTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        if controller.activeMemberRole.isRestricted {
            return Self.json(["ok": false, "error": FamilyRole.restrictedActionPrompt])
        }
        let action = args["action"] as? String ?? ""
        let app = args["app"] as? String
        let statusLabel: String
        if action == "system_status" {
            statusLabel = "查看 Mac mini 状态…"
        } else if action == "open_app" {
            statusLabel = "打开\(app ?? "应用")…"
        } else {
            statusLabel = "调整窗口…"
        }
        emitToolStatus(turnID: turnID, label: statusLabel, activity: action == "system_status" ? .looking : .acting, completed: false)
        do {
            let output = try await controller.performMacTool(action: action, app: app)
            emitToolStatus(turnID: turnID, label: output, activity: .acting, completed: true)
            return Self.json(["ok": true, "detail": output])
        } catch {
            return Self.json(["ok": false, "error": error.localizedDescription])
        }
    }

    private func executeLibrarySearchTool(args: [String: Any], turnID: UUID) -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let category = args["category"] as? String
        guard !query.isEmpty else {
            return Self.json(["ok": false, "error": "请告诉我你要找什么电影或文档。"])
        }
        emitToolStatus(turnID: turnID, label: "搜索「\(query)」…", activity: .looking, completed: false)
        let outcome = controller.performLibrarySearchTool(query: query, category: category)
        let summary = outcome.spokenSummary
        emitToolStatus(turnID: turnID, label: summary, activity: .looking, completed: true)
        switch outcome {
        case .blocked(let reason):
            return Self.json(["ok": false, "error": reason])
        case .matches(let hits, let truncated):
            return Self.json([
                "ok": true,
                "summary": summary,
                "truncated": truncated,
                "hits": hits.map {
                    [
                        "root": $0.rootName,
                        "path": $0.relativePath,
                        "name": $0.fileName,
                        "category": $0.category.label,
                        "snippet": $0.snippet ?? ""
                    ]
                }
            ])
        default:
            return Self.json(["ok": true, "summary": summary, "hits": []])
        }
    }

    private func executeFamilyUtilityTool(args: [String: Any], turnID: UUID) async -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        let action = (args["action"] as? String ?? "").lowercased()
        let label = args["label"] as? String
        let durationSeconds = args["duration_seconds"] as? Int
        let listName = args["list_name"] as? String
        let utterance = turnUserTranscript[turnID] ?? ""

        let isRead = ["timer_list", "list_read", "briefing"].contains(action)
        emitToolStatus(turnID: turnID, label: "处理家庭日常工具…", activity: isRead ? .looking : .acting, completed: false)
        let outcome = await controller.performFamilyUtilityFromRealtime(
            action: action,
            label: label,
            durationSeconds: durationSeconds,
            listName: listName,
            utterance: utterance
        )
        for detail in outcome.details {
            emitToolStatus(turnID: turnID, label: detail, activity: isRead ? .looking : .acting, completed: true)
        }
        if outcome.requiresConfirmation, let pendingID = outcome.pendingID {
            broadcast(.pending(id: pendingID, summary: outcome.spoken))
            return Self.json([
                "ok": true,
                "requires_confirmation": true,
                "pending_id": pendingID.uuidString,
                "prompt": outcome.spoken,
                "message": "该情景包含需要确认的操作，尚未执行。请用自然简短中文询问用户：\(outcome.spoken)"
            ])
        }
        return Self.json([
            "ok": outcome.ok,
            "spoken": outcome.spoken,
            "details": outcome.details
        ])
    }

    /// Pushes a local timer alert to all currently connected iPhone links, and speaks it aloud
    /// via Realtime (when ready) or `LocalVoicePipeline` (24kHz PCM) whenever no turn is active.
    func notifyTimerAlert(spoken: String, label: String) {
        guard !links.isEmpty else { return }
        let alertTurnID = UUID()
        let fb = Feedback(spoken, answer: spoken, actions: ["提醒到期 · \(label)"])
        broadcast(.turnDone(turnID: alertTurnID, feedback: fb))

        guard activeTurnID == nil, !responseInFlight, !localVoicePipeline.isActive else { return }
        let targetLinks = Array(links.values)
        if isRealtimeReady {
            announcementTask?.cancel()
            announcementTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.injectTimerAlertToRealtime(spoken: spoken, label: label)
            }
        } else if isLocalVoiceReady {
            announcementTask?.cancel()
            announcementTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                _ = await self.localVoicePipeline.speakAnnouncement(
                    turnID: alertTurnID,
                    text: spoken,
                    links: targetLinks
                )
            }
        }
    }

    private func injectTimerAlertToRealtime(spoken: String, label: String) async {
        guard isRealtimeReady, !links.isEmpty, activeTurnID == nil, !responseInFlight, !localVoicePipeline.isActive else { return }
        let reportTurnID = UUID()
        activeTurnID = reportTurnID
        turnUserTranscript[reportTurnID] = "提醒到期：\(label)"
        turnAssistantTranscript[reportTurnID] = ""
        turnActions[reportTurnID] = ["提醒到期 · \(label)"]
        turnUsage[reportTurnID] = []
        turnStartInstant[reportTurnID] = .now
        responseInFlight = true
        let prompt = "【家庭计时器提醒】\(spoken)。请用一句简短亲切的中文直接在当前对话口头提醒用户。"
        do {
            let s = try await ensureSession()
            guard activeTurnID == reportTurnID, !Task.isCancelled else { return }
            try await s.sendUserText(prompt, createResponse: true)
        } catch {
            guard activeTurnID == reportTurnID else { return }
            responseInFlight = false
            activeTurnID = nil
            removeTurnCache(for: reportTurnID)
        }
    }

    private func startSlowDesktopTool(args: [String: Any], turnID: UUID) -> String {
        guard let controller else { return Self.json(["ok": false, "error": "中枢未就绪"]) }
        if controller.activeMemberRole.isRestricted {
            return Self.json(["ok": false, "error": FamilyRole.restrictedActionPrompt])
        }
        let taskName = (args["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let argument = (args["argument"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedSteps = args["max_steps"] as? Int
        let supportedTasks = ["autonomous", "desktop_agent", "tencent_play", "tencent_search", "inspect_screen", "click_element", "orca_message"]
        guard supportedTasks.contains(taskName), !argument.isEmpty else {
            return Self.json(["ok": false, "error": "无效的桌面视觉任务参数"])
        }
        let isAutonomousTask = ["autonomous", "desktop_agent", "tencent_play", "tencent_search"].contains(taskName)
        if taskName == "inspect_screen" {
            guard ExecutionPolicy.canCaptureMacScreen(memberRole: controller.activeMemberRole) else {
                return Self.json(["ok": false, "error": FamilyRole.restrictedActionPrompt])
            }
            turnDelegatedAuditTools[turnID, default: 0] += 1
        } else if isAutonomousTask {
            guard controller.desktopEnabled else {
                return Self.json(["ok": false, "error": "请先在 Mac 控制台开启「桌面控制」"])
            }
            guard controller.hasDesktopAgentVisionReady else {
                let err = controller.dataPolicy == .local
                    ? VisionRouter.localUnconfiguredPrompt
                    : "请先在 Mac 大脑设置中开启本地视觉或云端视觉"
                return Self.json(["ok": false, "error": err])
            }
            turnDelegatedAuditTools[turnID, default: 0] += 1
        } else {
            guard controller.desktopEnabled else {
                return Self.json(["ok": false, "error": "请先在 Mac 控制台开启「桌面控制」"])
            }
            guard controller.cloudVision else {
                return Self.json(["ok": false, "error": "请先在 Mac 大脑设置中开启「允许云端识别所选应用窗口」"])
            }
        }

        controller.activeDesktopCancelToken?.cancel()
        slowTask?.cancel()
        let token = UUID()
        slowTaskToken = token
        let appHint = (targetApp?.isEmpty == false) ? targetApp! : (MacDesktopAgent.detectRequestedApp(from: argument) ?? "")
        let startLabel = appHint.isEmpty ? "已启动后台桌面自主操控…" : "正在操作「\(appHint)」…"
        emitToolStatus(turnID: turnID, label: startLabel, activity: .looking, completed: false)

        slowTask = Task { @MainActor [weak self] in
            guard let self, let controller = self.controller else { return }
            defer { if self.slowTaskToken == token { self.slowTask = nil } }
            do {
                let outcome = try await controller.runSlowDesktopTask(
                    task: taskName,
                    argument: argument,
                    app: targetApp,
                    maxSteps: requestedSteps
                ) { [weak self] label, activity, completed, observing in
                    guard let self, self.slowTaskToken == token else { return }
                    self.emitToolStatus(turnID: turnID, label: label, activity: activity, completed: completed, observing: observing)
                }
                guard self.slowTaskToken == token, !Task.isCancelled else { return }
                self.emitToolStatus(turnID: turnID, label: outcome, activity: .acting, completed: true)
                await self.injectSlowTaskResult(outcome, isError: false)
            } catch is CancellationError {
                self.session?.recordSummary(
                    turnID: turnID,
                    user: "后台桌面任务已取消",
                    assistant: "刚才的后台桌面任务已取消，后台不再运行，不会自动补发。"
                )
                return
            } catch {
                guard self.slowTaskToken == token else { return }
                if Self.isCancellationError(error) {
                    self.session?.recordSummary(
                        turnID: turnID,
                        user: "后台桌面任务已取消",
                        assistant: "刚才的后台桌面任务已取消，后台不再运行，不会自动补发。"
                    )
                    return
                }
                let errText = error.localizedDescription
                self.emitToolStatus(turnID: turnID, label: errText, activity: .acting, completed: true)
                await self.injectSlowTaskResult(errText, isError: true)
            }
        }

        return Self.json([
            "status": "started",
            "task": taskName,
            "argument": argument,
            "app": targetApp ?? "",
            "message": "后台任务已开始执行，请先简短自然告知用户正在处理，完成后会在当前对话自动告知结果（禁止调用音箱播报）。"
        ])
    }

    /// Injects completed async visual/desktop task outcome back into Realtime for spoken announcement.
    private func injectSlowTaskResult(_ outcome: String, isError: Bool) async {
        guard isRealtimeReady, !links.isEmpty else { return }
        // Wait briefly if the initial commentary response is still finishing.
        for _ in 0..<40 where responseInFlight {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !responseInFlight, activeTurnID == nil, !localVoicePipeline.isActive, !Task.isCancelled else { return }
        let reportTurnID = UUID()
        activeTurnID = reportTurnID
        turnUserTranscript[reportTurnID] = isError ? "后台任务未完成" : "后台任务已完成"
        turnAssistantTranscript[reportTurnID] = ""
        turnActions[reportTurnID] = [outcome]
        turnUsage[reportTurnID] = []
        turnStartInstant[reportTurnID] = .now
        controller?.beginRealtimeTurn(id: reportTurnID, request: isError ? "后台任务状态" : "后台任务结果", stage: outcome, activity: .acting)
        responseInFlight = true
        let prompt = isError
            ? "【系统通知】刚才的后台桌面任务执行失败且已停止（后台不再运行）：\(outcome)。请用一句简短自然的中文在当前对话向用户如实说明情况，禁止调用音箱播报或声称仍在后台处理。"
            : "【系统通知】刚才的后台桌面任务已完成：\(outcome)。请用一句简短自然的中文直接在当前对话向用户说明结果，禁止调用音箱播报。"
        do {
            let s = try await ensureSession()
            guard activeTurnID == reportTurnID else { return }
            try await s.sendUserText(prompt, createResponse: true)
        } catch {
            guard activeTurnID == reportTurnID else { return }
            responseInFlight = false
            controller?.wakeWordEngine.setPlaybackActive(false)
            let fb = Feedback(outcome, answer: outcome, provider: model.label, warning: isError)
            recordRealtimeAudit(
                turnID: reportTurnID,
                userText: turnUserTranscript[reportTurnID] ?? "",
                answerText: outcome,
                actions: [outcome],
                verified: !isError,
                canceled: false
            )
            controller?.finishRealtimeTurn(id: reportTurnID, feedback: fb, fromPhone: true)
            broadcast(.turnDone(turnID: reportTurnID, feedback: fb))
            activeTurnID = nil
            removeTurnCache(for: reportTurnID)
        }
    }

    private func broadcast(_ event: StreamEvent) {
        for link in links.values {
            link.send(event)
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "{\"ok\":false}" }
        return String(decoding: data, as: UTF8.self)
    }
}
