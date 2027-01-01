import Foundation

/// Pure-native, zero-Keychain, zero-network setup readiness evaluator for first-time
/// Home Jarvis deployment and environment health checks.
public enum SetupGuide {
    /// The 6 key deployment dimensions evaluated during first-time setup.
    public enum CheckID: String, CaseIterable, Codable, Sendable {
        case dataBoundary
        case textBrain
        case voiceLoop
        case homeConnection
        case familyCustomization
        case optionalExtensions

        public var title: String {
            switch self {
            case .dataBoundary: "数据边界"
            case .textBrain: "文本大脑"
            case .voiceLoop: "语音闭环"
            case .homeConnection: "家居连接"
            case .familyCustomization: "家庭定制"
            case .optionalExtensions: "可选扩展"
            }
        }

        public var isCoreRequirement: Bool {
            switch self {
            case .dataBoundary, .textBrain, .voiceLoop:
                true
            case .homeConnection, .familyCustomization, .optionalExtensions:
                false
            }
        }
    }

    public enum CheckStatus: String, Codable, Sendable {
        case ready
        case attention
        case optional

        public var badge: String {
            switch self {
            case .ready: "就绪"
            case .attention: "待完善"
            case .optional: "可选"
            }
        }
    }

    public enum OverallStatus: String, Codable, Sendable {
        case ready
        case partiallyReady
        case needsSetup

        public var label: String {
            switch self {
            case .ready: "核心闭环已就绪"
            case .partiallyReady: "基础可用，建议补齐剩余项"
            case .needsSetup: "尚未完成首次配置"
            }
        }
    }

    /// Read-only, non-sensitive snapshot of current configuration and optional local health probes.
    /// Never reads Keychain or initiates network calls.
    public struct Snapshot: Equatable, Sendable {
        public var dataPolicy: DataPolicy
        public var allowLAN: Bool

        // Text brain
        public var compatibleEnabled: Bool
        public var compatibleAddress: String
        public var compatibleModel: String
        public var cloudModelLabel: String?
        public var localLLMReachable: Bool?

        // Voice loop
        public var localASREnabled: Bool
        public var localASRAddress: String
        public var localTTSEnabled: Bool
        public var localTTSAddress: String
        public var realtimeEnabled: Bool
        public var localASRReachable: Bool?
        public var localTTSReachable: Bool?

        // Home Assistant
        public var homeAssistantAddress: String
        public var homeDeviceCount: Int

        // Family customization
        public var assistantName: String
        public var memberCount: Int
        public var activeMemberRole: FamilyRole
        public var libraryRootCount: Int

        // Optional extensions
        public var localVisionEnabled: Bool
        public var wakeWordEnabled: Bool

        public init(
            dataPolicy: DataPolicy = .local,
            allowLAN: Bool = false,
            compatibleEnabled: Bool = false,
            compatibleAddress: String = "",
            compatibleModel: String = "",
            cloudModelLabel: String? = nil,
            localLLMReachable: Bool? = nil,
            localASREnabled: Bool = false,
            localASRAddress: String = "",
            localTTSEnabled: Bool = false,
            localTTSAddress: String = "",
            realtimeEnabled: Bool = false,
            localASRReachable: Bool? = nil,
            localTTSReachable: Bool? = nil,
            homeAssistantAddress: String = "",
            homeDeviceCount: Int = 0,
            assistantName: String = "",
            memberCount: Int = 0,
            activeMemberRole: FamilyRole = .owner,
            libraryRootCount: Int = 0,
            localVisionEnabled: Bool = false,
            wakeWordEnabled: Bool = false
        ) {
            self.dataPolicy = dataPolicy
            self.allowLAN = allowLAN
            self.compatibleEnabled = compatibleEnabled
            self.compatibleAddress = compatibleAddress
            self.compatibleModel = compatibleModel
            self.cloudModelLabel = cloudModelLabel
            self.localLLMReachable = localLLMReachable
            self.localASREnabled = localASREnabled
            self.localASRAddress = localASRAddress
            self.localTTSEnabled = localTTSEnabled
            self.localTTSAddress = localTTSAddress
            self.realtimeEnabled = realtimeEnabled
            self.localASRReachable = localASRReachable
            self.localTTSReachable = localTTSReachable
            self.homeAssistantAddress = homeAssistantAddress
            self.homeDeviceCount = homeDeviceCount
            self.assistantName = assistantName
            self.memberCount = memberCount
            self.activeMemberRole = activeMemberRole
            self.libraryRootCount = libraryRootCount
            self.localVisionEnabled = localVisionEnabled
            self.wakeWordEnabled = wakeWordEnabled
        }
    }

    public struct CheckItem: Equatable, Sendable, Identifiable {
        public let id: CheckID
        public let title: String
        public let status: CheckStatus
        public let summary: String
        public let actionHint: String?

        public init(
            id: CheckID,
            title: String,
            status: CheckStatus,
            summary: String,
            actionHint: String? = nil
        ) {
            self.id = id
            self.title = title
            self.status = status
            self.summary = summary
            self.actionHint = actionHint
        }
    }

    public struct Report: Equatable, Sendable {
        public let checks: [CheckItem]
        public let overallStatus: OverallStatus
        public let readyCount: Int
        public let totalCount: Int
        public let coreReadyCount: Int
        public let coreTotalCount: Int
        public let summaryText: String
        public let nextStepTitle: String
        public let nextStepDetail: String

        public func check(_ id: CheckID) -> CheckItem? {
            checks.first { $0.id == id }
        }
    }

    /// Evaluates a read-only `Snapshot` and produces the 6-item readiness report and next-step guidance.
    public static func evaluate(_ snapshot: Snapshot) -> Report {
        let checks: [CheckItem] = [
            evaluateDataBoundary(snapshot),
            evaluateTextBrain(snapshot),
            evaluateVoiceLoop(snapshot),
            evaluateHomeConnection(snapshot),
            evaluateFamilyCustomization(snapshot),
            evaluateOptionalExtensions(snapshot),
        ]

        let readyCount = checks.filter { $0.status == .ready }.count
        let totalCount = checks.count
        let coreChecks = checks.filter { $0.id.isCoreRequirement }
        let coreReadyCount = coreChecks.filter { $0.status == .ready }.count
        let coreTotalCount = coreChecks.count

        let overallStatus: OverallStatus
        if coreReadyCount == coreTotalCount {
            overallStatus = readyCount >= 4 ? .ready : .partiallyReady
        } else if coreReadyCount >= 2 {
            overallStatus = .partiallyReady
        } else {
            overallStatus = .needsSetup
        }

        let summaryText = "\(overallStatus.label)（总计 \(readyCount)/\(totalCount) 项就绪，核心 \(coreReadyCount)/\(coreTotalCount)）"

        let (nextTitle, nextDetail) = pickNextStep(checks: checks, snapshot: snapshot)

        return Report(
            checks: checks,
            overallStatus: overallStatus,
            readyCount: readyCount,
            totalCount: totalCount,
            coreReadyCount: coreReadyCount,
            coreTotalCount: coreTotalCount,
            summaryText: summaryText,
            nextStepTitle: nextTitle,
            nextStepDetail: nextDetail
        )
    }

    // MARK: - Individual Checks

    private static func evaluateDataBoundary(_ s: Snapshot) -> CheckItem {
        let lanNote = (s.dataPolicy == .local && s.allowLAN) ? "（已授权局域网端点）" : ""
        return CheckItem(
            id: .dataBoundary,
            title: CheckID.dataBoundary.title,
            status: .ready,
            summary: "当前边界：\(s.dataPolicy.label)\(lanNote)。",
            actionHint: nil
        )
    }

    private static func evaluateTextBrain(_ s: Snapshot) -> CheckItem {
        let addr = s.compatibleAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = s.compatibleModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cloudLabel = s.cloudModelLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if s.compatibleEnabled {
            guard !addr.isEmpty, !model.isEmpty else {
                return CheckItem(
                    id: .textBrain,
                    title: CheckID.textBrain.title,
                    status: .attention,
                    summary: "已开启兼容文字模式，但地址或模型名称尚未填写。",
                    actionHint: "请在「兼容文字模式」中填写本机推理地址（如 http://127.0.0.1:11434/v1）与模型名。"
                )
            }
            if s.localLLMReachable == false {
                return CheckItem(
                    id: .textBrain,
                    title: CheckID.textBrain.title,
                    status: .attention,
                    summary: "已配置兼容模型 \(model)，但本机推理服务当前未响应。",
                    actionHint: "请先启动本地推理服务（如 ollama / llama-server），或运行 Scripts/doctor.sh 体检端口。"
                )
            }
            return CheckItem(
                id: .textBrain,
                title: CheckID.textBrain.title,
                status: .ready,
                summary: "本地兼容大脑就绪：\(model)（\(addr)）。",
                actionHint: nil
            )
        }

        if s.dataPolicy.allowsCloudModels, !cloudLabel.isEmpty {
            return CheckItem(
                id: .textBrain,
                title: CheckID.textBrain.title,
                status: .ready,
                summary: "云端文字大脑已选择：\(cloudLabel)（\(s.dataPolicy.label)）。",
                actionHint: nil
            )
        }

        if !s.dataPolicy.allowsCloudModels {
            return CheckItem(
                id: .textBrain,
                title: CheckID.textBrain.title,
                status: .attention,
                summary: "当前为「本地 Local」边界，尚未配置本机兼容文字模型。",
                actionHint: "请切换到「兼容文字模式」并配置本机 Ollama / llama-server，或按需切换至「混合 Hybrid」。"
            )
        }

        return CheckItem(
            id: .textBrain,
            title: CheckID.textBrain.title,
            status: .attention,
            summary: "尚未选择云端文字模型，也未启用本地兼容模型。",
            actionHint: "请选择一个云端模型并保存 API Key，或启用本机兼容文字模式。"
        )
    }

    private static func evaluateVoiceLoop(_ s: Snapshot) -> CheckItem {
        if s.realtimeEnabled && s.dataPolicy.allowsRealtimeCloud {
            return CheckItem(
                id: .voiceLoop,
                title: CheckID.voiceLoop.title,
                status: .ready,
                summary: "原生实时云端语音（Realtime）已启用。",
                actionHint: nil
            )
        }

        let asrAddr = s.localASRAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttsAddr = s.localTTSAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrConfigured = s.localASREnabled && !asrAddr.isEmpty
        let ttsConfigured = s.localTTSEnabled && !ttsAddr.isEmpty

        if asrConfigured && ttsConfigured {
            if s.localASRReachable == false || s.localTTSReachable == false {
                var down: [String] = []
                if s.localASRReachable == false { down.append("本地 ASR") }
                if s.localTTSReachable == false { down.append("本地 TTS") }
                return CheckItem(
                    id: .voiceLoop,
                    title: CheckID.voiceLoop.title,
                    status: .attention,
                    summary: "本地语音已配置，但 \(down.joined(separator: "、")) 当前未响应。",
                    actionHint: "请检查 whisper-server / Kokoro-FastAPI 是否运行，或执行 Scripts/doctor.sh 查看端口监听。"
                )
            }
            return CheckItem(
                id: .voiceLoop,
                title: CheckID.voiceLoop.title,
                status: .ready,
                summary: "本地语音闭环已就绪（ASR + TTS，可离线运行）。",
                actionHint: nil
            )
        }

        if asrConfigured || ttsConfigured {
            let missing = asrConfigured ? "本地 TTS 播报" : "本地 ASR 听写"
            return CheckItem(
                id: .voiceLoop,
                title: CheckID.voiceLoop.title,
                status: .attention,
                summary: "本地语音仅完成一半，缺少\(missing)。",
                actionHint: "请在「本地语音服务」中补齐\(missing)地址，或按需启用系统朗读回退。"
            )
        }

        return CheckItem(
            id: .voiceLoop,
            title: CheckID.voiceLoop.title,
            status: .attention,
            summary: "尚未配置本地语音闭环（ASR / TTS）或 Realtime 语音。",
            actionHint: "建议配置本机 whisper-server（8080）与 Kokoro-FastAPI（8880）以获得断网可用的全本地语音体验。"
        )
    }

    private static func evaluateHomeConnection(_ s: Snapshot) -> CheckItem {
        let haAddr = s.homeAssistantAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !haAddr.isEmpty else {
            return CheckItem(
                id: .homeConnection,
                title: CheckID.homeConnection.title,
                status: .optional,
                summary: "未配置 Home Assistant 地址（纯桌面/对话模式可跳过）。",
                actionHint: "如需语音控制灯光、空调与场景，请在主页「家居连接」中填写 Home Assistant 局域网地址。"
            )
        }
        if s.homeDeviceCount > 0 {
            return CheckItem(
                id: .homeConnection,
                title: CheckID.homeConnection.title,
                status: .ready,
                summary: "已连接 Home Assistant，目录包含 \(s.homeDeviceCount) 个设备/实体。",
                actionHint: nil
            )
        }
        return CheckItem(
            id: .homeConnection,
            title: CheckID.homeConnection.title,
            status: .attention,
            summary: "已填写 Home Assistant 地址，但设备目录为空。",
            actionHint: "请在家居面板中刷新一次设备发现，以启用自然语言智能控家。"
        )
    }

    private static func evaluateFamilyCustomization(_ s: Snapshot) -> CheckItem {
        let name = s.assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasName = !name.isEmpty
        let hasMembers = s.memberCount > 0
        let nasNote = s.libraryRootCount > 0 ? "，已挂载 \(s.libraryRootCount) 个只读资源目录" : ""

        if s.activeMemberRole == .child {
            return CheckItem(
                id: .familyCustomization,
                title: CheckID.familyCustomization.title,
                status: .ready,
                summary: "当前为儿童模式（安全护栏已启用：拦截高风险控家与系统写操作）\(nasNote)。",
                actionHint: "如需调整系统配置或执行高风险控制，请先在「家庭成员与角色」切回管理员。"
            )
        }

        if hasName || hasMembers || s.libraryRootCount > 0 {
            let nameDesc = hasName ? "助手称呼「\(name)」" : "默认人设"
            let memberDesc = hasMembers ? "，\(s.memberCount) 位家庭成员" : ""
            return CheckItem(
                id: .familyCustomization,
                title: CheckID.familyCustomization.title,
                status: .ready,
                summary: "已定制：\(nameDesc)\(memberDesc)\(nasNote)。",
                actionHint: nil
            )
        }

        return CheckItem(
            id: .familyCustomization,
            title: CheckID.familyCustomization.title,
            status: .optional,
            summary: "使用默认中文管家形象，尚未添加家庭成员或只读资源目录。",
            actionHint: "可在下方「中文管家形象」「家庭成员与角色」和「本机 / NAS 只读资料检索」按需定制。"
        )
    }

    private static func evaluateOptionalExtensions(_ s: Snapshot) -> CheckItem {
        var enabled: [String] = []
        if s.localVisionEnabled { enabled.append("本地多模态视觉") }
        if s.wakeWordEnabled { enabled.append("客厅离线唤醒词") }

        if !enabled.isEmpty {
            return CheckItem(
                id: .optionalExtensions,
                title: CheckID.optionalExtensions.title,
                status: .ready,
                summary: "已开启：\(enabled.joined(separator: "、"))。",
                actionHint: nil
            )
        }
        return CheckItem(
            id: .optionalExtensions,
            title: CheckID.optionalExtensions.title,
            status: .optional,
            summary: "多模态视觉与离线唤醒词均未开启（按需启用，不阻塞日常使用）。",
            actionHint: "如需拍照识物或免按键喊「贾维斯」唤醒，可在下方对应卡片开启。"
        )
    }

    // MARK: - Next Step Recommendation

    private static func pickNextStep(checks: [CheckItem], snapshot: Snapshot) -> (String, String) {
        if let firstAttention = checks.first(where: { $0.id.isCoreRequirement && $0.status == .attention }) {
            return (
                "优先完善：\(firstAttention.title)",
                firstAttention.actionHint ?? firstAttention.summary
            )
        }
        if let secondaryAttention = checks.first(where: { !$0.id.isCoreRequirement && $0.status == .attention }) {
            return (
                "建议补齐：\(secondaryAttention.title)",
                secondaryAttention.actionHint ?? secondaryAttention.summary
            )
        }
        if snapshot.activeMemberRole == .child {
            return (
                "当前处于儿童安全模式",
                "基础能力已就绪；儿童模式下已自动拦截高风险控家与系统操作，家长可随时切回管理员。"
            )
        }
        if let firstOptional = checks.first(where: { $0.status == .optional }) {
            return (
                "核心已就绪，可按需开启：\(firstOptional.title)",
                firstOptional.actionHint ?? firstOptional.summary
            )
        }
        return (
            "全部 6 项均已就绪",
            "可以直接在 Mac 或配对的 iPhone 上开口对话，或在终端运行 Scripts/doctor.sh 做一次完整环境体检。"
        )
    }
}
