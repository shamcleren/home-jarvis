import AppKit
import Foundation
import JarvisLink
import ScreenCaptureKit

// MARK: - Local Vision Configuration

public struct LocalVisionSettings: Equatable, Sendable {
    public static let enabledPreference = "jarvis.vision.local.enabled"
    public static let addressPreference = "jarvis.vision.local.address"
    public static let modelPreference = "jarvis.vision.local.model"
    public static let preferLocalPreference = "jarvis.vision.preferLocal"

    public static let defaultAddress = "http://127.0.0.1:11434/v1"
    public static let defaultModel = "qwen3-vl:4b-instruct"

    public var enabled: Bool
    public var address: String
    public var model: String
    /// In `.hybrid` / `.realtime` modes, prefer the local vision endpoint before cloud vision when enabled.
    public var preferLocal: Bool

    public init(
        enabled: Bool = false,
        address: String = LocalVisionSettings.defaultAddress,
        model: String = LocalVisionSettings.defaultModel,
        preferLocal: Bool = true
    ) {
        self.enabled = enabled
        self.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferLocal = preferLocal
    }

    public static func load(from defaults: UserDefaults = .standard) -> LocalVisionSettings {
        let enabled = defaults.bool(forKey: enabledPreference)
        let savedAddress = defaults.string(forKey: addressPreference)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedModel = defaults.string(forKey: modelPreference)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferLocal = defaults.object(forKey: preferLocalPreference) as? Bool ?? true
        return LocalVisionSettings(
            enabled: enabled,
            address: (savedAddress?.isEmpty == false) ? savedAddress! : defaultAddress,
            model: (savedModel?.isEmpty == false) ? savedModel! : defaultModel,
            preferLocal: preferLocal
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Self.enabledPreference)
        defaults.set(address.isEmpty ? Self.defaultAddress : address, forKey: Self.addressPreference)
        defaults.set(model.isEmpty ? Self.defaultModel : model, forKey: Self.modelPreference)
        defaults.set(preferLocal, forKey: Self.preferLocalPreference)
    }
}

// MARK: - Vision Scene & Result

public enum VisionScene: Sendable, Equatable {
    case phonePhoto
    case macScreen
    case cameraSnapshot(String)

    public var label: String {
        switch self {
        case .phonePhoto: return "拍照识图"
        case .macScreen: return "Mac 屏幕识图"
        case .cameraSnapshot(let name):
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "摄像头识图" : "摄像头识图 · \(clean)"
        }
    }

    public var auditSource: AuditSource {
        switch self {
        case .phonePhoto: .iphone
        case .macScreen: .mac
        case .cameraSnapshot: .mac
        }
    }

    public var isCameraSnapshot: Bool {
        if case .cameraSnapshot = self { return true }
        return false
    }
}

public struct VisionResult: Equatable, Sendable {
    public let answer: String
    public let route: AuditRoute
    public let outbound: AuditOutbound
    public let provider: String
    public let warning: Bool
    public let latencyMs: Int
    public let captureLatencyMs: Int?
    public let visionLatencyMs: Int?
    public let snapshotJPEG: Data?
    public let snapshotWidth: Int?
    public let snapshotHeight: Int?
    /// True when opted-in family member text traits were injected into the active vision model prompt
    /// (local vision under any policy, or cloud vision strictly when `policy.allowsCloudModels && cloudVisionEnabled`).
    /// Always `false` for `child`/`guest` callers, non-opted-in members, and cloud calls in `.local` policy.
    public let usedMemberVisualReference: Bool

    public init(
        answer: String,
        route: AuditRoute,
        outbound: AuditOutbound,
        provider: String,
        warning: Bool = false,
        latencyMs: Int = 0,
        captureLatencyMs: Int? = nil,
        visionLatencyMs: Int? = nil,
        snapshotJPEG: Data? = nil,
        snapshotWidth: Int? = nil,
        snapshotHeight: Int? = nil,
        usedMemberVisualReference: Bool = false
    ) {
        self.answer = answer
        self.route = route
        self.outbound = outbound
        self.provider = provider
        self.warning = warning
        self.latencyMs = max(0, latencyMs)
        self.captureLatencyMs = captureLatencyMs
        self.visionLatencyMs = visionLatencyMs
        self.snapshotJPEG = snapshotJPEG
        self.snapshotWidth = snapshotWidth
        self.snapshotHeight = snapshotHeight
        self.usedMemberVisualReference = usedMemberVisualReference
    }
}

// MARK: - DataPolicy-Gated Multimodal Vision Router

/// Unified multimodal vision router enforcing `DataPolicy`, `ExecutionPolicy` member roles,
/// image payload bounds, and redaction-safe `AuditLogStore` recording.
public struct VisionRouter: Sendable {
    public typealias ScreenCapture = @Sendable () async throws -> Data
    public typealias CloudVisionHandler = @Sendable (_ question: String, _ jpeg: Data) async throws -> String

    public static let localUnconfiguredPrompt = "现在是仅本地模式，去设置里配好本地视觉模型就能帮你看图了。"
    public static let hybridUnconfiguredPrompt = "还没有配置视觉模型，去 Mac 设置里开启本地视觉或云端视觉就能帮你看图了。"
    public static let maxImageBytes = CompatibleBrain.maxVisionImageBytes

    private let transport: CloudBrain.Transport?
    private let screenCapture: ScreenCapture?
    private let cloudVisionOverride: CloudVisionHandler?

    public init(
        transport: CloudBrain.Transport? = nil,
        screenCapture: ScreenCapture? = nil,
        cloudVisionOverride: CloudVisionHandler? = nil
    ) {
        self.transport = transport
        self.screenCapture = screenCapture
        self.cloudVisionOverride = cloudVisionOverride
    }

    // MARK: - Intent Detection for Explicit Mac Screen Inspection

    private static let screenInspectNegationOrQuoteMarkers = [
        "别看", "不要看", "不用看", "先别看", "别截屏", "不要截屏", "别截图", "不要截图",
        "算了", "取消", "他说", "她说", "刚才说", "刚说", "转述", "引用",
        "如果", "假如", "要是", "万一", "「", "」", "“", "”", "\""
    ]

    private static let strongScreenNouns = [
        "电脑屏幕", "mac屏幕", "屏幕", "桌面", "画面", "窗口",
        "浏览器", "标签页", "网页", "网站"
    ]

    private static let contextScreenNouns = [
        "电脑", "mac", "应用", "软件", "程序", "页面"
    ]

    private static let screenInspectVerbs = [
        "看看", "看一下", "看下", "请看", "帮我看", "给我看", "替我看", "看一眼",
        "读一下", "念一下", "识别", "截屏", "截图",
        "什么错", "报什么错", "报错", "在播什么", "播什么",
        "显示什么", "写了什么", "开了什么", "开了哪些", "开了那些",
        "开着什么", "开着哪些", "开着那些", "打开了什么", "打开了哪些", "打开了那些",
        "什么内容", "什么页面", "什么网站", "怎么回事", "咋回事"
    ]

    private static let contextInspectTriggers = [
        "看看", "看一下", "看下", "请看", "帮我看", "给我看", "替我看", "看一眼",
        "截屏", "截图", "报什么错", "报错", "在播什么", "显示什么", "写了什么",
        "开了什么", "开了哪些", "开了那些", "开着什么", "开着哪些", "打开了什么", "打开的"
    ]

    private static let nonScreenSystemMarkers = [
        "系统状态", "状态怎么样", "磁盘", "硬盘", "内存", "cpu", "重启", "关机", "休眠", "搜一下", "搜索"
    ]

    private static let sendToPhoneMarkers = [
        "发我", "发给我", "发手机", "发到手机", "发到我手机", "传给我", "传我", "传到手机", "发过来", "发张图", "发张照片", "发个图"
    ]

    /// Detects explicit user requests to capture the current Mac screen and send the screenshot image to iPhone
    /// (e.g. "截张 Mac 屏幕发我", "把电脑屏幕截图发到手机", "截屏发给我").
    public static func isSendMacScreenIntent(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return false }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.lowercased().filter { !$0.isWhitespace }
        let compact = normalized.lowercased().filter { !$0.isWhitespace }

        if ExecutionPolicy.isRichMediaSendSuppressedByUtterance(trimmed)
            || ExecutionPolicy.isRichMediaSendSuppressedByUtterance(normalized)
            || screenInspectNegationOrQuoteMarkers.contains(where: { compactRaw.contains($0) || compact.contains($0) }) {
            return false
        }
        if cameraLookExplicitNouns.contains(where: compact.contains) {
            return false
        }
        let hasSendMarker = sendToPhoneMarkers.contains(where: { compact.contains($0) })
        guard hasSendMarker else { return false }
        let screenSendKeywords = ["截屏", "截图", "电脑屏幕", "mac屏幕", "mac画面", "电脑画面", "屏幕", "桌面"]
        return screenSendKeywords.contains(where: { compact.contains($0) })
    }

    /// Detects explicit user requests to inspect the current Mac screen, desktop, windows, or browser tabs.
    /// Applies spoken Chinese ASR homophone normalization (e.g. "流染器" -> "浏览器") while remaining conservative
    /// against negations, pure app launches, system health queries, and normal home/media/chat utterances.
    public static func isMacScreenInspectIntent(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return false }
        if isSendMacScreenIntent(trimmed) { return false }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.lowercased().filter { !$0.isWhitespace }
        let compact = normalized.lowercased().filter { !$0.isWhitespace }

        if screenInspectNegationOrQuoteMarkers.contains(where: { compactRaw.contains($0) || compact.contains($0) }) {
            return false
        }

        // Never hijack explicit camera look utterances containing "画面" (e.g. "看看客厅摄像头画面").
        if cameraLookExplicitNouns.contains(where: compact.contains) {
            return false
        }

        if strongScreenNouns.contains(where: compact.contains) {
            return screenInspectVerbs.contains(where: compact.contains) || compact.contains("是什么")
        }

        if contextScreenNouns.contains(where: compact.contains) {
            if nonScreenSystemMarkers.contains(where: compact.contains) {
                return false
            }
            return contextInspectTriggers.contains(where: compact.contains)
        }

        return false
    }

    // MARK: - Intent Detection for On-Demand Camera Inspection (`camera_look`)

    public struct CameraLookIntentMatch: Equatable, Sendable {
        public let cameraAlias: String
        public let question: String
        public let isExplicitCameraMention: Bool
        public let sendPhoto: Bool

        public init(cameraAlias: String, question: String, isExplicitCameraMention: Bool, sendPhoto: Bool = false) {
            self.cameraAlias = cameraAlias
            self.question = question
            self.isExplicitCameraMention = isExplicitCameraMention
            self.sendPhoto = sendPhoto
        }
    }

    private static let cameraSendPhotoMarkers = [
        "发我", "发给我", "发手机", "发到手机", "发到我手机", "发张图", "发张照片", "发照片",
        "拍张", "拍一张", "拍个照", "拍照", "传给我", "传到手机", "发过来"
    ]

    private static let cameraConfigExclusionMarkers = [
        "隐私区", "设为", "设置", "配置", "关闭播报", "取消隐私",
        "云台", "巡航", "常看位置", "常看点位", "校准", "复位校准",
        "能转吗", "能旋转吗", "可以转吗", "360度", "360°", "转摄像头", "转动摄像头", "先别转", "别转"
    ]

    private static let cameraLookExplicitNouns = [
        "摄像头", "摄像机", "监控"
    ]

    private static let cameraLookVerbs = [
        "看看", "看一下", "看下", "看一眼", "帮我看", "给我看", "替我看", "瞅一眼", "瞧一眼",
        "查看", "画面", "什么情况", "怎么样", "啥样", "有什么", "有没有", "谁在", "都有谁", "拍一下"
    ]

    private static let strongVisualSceneMarkers = [
        "都有谁", "有谁在", "谁在", "有没有人", "有人吗", "有人在吗", "有没人",
        "茶几上", "茶几", "桌子上", "桌上", "沙发上", "地上", "茶几那",
        "有没有快递", "快递到了吗", "门口有", "门外", "画面",
        "现在怎么样", "现在是怎么样", "现在啥样", "什么情况",
        "在干嘛", "在干什么", "睡了吗", "醒了吗", "哭了吗"
    ]

    private static let strongObjectOrPeopleSceneMarkers = [
        "都有谁", "有谁在", "谁在", "有没有人", "有人吗", "有人在吗", "有没人",
        "茶几上", "茶几", "桌子上", "桌上", "沙发上", "地上",
        "有没有快递", "快递到了吗", "门口有", "门外", "画面",
        "在干嘛", "在干什么", "睡了吗", "醒了吗", "哭了吗"
    ]

    private static let nonCameraDeviceStatusWords = [
        "灯", "开关", "空调", "窗帘", "卷帘", "风扇", "净化器", "门锁", "安防",
        "温度", "湿度", "电量", "pm2.5", "开着吗", "亮着吗", "关着吗", "多少度", "几度", "音箱", "音响"
    ]

    /// Returns `true` when the utterance explicitly asks about a non-camera home device/sensor state
    /// (lights, switches, climate, covers, fans, temperature/humidity, speakers).
    public static func mentionsNonCameraHomeDevice(_ raw: String) -> Bool {
        let normalized = SpokenChineseNormalizer.normalize(raw)
        let compact = normalized.lowercased().filter { !$0.isWhitespace }
        return nonCameraDeviceStatusWords.contains(where: compact.contains)
    }

    /// Detects explicit camera look commands (`isExplicitCameraMention == true`) AND natural room/scene visual
    /// questions (`isExplicitCameraMention == false`, e.g. "看看客厅现在怎么样都有谁在" / "你看一下茶几上有什么")
    /// against configured `CameraBinding`s. Strictly respects negation/quote suppression and Mac screen exclusion.
    public static func detectCameraLookIntent(
        _ raw: String,
        bindings: [CameraBinding]
    ) -> CameraLookIntentMatch? {
        let lookable = bindings.filter(\.canLook)
        guard !lookable.isEmpty else { return nil }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
        let normalized = SpokenChineseNormalizer.normalize(trimmed)
        let compactRaw = trimmed.lowercased().filter { !$0.isWhitespace }
        let compact = normalized.lowercased().filter { !$0.isWhitespace }

        // Never fire on negated/quoted/hypothetical utterances, Mac screen inspection, or camera config commands.
        if ExecutionPolicy.isCameraLookSuppressedByUtterance(trimmed)
            || ExecutionPolicy.isCameraLookSuppressedByUtterance(normalized)
            || isMacScreenInspectIntent(trimmed)
            || cameraConfigExclusionMarkers.contains(where: { compactRaw.contains($0) || compact.contains($0) }) {
            return nil
        }

        // Helper: resolve which bound camera matches the utterance by explicit alias, room, or single-camera fallback.
        func resolveCamera(allowSingleFallback: Bool) -> CameraBinding? {
            for binding in lookable {
                let aliasCompact = binding.alias.lowercased().filter { !$0.isWhitespace }
                if !aliasCompact.isEmpty, compact.contains(aliasCompact) {
                    return binding
                }
            }
            var roomMatches = [CameraBinding]()
            for binding in lookable {
                let roomCompact = binding.room.lowercased().filter { !$0.isWhitespace }
                if !roomCompact.isEmpty, compact.contains(roomCompact) {
                    roomMatches.append(binding)
                    continue
                }
                var stem = binding.alias.lowercased().filter { !$0.isWhitespace }
                for suffix in ["摄像头", "摄像机", "监控", "相机"] where stem.hasSuffix(suffix) && stem.count > suffix.count {
                    stem.removeLast(suffix.count)
                    break
                }
                if stem.count >= 2, compact.contains(stem) {
                    roomMatches.append(binding)
                }
            }
            if roomMatches.count == 1 {
                return roomMatches[0]
            }
            // Contextual furniture/entrance room hints when multiple cameras are configured.
            let inferredRoomKeywords: [String]
            if ["茶几", "沙发", "电视柜"].contains(where: compact.contains) {
                inferredRoomKeywords = ["客厅"]
            } else if ["门口", "门外", "快递", "玄关", "入户"].contains(where: compact.contains) {
                inferredRoomKeywords = ["门口", "玄关", "入户"]
            } else {
                inferredRoomKeywords = []
            }
            if !inferredRoomKeywords.isEmpty {
                let hinted = lookable.filter { binding in
                    let r = binding.room.lowercased()
                    let a = binding.alias.lowercased()
                    return inferredRoomKeywords.contains { kw in r.contains(kw) || a.contains(kw) }
                }
                if hinted.count == 1 {
                    return hinted[0]
                }
            }
            if allowSingleFallback, lookable.count == 1 {
                return lookable[0]
            }
            return nil
        }

        // 1. Explicit camera mention (exact bound alias OR "摄像头/摄像机/监控" + look verb, OR explicit room + photo-send).
        let wantsPhoto = cameraSendPhotoMarkers.contains(where: compact.contains)
        let mentionsExactAlias = lookable.contains {
            let a = $0.alias.lowercased().filter { !$0.isWhitespace }
            return !a.isEmpty && compact.contains(a)
        }
        let mentionsCameraWord = cameraLookExplicitNouns.contains(where: compact.contains)
        if mentionsExactAlias || (mentionsCameraWord && (cameraLookVerbs.contains(where: compact.contains) || wantsPhoto)) {
            if let matched = resolveCamera(allowSingleFallback: true) {
                return CameraLookIntentMatch(
                    cameraAlias: matched.alias,
                    question: normalized,
                    isExplicitCameraMention: true,
                    sendPhoto: wantsPhoto
                )
            }
        }

        // 1.5. Explicit room photo-capture request (e.g. "拍张客厅照片发我", "拍一下客厅发给我", "看看客厅顺便发张图").
        if wantsPhoto && !isSendMacScreenIntent(trimmed) {
            let photoWords = ["照片", "拍张", "拍一张", "拍一下", "拍个照", "拍照", "发张图", "发张照片"]
            if photoWords.contains(where: compact.contains),
               let roomMatched = resolveCamera(allowSingleFallback: false) {
                return CameraLookIntentMatch(
                    cameraAlias: roomMatched.alias,
                    question: normalized,
                    isExplicitCameraMention: true,
                    sendPhoto: true
                )
            }
        }

        // 2. Natural room/scene visual question (even without saying "摄像头").
        let hasVisualScene = strongVisualSceneMarkers.contains(where: compact.contains)
        guard hasVisualScene else { return nil }

        let hasStrongPeopleOrObject = strongObjectOrPeopleSceneMarkers.contains(where: compact.contains)
        // Don't hijack explicit light/climate/sensor queries like "客厅灯现在什么情况" unless people/objects are asked.
        if !hasStrongPeopleOrObject && nonCameraDeviceStatusWords.contains(where: compact.contains) {
            return nil
        }

        // Require either a bound room match OR (single camera home + look verb + people/object visual query).
        if let roomMatched = resolveCamera(allowSingleFallback: false) {
            return CameraLookIntentMatch(
                cameraAlias: roomMatched.alias,
                question: normalized,
                isExplicitCameraMention: false,
                sendPhoto: wantsPhoto
            )
        }
        let hasLookVerb = cameraLookVerbs.contains(where: compact.contains)
        if hasStrongPeopleOrObject, hasLookVerb, let single = resolveCamera(allowSingleFallback: true) {
            return CameraLookIntentMatch(
                cameraAlias: single.alias,
                question: normalized,
                isExplicitCameraMention: false,
                sendPhoto: wantsPhoto
            )
        }

        return nil
    }

    // MARK: - Image Analysis

    /// Routes an image + Mandarin question under `DataPolicy` and logs a base64-free audit entry.
    public func analyze(
        question: String,
        jpeg: Data,
        scene: VisionScene,
        policy: DataPolicy,
        allowLAN: Bool = false,
        localSettings: LocalVisionSettings,
        cloudBrain: CloudBrain? = nil,
        cloudVisionEnabled: Bool = false,
        memberName: String = "默认成员",
        auditSource: AuditSource? = nil,
        auditQuestion: String? = nil,
        auditStore: AuditLogStore? = nil,
        captureLatencyMs: Int? = nil,
        maxImageBytes: Int = VisionRouter.maxImageBytes,
        localVisionSystemPrompt: String? = nil,
        usedMemberVisualReferenceOnLocal: Bool = false,
        cloudVisionQuestionOverride: String? = nil,
        usedMemberVisualReferenceOnCloud: Bool = false
    ) async throws -> VisionResult {
        let started = ContinuousClock.now
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQuestion = cleanQuestion.isEmpty ? "请帮我看看这张图里有什么关键信息。" : String(cleanQuestion.prefix(400))
        let loggedQuestion = (auditQuestion ?? cleanQuestion).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAuditQuestion = loggedQuestion.isEmpty ? effectiveQuestion : String(loggedQuestion.prefix(240))
        let effectiveSource = auditSource ?? scene.auditSource

        guard !jpeg.isEmpty else {
            throw Problem.message("没有收到有效图片数据，请重新拍照或选图。")
        }
        guard jpeg.count <= maxImageBytes else {
            let limitMB = String(format: "%.1f", Double(maxImageBytes) / (1024.0 * 1024.0))
            throw Problem.message("图片体积超过安全上限（\(limitMB) MB），请压缩后再试。")
        }

        func recordAndReturn(
            answer: String,
            route: AuditRoute,
            outbound: AuditOutbound,
            provider: String,
            warning: Bool = false,
            actionsExecuted: [String]? = nil,
            usedMemberVisualReference: Bool = false
        ) async -> VisionResult {
            let visionElapsed = Self.elapsedMs(since: started)
            let totalElapsed = (captureLatencyMs ?? 0) + visionElapsed
            let result = VisionResult(
                answer: answer,
                route: route,
                outbound: outbound,
                provider: provider,
                warning: warning,
                latencyMs: totalElapsed,
                captureLatencyMs: captureLatencyMs,
                visionLatencyMs: visionElapsed,
                usedMemberVisualReference: usedMemberVisualReference
            )
            if let auditStore {
                let recordedActions = actionsExecuted ?? [scene.label]
                let timingTag = captureLatencyMs.map { "（抓帧 \($0)ms + 识图 \(visionElapsed)ms）" } ?? ""
                let memberRefTag: String = {
                    guard scene.isCameraSnapshot else { return "" }
                    return usedMemberVisualReference ? " [已启用成员视觉特征参考]" : " [未启用成员视觉特征参考]"
                }()
                // Strictly log scene label + original question + answer text + timing + member-ref flag;
                // NEVER log raw image bytes, base64 data, or raw member appearance traits.
                let safeSummary = "[\(scene.label)]\(timingTag)\(memberRefTag) \(effectiveAuditQuestion) → \(answer)"
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: effectiveSource,
                    route: route,
                    outbound: outbound,
                    summary: safeSummary,
                    actionsExecuted: recordedActions,
                    verified: !warning && !recordedActions.isEmpty,
                    latencyMs: totalElapsed,
                    canceled: false
                ))
            }
            return result
        }

        func runLocalVision() async throws -> VisionResult {
            let endpoint = try CompatibleEndpoint(localSettings.address)
            // Hard DataPolicy gate before constructing or sending any multimodal payload.
            try policy.validateEndpoint(endpoint, allowLAN: allowLAN)
            let brain = try CompatibleBrain(
                endpoint: endpoint,
                model: localSettings.model,
                policy: policy,
                allowLAN: allowLAN,
                transport: transport
            )
            let isTrulyLocal = endpoint.isLoopback || endpoint.isLAN
            // Strictly inject member visual traits ONLY when endpoint is truly local (loopback/LAN), NEVER to cloud!
            let effectiveSystemPrompt: String
            let actuallyUsedMemberRef: Bool
            if isTrulyLocal, let localVisionSystemPrompt, !localVisionSystemPrompt.isEmpty {
                effectiveSystemPrompt = localVisionSystemPrompt
                actuallyUsedMemberRef = usedMemberVisualReferenceOnLocal
            } else {
                effectiveSystemPrompt = CompatibleBrain.defaultVisionSystemPrompt
                actuallyUsedMemberRef = false
            }
            let answer = try await brain.askVision(
                question: effectiveQuestion,
                jpeg: jpeg,
                systemPrompt: effectiveSystemPrompt,
                maxImageBytes: maxImageBytes
            )
            let localOutbound: AuditOutbound = scene.isCameraSnapshot ? .lanCamera : .none
            let outbound: AuditOutbound = isTrulyLocal ? localOutbound : .cloud
            let route: AuditRoute = outbound == .cloud ? .cloud : .localLLM
            return await recordAndReturn(
                answer: answer,
                route: route,
                outbound: outbound,
                provider: "本地视觉 · \(brain.model)",
                usedMemberVisualReference: actuallyUsedMemberRef
            )
        }

        func runCloudVision() async throws -> VisionResult {
            guard policy.allowsCloudModels else {
                throw Problem.message("当前为本地数据策略（Local），严禁向公网视觉服务发送图片。")
            }
            // Strictly layer cloud member visual traits by DataPolicy + cloudVisionEnabled:
            // never injected under `.local`, never for restricted roles or non-opted-in members.
            let cloudPrompt: String
            let actuallyUsedMemberRef: Bool
            if policy.allowsCloudModels, cloudVisionEnabled,
               let cloudVisionQuestionOverride, !cloudVisionQuestionOverride.isEmpty {
                cloudPrompt = cloudVisionQuestionOverride
                actuallyUsedMemberRef = usedMemberVisualReferenceOnCloud
            } else {
                cloudPrompt = effectiveQuestion
                actuallyUsedMemberRef = false
            }
            let answer: String
            let label: String
            if let override = cloudVisionOverride {
                answer = try await override(cloudPrompt, jpeg)
                label = cloudBrain.map { "云端视觉 · \($0.visualModel.label)" } ?? "云端视觉"
            } else if let cloudBrain {
                answer = try await cloudBrain.inspect(cloudPrompt, jpeg: jpeg)
                label = "云端视觉 · \(cloudBrain.visualModel.label)"
            } else {
                throw Problem.message("尚未配置云端视觉模型。")
            }
            return await recordAndReturn(
                answer: answer,
                route: .cloud,
                outbound: .cloud,
                provider: label,
                usedMemberVisualReference: actuallyUsedMemberRef
            )
        }

        let hasLocalConfig = localSettings.enabled && !localSettings.address.isEmpty && !localSettings.model.isEmpty
        let hasCloudConfig = cloudVisionEnabled && (cloudBrain != nil || cloudVisionOverride != nil)

        switch policy {
        case .local:
            guard hasLocalConfig else {
                return await recordAndReturn(
                    answer: Self.localUnconfiguredPrompt,
                    route: .fastPath,
                    outbound: .none,
                    provider: "本地视觉未配置",
                    warning: true,
                    actionsExecuted: []
                )
            }
            return try await runLocalVision()

        case .hybrid, .realtime:
            if localSettings.preferLocal {
                if hasLocalConfig {
                    return try await runLocalVision()
                }
                if hasCloudConfig {
                    return try await runCloudVision()
                }
            } else {
                if hasCloudConfig {
                    return try await runCloudVision()
                }
                if hasLocalConfig {
                    return try await runLocalVision()
                }
            }
            return await recordAndReturn(
                answer: Self.hybridUnconfiguredPrompt,
                route: .fastPath,
                outbound: .none,
                provider: "视觉未配置",
                warning: true,
                actionsExecuted: []
            )
        }
    }

    // MARK: - Read-Only Mac Screen Inspection (Role-Gated)

    /// Captures a read-only screenshot of the current Mac screen and answers `question` via `VisionRouter`.
    /// Strictly enforces `ExecutionPolicy.canCaptureMacScreen(memberRole:)` and `DataPolicy` vision readiness
    /// BEFORE invoking any screenshot capture.
    public func inspectMacScreen(
        question: String,
        memberRole: FamilyRole,
        memberName: String = "默认成员",
        policy: DataPolicy,
        allowLAN: Bool = false,
        localSettings: LocalVisionSettings,
        cloudBrain: CloudBrain? = nil,
        cloudVisionEnabled: Bool = false,
        auditSource: AuditSource = .mac,
        auditStore: AuditLogStore? = nil
    ) async throws -> VisionResult {
        let rawQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ExecutionPolicy.canCaptureMacScreen(memberRole: memberRole) else {
            let denial = FamilyRole.restrictedActionPrompt
            if let auditStore {
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: .fastPath,
                    outbound: .none,
                    summary: "[\(VisionScene.macScreen.label)] 受限角色（\(memberRole.shortLabel)）截屏已拦截",
                    actionsExecuted: [],
                    verified: false,
                    latencyMs: 0,
                    canceled: false
                ))
            }
            return VisionResult(
                answer: denial,
                route: .fastPath,
                outbound: .none,
                provider: "权限拦截",
                warning: true,
                latencyMs: 0
            )
        }

        // Check vision model availability under DataPolicy BEFORE capturing any screenshot,
        // so unconfigured local/hybrid modes return an honest Mandarin explanation instead of capturing or failing on permissions.
        let hasLocalConfig = localSettings.enabled && !localSettings.address.isEmpty && !localSettings.model.isEmpty
        let hasCloudConfig = cloudVisionEnabled && (cloudBrain != nil || cloudVisionOverride != nil)
        let unconfiguredAnswer: (answer: String, provider: String)? = switch policy {
        case .local:
            hasLocalConfig ? nil : (Self.localUnconfiguredPrompt, "本地视觉未配置")
        case .hybrid, .realtime:
            (hasLocalConfig || hasCloudConfig) ? nil : (Self.hybridUnconfiguredPrompt, "视觉未配置")
        }
        if let unconfigured = unconfiguredAnswer {
            if let auditStore {
                let summaryQuestion = rawQuestion.isEmpty ? "查看电脑屏幕" : rawQuestion
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: .fastPath,
                    outbound: .none,
                    summary: "[\(VisionScene.macScreen.label)] \(summaryQuestion) → \(unconfigured.answer)",
                    actionsExecuted: [],
                    verified: false,
                    latencyMs: 0,
                    canceled: false
                ))
            }
            return VisionResult(
                answer: unconfigured.answer,
                route: .fastPath,
                outbound: .none,
                provider: unconfigured.provider,
                warning: true,
                latencyMs: 0
            )
        }

        let jpeg: Data
        if let screenCapture {
            jpeg = try await screenCapture()
        } else {
            jpeg = try await Self.captureMainDisplayJPEG()
        }

        let normalizedQuestion = SpokenChineseNormalizer.normalize(rawQuestion)
        return try await analyze(
            question: normalizedQuestion,
            jpeg: jpeg,
            scene: .macScreen,
            policy: policy,
            allowLAN: allowLAN,
            localSettings: localSettings,
            cloudBrain: cloudBrain,
            cloudVisionEnabled: cloudVisionEnabled,
            memberName: memberName,
            auditSource: auditSource,
            auditQuestion: rawQuestion,
            auditStore: auditStore
        )
    }

    // MARK: - On-Demand Camera Snapshot Inspection (Policy-, Privacy-, & DataPolicy-Gated)

    /// Inspects a single on-demand camera snapshot authorized by an `ExecutionPolicy`-issued `CameraResolvedLook`.
    /// Enforces gates strictly in order BEFORE capturing any frame:
    /// 1. `DataPolicy` vision model readiness (so unconfigured `.local` mode performs 0 snapshots & 0 outbound calls).
    /// 2. Optional Home Assistant privacy/power switch pre-check (never auto-unmasks a sleeping/masked camera).
    /// 3. In-memory snapshot capture + 4K downsampling (zero disk writes).
    /// 4. `VisionRouter.analyze(...)` with redacted audit recording (zero base64/image bytes persisted).
    public func inspectCamera(
        _ approved: CameraResolvedLook,
        memberName: String = "默认成员",
        memberRole: FamilyRole = .owner,
        memberProfiles: [FamilyMember] = [],
        policy: DataPolicy,
        allowLAN: Bool = false,
        localSettings: LocalVisionSettings,
        cloudBrain: CloudBrain? = nil,
        cloudVisionEnabled: Bool = false,
        auditSource: AuditSource = .mac,
        auditStore: AuditLogStore? = nil,
        privacyStateProvider: (@Sendable (CameraBinding) async throws -> CameraPrivacyState)? = nil,
        snapshotCapture: @Sendable (CameraResolvedLook) async throws -> CameraSnapshotResult
    ) async throws -> VisionResult {
        let scene = VisionScene.cameraSnapshot(approved.binding.alias)
        let summaryQuestion = approved.rawUtterance.isEmpty ? approved.question : approved.rawUtterance

        // 1. Check vision model readiness BEFORE checking HA or pulling any camera frame.
        // When `approved.sendPhoto == true` and no vision model is configured, we STILL allow local photo capture
        // after passing the HA privacy switch + CameraGateway DataPolicy gates (zero cloud calls).
        let hasLocalConfig = localSettings.enabled && !localSettings.address.isEmpty && !localSettings.model.isEmpty
        let hasCloudConfig = cloudVisionEnabled && (cloudBrain != nil || cloudVisionOverride != nil)
        let unconfiguredAnswer: (answer: String, provider: String)? = switch policy {
        case .local:
            hasLocalConfig ? nil : (Self.localUnconfiguredPrompt, "本地视觉未配置")
        case .hybrid, .realtime:
            (hasLocalConfig || hasCloudConfig) ? nil : (Self.hybridUnconfiguredPrompt, "视觉未配置")
        }
        if !approved.sendPhoto, let unconfigured = unconfiguredAnswer {
            if let auditStore {
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: .fastPath,
                    outbound: .none,
                    summary: "[\(scene.label)] \(summaryQuestion) → \(unconfigured.answer)",
                    actionsExecuted: [],
                    verified: false,
                    latencyMs: 0,
                    canceled: false
                ))
            }
            return VisionResult(
                answer: unconfigured.answer,
                route: .fastPath,
                outbound: .none,
                provider: unconfigured.provider,
                warning: true,
                latencyMs: 0
            )
        }

        // 2. Read-only Home Assistant privacy/power switch pre-check (dual-semantics, fail-closed, never auto-opens lens).
        if approved.binding.privacySwitchEntityID != nil, let privacyStateProvider {
            let privacyState: CameraPrivacyState
            do {
                privacyState = try await privacyStateProvider(approved.binding)
            } catch {
                let msg = "无法核对「\(approved.binding.alias)」的隐私开关状态，为安全起见未抓拍画面。"
                if let auditStore {
                    await auditStore.record(AuditLogEntry(
                        memberName: memberName.isEmpty ? "默认成员" : memberName,
                        source: auditSource,
                        route: .fastPath,
                        outbound: .lanHomeAssistant,
                        summary: "[\(scene.label)] 隐私开关状态核对失败，已拒拍",
                        actionsExecuted: [],
                        verified: false,
                        latencyMs: 0,
                        canceled: false
                    ))
                }
                return VisionResult(
                    answer: msg,
                    route: .fastPath,
                    outbound: .lanHomeAssistant,
                    provider: "隐私开关预检拦截",
                    warning: true,
                    latencyMs: 0
                )
            }
            switch privacyState {
            case .open:
                break
            case .masked:
                let msg = "「\(approved.binding.alias)」当前已开启物理隐私遮蔽或处于关闭休眠状态，未抓拍画面；如需查看请先手动开启摄像头。"
                if let auditStore {
                    await auditStore.record(AuditLogEntry(
                        memberName: memberName.isEmpty ? "默认成员" : memberName,
                        source: auditSource,
                        route: .fastPath,
                        outbound: .lanHomeAssistant,
                        summary: "[\(scene.label)] 物理隐私遮蔽/休眠中，已拒拍",
                        actionsExecuted: [],
                        verified: false,
                        latencyMs: 0,
                        canceled: false
                    ))
                }
                return VisionResult(
                    answer: msg,
                    route: .fastPath,
                    outbound: .lanHomeAssistant,
                    provider: "物理隐私遮蔽",
                    warning: true,
                    latencyMs: 0
                )
            case .unavailable:
                let msg = "「\(approved.binding.alias)」的隐私/电源状态当前不可用，为安全起见未抓拍画面。"
                if let auditStore {
                    await auditStore.record(AuditLogEntry(
                        memberName: memberName.isEmpty ? "默认成员" : memberName,
                        source: auditSource,
                        route: .fastPath,
                        outbound: .lanHomeAssistant,
                        summary: "[\(scene.label)] 隐私开关不可用，已拒拍",
                        actionsExecuted: [],
                        verified: false,
                        latencyMs: 0,
                        canceled: false
                    ))
                }
                return VisionResult(
                    answer: msg,
                    route: .fastPath,
                    outbound: .lanHomeAssistant,
                    provider: "隐私状态不可用",
                    warning: true,
                    latencyMs: 0
                )
            }
        }

        // 3. On-demand single-frame capture + pure in-memory 4K -> 1280px downsampling.
        let snapshot = try await snapshotCapture(approved)

        // 3.5. Photo-only delivery when `sendPhoto == true` and no vision model is configured (zero cloud calls).
        if approved.sendPhoto, unconfiguredAnswer != nil {
            let msg = "已拍好「\(approved.binding.alias)」当前画面（\(snapshot.width)×\(snapshot.height)）并发送给你。"
            if let auditStore {
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: .fastPath,
                    outbound: .lanCamera,
                    summary: "[\(scene.label)] 拍图发送 · \(approved.binding.alias)（\(snapshot.width)×\(snapshot.height)，\(snapshot.jpegData.count) B）",
                    actionsExecuted: ["\(scene.label) · 拍图发送"],
                    verified: true,
                    latencyMs: snapshot.latencyMs,
                    canceled: false
                ))
            }
            return VisionResult(
                answer: msg,
                route: .fastPath,
                outbound: .lanCamera,
                provider: "摄像头直拍 · \(snapshot.sourceLabel)",
                warning: false,
                latencyMs: snapshot.latencyMs,
                snapshotJPEG: snapshot.jpegData,
                snapshotWidth: snapshot.width,
                snapshotHeight: snapshot.height
            )
        }

        // 4. Analyze via unified DataPolicy-gated VisionRouter (zero base64 in audit log).
        // Member visual recognition traits are strictly layered by role, explicit opt-in, and DataPolicy:
        //   (a) caller role MUST be `.owner` or `.member` (`child`/`guest` NEVER inject on local OR cloud),
        //   (b) only members with `visualRecognitionOptIn == true` and non-empty `visualTraits` are included
        //       (minimal sanitized callout + pure text traits only, zero face photos/biometrics/account info),
        //   (c) when `policy == .local` or local vision hits first, traits stay strictly on local loopback/LAN
        //       vision (`qwen3-vl`) with 0 cloud calls;
        //   (d) when `policy.allowsCloudModels` (`.hybrid` / `.realtime`) && `cloudVisionEnabled == true`
        //       and cloud vision (`gpt-6.1-terra` etc.) handles the frame, the same minimal sanitized text table
        //       + hard anti-misidentification guardrails are injected into the cloud vision prompt.
        let normalizedQuestion = SpokenChineseNormalizer.normalize(approved.question)
        let visionPrompt = Self.buildCameraVisionPrompt(
            question: normalizedQuestion,
            sendPhoto: approved.sendPhoto
        )
        let memberVisualTable: String? = memberRole.isRestricted
            ? nil
            : FamilyMember.visualRecognitionTable(from: memberProfiles)
        let localSystemPrompt: String? = memberVisualTable.map {
            Self.buildCameraMemberRecognitionSystemPrompt(memberVisualTable: $0)
        }
        let cloudMemberPrompt: String? = (policy.allowsCloudModels && cloudVisionEnabled)
            ? memberVisualTable.map {
                Self.buildCameraVisionPrompt(
                    question: normalizedQuestion,
                    sendPhoto: approved.sendPhoto,
                    memberVisualTable: $0
                )
            }
            : nil
        let analyzed = try await analyze(
            question: visionPrompt,
            jpeg: snapshot.jpegData,
            scene: scene,
            policy: policy,
            allowLAN: allowLAN,
            localSettings: localSettings,
            cloudBrain: cloudBrain,
            cloudVisionEnabled: cloudVisionEnabled,
            memberName: memberName,
            auditSource: auditSource,
            auditQuestion: summaryQuestion,
            auditStore: auditStore,
            captureLatencyMs: snapshot.latencyMs,
            localVisionSystemPrompt: localSystemPrompt,
            usedMemberVisualReferenceOnLocal: localSystemPrompt != nil,
            cloudVisionQuestionOverride: cloudMemberPrompt,
            usedMemberVisualReferenceOnCloud: cloudMemberPrompt != nil
        )
        let sanitizedAnswer = Self.sanitizeCameraVisionAnswer(analyzed.answer, sendPhoto: approved.sendPhoto)
        return VisionResult(
            answer: sanitizedAnswer,
            route: analyzed.route,
            outbound: analyzed.outbound,
            provider: analyzed.provider,
            warning: analyzed.warning,
            latencyMs: analyzed.latencyMs,
            captureLatencyMs: snapshot.latencyMs,
            visionLatencyMs: analyzed.visionLatencyMs,
            snapshotJPEG: approved.sendPhoto ? snapshot.jpegData : nil,
            snapshotWidth: approved.sendPhoto ? snapshot.width : nil,
            snapshotHeight: approved.sendPhoto ? snapshot.height : nil,
            usedMemberVisualReference: analyzed.usedMemberVisualReference
        )
    }

    /// Hard anti-misidentification guardrails appended to local vision prompts when opted-in member traits are provided.
    public static let memberVisualRecognitionGuardrail = """
    【家庭成员视觉参考与严格防误认规则】
    1. 仅当画面中人物正面或清晰外貌/穿着特征与下方某位成员的多项描述高度吻合时，才可谨慎表述为「看起来可能是<称呼>」；
    2. 遇到背影、遮挡、远距离、模糊、光线暗或特征存在歧义时，严禁猜测或硬认人名，必须明确说明「画面较模糊/仅见背影，无法确认具体是哪位家庭成员」；
    3. 严禁捏造未出现在下方成员特征表中的人名。
    """

    /// Builds the local-only system prompt combining base vision safety rules, hard anti-misidentification guardrails,
    /// and the sanitized opt-in member traits table. NEVER sent to cloud vision endpoints.
    public static func buildCameraMemberRecognitionSystemPrompt(memberVisualTable: String) -> String {
        let cleanTable = memberVisualTable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTable.isEmpty else { return CompatibleBrain.defaultVisionSystemPrompt }
        return """
        \(CompatibleBrain.defaultVisionSystemPrompt)
        \(memberVisualRecognitionGuardrail)
        已授权参考的家庭成员文字特征（仅本地参考）：
        \(cleanTable)
        """
    }

    /// Frames camera snapshot prompts so the multimodal model knows the camera frame was already captured
    /// (and original photo will be attached automatically when `sendPhoto == true`) and never claims it cannot take/send photos.
    public static func buildCameraVisionPrompt(
        question: String,
        sendPhoto: Bool,
        memberVisualTable: String? = nil
    ) -> String {
        let clean = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let core = clean.isEmpty ? "请描述画面中的关键情况。" : clean
        let base: String
        if sendPhoto {
            base = "【系统将自动附带原图发送给用户（原图发送给用户）。请直接客观描述画面里的真实情况，严禁回复或在文本中出现「照片尚未发送」「图片尚未发送」「照片未发送」「照片还没发」「无法发图」「不能发送照片」「我无法拍照」「我无法发送图片」等任何矛盾或拒绝措辞】\(core)"
        } else {
            base = "【以下是家庭摄像头刚拍摄的实时画面。请直接客观描述画面内容，切勿说无法拍照、无法发图、照片尚未发送或无法查看画面】\(core)"
        }
        guard let table = memberVisualTable?.trimmingCharacters(in: .whitespacesAndNewlines), !table.isEmpty else {
            return base
        }
        return "\(base)\n\(memberVisualRecognitionGuardrail)\n已授权参考的家庭成员文字特征：\n\(table)"
    }

    private static let contradictoryPhotoClauses: [NSRegularExpression] = {
        let patterns = [
            #"(?:不过|但|但是|目前|当前|另外|注意[:：]?)?\s*(?:这张|该)?(?:照片|图片|原图|画面|截图)(?:目前|当前)?(?:还|仍|尚)?(?:未|没|没有|暂未|尚未)(?:自动)?(?:发送|发给你|发给您|发出|传给你|传给您|附带|上传|下发)[^。！？!?\n]*[。！？!?，,]?"#,
            #"(?:不过|但|但是|抱歉|不好意思)?\s*(?:我|系统|本助手|目前|当前)?(?:暂时)?(?:无法|不能|没办法|没法|不支持)(?:直接)?(?:帮你|为您|给你)?(?:拍照|拍图|发图|发照片|发送图片|发送照片|发送原图|上传照片|传输图片)[^。！？!?\n]*[。！？!?，,]?"#,
            #"(?:请|如需)(?:手动|自行)(?:查看|拍摄|发送)(?:照片|图片|原图)[^。！？!?\n]*[。！？!?，,]?"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// Post-processes camera vision summaries as a safety fallback to strip contradictory
    /// "照片尚未发送 / 无法发图" clauses when the system already attaches the snapshot photo.
    public static func sanitizeCameraVisionAnswer(_ raw: String, sendPhoto: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return sendPhoto ? "已拍好摄像头实时画面并将原图发送给你。" : ""
        }
        var cleaned = trimmed
        for regex in contradictoryPhotoClauses {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        cleaned = cleaned
            .replacingOccurrences(of: "。。", with: "。")
            .replacingOccurrences(of: "，，", with: "，")
            .replacingOccurrences(of: "，。", with: "。")
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,；; \n\t"))
        if cleaned.isEmpty {
            return sendPhoto ? "已拍好摄像头实时画面并将原图发送给你。" : trimmed
        }
        return cleaned
    }

    // MARK: - Default Read-Only Mac Display Screenshot

    @MainActor
    public static func captureMainDisplayJPEG(maxDimension: CGFloat = 1280, quality: CGFloat = 0.78) async throws -> Data {
        try JarvisStorage.requireLiveGUISideEffects("VisionRouter.captureMainDisplayJPEG")
        guard CGPreflightScreenCaptureAccess() else {
            throw Problem.message("请在系统设置中允许家庭助手录制屏幕，再让我看电脑屏幕。")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw Problem.message("当前没有可读取的显示器画面。")
        }
        let config = SCStreamConfiguration()
        let longest = max(CGFloat(display.width), CGFloat(display.height))
        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        config.width = max(1, Int((CGFloat(display.width) * scale).rounded()))
        config.height = max(1, Int((CGFloat(display.height) * scale).rounded()))
        config.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let data = NSBitmapImageRep(cgImage: image).representation(
            using: .jpeg,
            properties: [.compressionFactor: quality]
        ) else {
            throw Problem.message("无法编码屏幕截图。")
        }
        return data
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let comps = start.duration(to: .now).components
        return Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
    }
}
