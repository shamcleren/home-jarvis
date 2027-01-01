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

public enum VisionScene: String, Sendable, Equatable {
    case phonePhoto
    case macScreen

    public var label: String {
        switch self {
        case .phonePhoto: "拍照识图"
        case .macScreen: "Mac 屏幕识图"
        }
    }

    public var auditSource: AuditSource {
        switch self {
        case .phonePhoto: .iphone
        case .macScreen: .mac
        }
    }
}

public struct VisionResult: Equatable, Sendable {
    public let answer: String
    public let route: AuditRoute
    public let outbound: AuditOutbound
    public let provider: String
    public let warning: Bool
    public let latencyMs: Int

    public init(
        answer: String,
        route: AuditRoute,
        outbound: AuditOutbound,
        provider: String,
        warning: Bool = false,
        latencyMs: Int = 0
    ) {
        self.answer = answer
        self.route = route
        self.outbound = outbound
        self.provider = provider
        self.warning = warning
        self.latencyMs = max(0, latencyMs)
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

    private static let screenNouns = [
        "电脑屏幕", "屏幕", "mac屏幕", "桌面", "画面", "窗口"
    ]

    private static let screenInspectVerbs = [
        "看看", "看一下", "看下", "帮我看", "读一下", "识别", "什么错", "报什么错",
        "报错", "在播什么", "播什么", "显示什么", "写了什么", "是什么", "怎么回事", "咋回事"
    ]

    /// Detects explicit user requests to inspect the current Mac screen (e.g., error messages or media status).
    /// Conservative to avoid false triggers on normal home/media/chat utterances.
    public static func isMacScreenInspectIntent(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return false }
        let lower = trimmed.lowercased()
        let compact = lower.filter { !$0.isWhitespace }
        guard screenNouns.contains(where: compact.contains) else { return false }
        return screenInspectVerbs.contains(where: compact.contains)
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
        auditStore: AuditLogStore? = nil,
        maxImageBytes: Int = VisionRouter.maxImageBytes
    ) async throws -> VisionResult {
        let started = ContinuousClock.now
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQuestion = cleanQuestion.isEmpty ? "请帮我看看这张图里有什么关键信息。" : String(cleanQuestion.prefix(240))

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
            warning: Bool = false
        ) async -> VisionResult {
            let elapsed = Self.elapsedMs(since: started)
            let result = VisionResult(
                answer: answer,
                route: route,
                outbound: outbound,
                provider: provider,
                warning: warning,
                latencyMs: elapsed
            )
            if let auditStore {
                // Strictly log scene label + question + answer text; NEVER log raw image bytes or base64 data.
                let safeSummary = "[\(scene.label)] \(effectiveQuestion) → \(answer)"
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: scene.auditSource,
                    route: route,
                    outbound: outbound,
                    summary: safeSummary,
                    actionsExecuted: [scene.label],
                    verified: !warning,
                    latencyMs: elapsed,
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
            let answer = try await brain.askVision(
                question: effectiveQuestion,
                jpeg: jpeg,
                maxImageBytes: maxImageBytes
            )
            let outbound: AuditOutbound = (endpoint.isLoopback || endpoint.isLAN) ? .none : .cloud
            let route: AuditRoute = outbound == .cloud ? .cloud : .localLLM
            return await recordAndReturn(
                answer: answer,
                route: route,
                outbound: outbound,
                provider: "本地视觉 · \(brain.model)"
            )
        }

        func runCloudVision() async throws -> VisionResult {
            guard policy.allowsCloudModels else {
                throw Problem.message("当前为本地数据策略（Local），严禁向公网视觉服务发送图片。")
            }
            let answer: String
            let label: String
            if let override = cloudVisionOverride {
                answer = try await override(effectiveQuestion, jpeg)
                label = cloudBrain.map { "云端视觉 · \($0.visualModel.label)" } ?? "云端视觉"
            } else if let cloudBrain {
                answer = try await cloudBrain.inspect(effectiveQuestion, jpeg: jpeg)
                label = "云端视觉 · \(cloudBrain.visualModel.label)"
            } else {
                throw Problem.message("尚未配置云端视觉模型。")
            }
            return await recordAndReturn(
                answer: answer,
                route: .cloud,
                outbound: .cloud,
                provider: label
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
                    warning: false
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
                warning: false
            )
        }
    }

    // MARK: - Read-Only Mac Screen Inspection (Role-Gated)

    /// Captures a read-only screenshot of the current Mac screen and answers `question` via `VisionRouter`.
    /// Strictly enforces `ExecutionPolicy.canCaptureMacScreen(memberRole:)`: `child` and `guest` roles
    /// are denied BEFORE invoking any screenshot capture.
    public func inspectMacScreen(
        question: String,
        memberRole: FamilyRole,
        memberName: String = "默认成员",
        policy: DataPolicy,
        allowLAN: Bool = false,
        localSettings: LocalVisionSettings,
        cloudBrain: CloudBrain? = nil,
        cloudVisionEnabled: Bool = false,
        auditStore: AuditLogStore? = nil
    ) async throws -> VisionResult {
        guard ExecutionPolicy.canCaptureMacScreen(memberRole: memberRole) else {
            let denial = FamilyRole.restrictedActionPrompt
            if let auditStore {
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: .mac,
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

        let jpeg: Data
        if let screenCapture {
            jpeg = try await screenCapture()
        } else {
            jpeg = try await Self.captureMainDisplayJPEG()
        }

        return try await analyze(
            question: question,
            jpeg: jpeg,
            scene: .macScreen,
            policy: policy,
            allowLAN: allowLAN,
            localSettings: localSettings,
            cloudBrain: cloudBrain,
            cloudVisionEnabled: cloudVisionEnabled,
            memberName: memberName,
            auditStore: auditStore
        )
    }

    // MARK: - Default Read-Only Mac Display Screenshot

    @MainActor
    public static func captureMainDisplayJPEG(maxDimension: CGFloat = 1280, quality: CGFloat = 0.78) async throws -> Data {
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
