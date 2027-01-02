import Foundation
import ImageIO
import JarvisLink
import UniformTypeIdentifiers

// MARK: - Image Generation Settings (Zero Hardcoded IPs or Credentials)

public struct ImageGenerationSettings: Codable, Equatable, Sendable {
    public static let defaultCloudModel = "gpt-image-2.6-flare"
    public static let defaultSizeValue = "1024x1024"
    public static let defaultQualityValue = "medium"
    public static let modelPreferenceKey = "jarvis.image.model"
    public static let cloudModelKey = "jarvis.image.cloud.model"
    public static let defaultSizeKey = "jarvis.image.defaultSize"
    public static let defaultQualityKey = "jarvis.image.defaultQuality"
    public static let localAddressKey = "jarvis.image.local.address"
    public static let localModelKey = "jarvis.image.local.model"
    public static let preferLocalKey = "jarvis.image.preferLocal"

    public static let supportedSizes: [String] = ["1024x1024", "1024x1536", "1536x1024", "auto"]
    public static let supportedQualities: [String] = ["auto", "low", "medium", "high"]
    public static let supportedCloudModels: [String] = [
        "gpt-image-2.6-flare",
        "gpt-image-2.6-sunburst",
        "gpt-image-2",
        "gpt-image-2.5-flare",
        "gpt-image-2.5-sunburst"
    ]
    public static let retiredCloudModels: Set<String> = [
        "gpt-image-1",
        "gpt-image-1-mini",
        "gpt-image-1.5",
        "dall-e-3",
        "dall-e-2"
    ]

    public var cloudModel: String
    public var defaultSize: String
    public var defaultQuality: String
    public var localAddress: String
    public var localModel: String
    public var preferLocal: Bool

    public init(
        cloudModel: String = ImageGenerationSettings.defaultCloudModel,
        defaultSize: String = ImageGenerationSettings.defaultSizeValue,
        defaultQuality: String = ImageGenerationSettings.defaultQualityValue,
        localAddress: String = "",
        localModel: String = "",
        preferLocal: Bool = false
    ) {
        let cleanCloud = cloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudModel = cleanCloud.isEmpty ? Self.defaultCloudModel : String(cleanCloud.prefix(64))
        let cleanSize = defaultSize.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.defaultSize = Self.supportedSizes.contains(cleanSize) ? cleanSize : Self.defaultSizeValue
        let cleanQuality = defaultQuality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.defaultQuality = Self.supportedQualities.contains(cleanQuality) ? cleanQuality : Self.defaultQualityValue
        self.localAddress = localAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localModel = String(localModel.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        self.preferLocal = preferLocal
    }

    public var hasLocalEndpoint: Bool {
        !localAddress.isEmpty
    }

    public static func isRetiredCloudModel(_ raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return retiredCloudModels.contains(clean) || clean == "dalle3" || clean == "dalle-3" || clean == "dalle2" || clean == "dalle-2"
    }

    /// Migrates retired legacy OpenAI image model names to `defaultCloudModel` while preserving active or custom models.
    public static func migratedCloudModel(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || isRetiredCloudModel(clean) {
            return defaultCloudModel
        }
        return String(clean.prefix(64))
    }

    /// Resolves friendly shorthands (e.g. `sunburst`, `flare`, `2.6-sunburst`, `2.5-flare`) to canonical GPT Image 2.x model IDs.
    public static func resolveCloudModelAlias(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = clean.lowercased()
        switch lower {
        case "flare", "2.6-flare", "2.6flare", "gpt-image-2.6-flare":
            return "gpt-image-2.6-flare"
        case "sunburst", "2.6-sunburst", "2.6sunburst", "gpt-image-2.6-sunburst":
            return "gpt-image-2.6-sunburst"
        case "2.5-flare", "2.5flare", "gpt-image-2.5-flare":
            return "gpt-image-2.5-flare"
        case "2.5-sunburst", "2.5sunburst", "gpt-image-2.5-sunburst":
            return "gpt-image-2.5-sunburst"
        case "gpt-image-2", "image-2", "gptimage2":
            return "gpt-image-2"
        default:
            return String(clean.prefix(64))
        }
    }

    /// Deterministically normalizes malformed cloud image model names (such as `gpt-image-2.6-high`, `*-hd`, `*-ultra`,
    /// `*-fast`, `*-low`) into valid GPT Image 2.x model IDs and fills `quality` when not explicitly specified.
    public static func normalizeCloudModelAndQuality(
        model rawModel: String?,
        quality rawQuality: String?
    ) -> (model: String?, quality: String?) {
        let explicitQuality = parseQuality(rawQuality)
        guard let rawModel else { return (nil, explicitQuality) }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, explicitQuality) }

        if isRetiredCloudModel(trimmed) {
            return (defaultCloudModel, explicitQuality)
        }

        let resolvedAlias = resolveCloudModelAlias(trimmed)
        let lowerResolved = resolvedAlias.lowercased()
        if supportedCloudModels.contains(lowerResolved) {
            return (lowerResolved, explicitQuality)
        }

        // Detect hallucinated quality suffixes appended to model names (e.g. `gpt-image-2.6-high`, `*-hd`, `*-ultra`, `*-fast`, `*-low`).
        let highSuffixes = ["-high", "_high", "-hd", "_hd", "-ultra", "_ultra", "-hq", "_hq", "-fine", "_fine", "-4k", "_4k", "-best", "_best", "-pro", "_pro", "-max", "_max", "-高清", "高清"]
        let lowSuffixes = ["-fast", "_fast", "-low", "_low", "-draft", "_draft", "-lite", "_lite", "-quick", "_quick", "-turbo", "_turbo", "-极速", "-低画质"]
        let mediumSuffixes = ["-medium", "_medium", "-standard", "_standard", "-default", "_default", "-balanced", "_balanced"]

        if lowerResolved == "high" || lowerResolved == "hd" || lowerResolved == "ultra"
            || highSuffixes.contains(where: { lowerResolved.hasSuffix($0) }) {
            return ("gpt-image-2.6-sunburst", explicitQuality ?? "high")
        }
        if lowerResolved == "fast" || lowerResolved == "low"
            || lowSuffixes.contains(where: { lowerResolved.hasSuffix($0) }) {
            return ("gpt-image-2.6-flare", explicitQuality ?? "low")
        }
        if lowerResolved == "medium" || lowerResolved == "standard"
            || mediumSuffixes.contains(where: { lowerResolved.hasSuffix($0) }) {
            return ("gpt-image-2.6-flare", explicitQuality ?? "medium")
        }

        return (migratedCloudModel(resolvedAlias), explicitQuality)
    }

    /// Parses canonical English or natural Chinese quality values into `low`/`medium`/`high`/`auto`.
    public static func parseQuality(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "low", "低", "低画质", "低档", "快速", "极速", "省钱", "省流":
            return "low"
        case "medium", "med", "中", "中等", "中画质", "中档", "标准", "均衡", "默认":
            return "medium"
        case "high", "高", "高画质", "高档", "精细", "高清", "最高", "高质量":
            return "high"
        case "auto", "自动", "自动画质":
            return "auto"
        default:
            return nil
        }
    }

    /// Encodes optional `size`/`quality`/`model` overrides into a compact `ToolCall.scope` string.
    /// Keeps pure size scopes byte-identical (`"1536x1024"`) for backward compatibility.
    public static func encodeToolScope(size: String?, quality: String?, model: String?) -> String? {
        let cleanSize = size?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validSize = (cleanSize.map { supportedSizes.contains($0) } == true) ? cleanSize : nil
        let validQuality = parseQuality(quality)
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validModel = (cleanModel?.isEmpty == false) ? String(cleanModel!.prefix(64)) : nil

        if validQuality == nil && validModel == nil {
            return validSize
        }
        var parts = [String]()
        if let validSize { parts.append("size=\(validSize)") }
        if let validQuality { parts.append("quality=\(validQuality)") }
        if let validModel { parts.append("model=\(validModel)") }
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }

    /// Decodes a `ToolCall.scope` string produced by `encodeToolScope` or legacy plain size strings.
    public static func decodeToolScope(_ scope: String?) -> (size: String?, quality: String?, model: String?) {
        guard let raw = scope?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (nil, nil, nil)
        }
        let lower = raw.lowercased()
        if supportedSizes.contains(lower) {
            return (lower, nil, nil)
        }
        var size: String?
        var quality: String?
        var model: String?
        for token in raw.split(separator: ";") {
            let pair = token.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = String(pair[0]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = String(pair[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "size":
                let v = val.lowercased()
                if supportedSizes.contains(v) { size = v }
            case "quality":
                quality = parseQuality(val)
            case "model":
                model = resolveCloudModelAlias(val)
            default:
                break
            }
        }
        return (size, quality, model)
    }

    public static func load(from defaults: UserDefaults = .standard) -> ImageGenerationSettings {
        let rawPref = defaults.string(forKey: modelPreferenceKey)
        let rawLegacy = defaults.string(forKey: cloudModelKey)
        let rawCloud = rawPref ?? rawLegacy ?? defaultCloudModel
        let migratedCloud = migratedCloudModel(rawCloud)
        if let rawPref, isRetiredCloudModel(rawPref) {
            defaults.set(migratedCloud, forKey: modelPreferenceKey)
        }
        if let rawLegacy, isRetiredCloudModel(rawLegacy) {
            defaults.set(migratedCloud, forKey: cloudModelKey)
        }
        let size = defaults.string(forKey: defaultSizeKey) ?? defaultSizeValue
        let quality = defaults.string(forKey: defaultQualityKey) ?? defaultQualityValue
        let addr = defaults.string(forKey: localAddressKey) ?? ""
        let localModel = defaults.string(forKey: localModelKey) ?? ""
        let prefer = defaults.bool(forKey: preferLocalKey)
        return ImageGenerationSettings(
            cloudModel: migratedCloud,
            defaultSize: size,
            defaultQuality: quality,
            localAddress: addr,
            localModel: localModel,
            preferLocal: prefer
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(cloudModel, forKey: Self.modelPreferenceKey)
        defaults.set(cloudModel, forKey: Self.cloudModelKey)
        defaults.set(defaultSize, forKey: Self.defaultSizeKey)
        defaults.set(defaultQuality, forKey: Self.defaultQualityKey)
        defaults.set(localAddress, forKey: Self.localAddressKey)
        defaults.set(localModel, forKey: Self.localModelKey)
        defaults.set(preferLocal, forKey: Self.preferLocalKey)
    }

    /// Deduplicated ordered cloud fallback chain starting from `primary`:
    /// primary -> `gpt-image-2.6-flare` -> `gpt-image-2.6-sunburst` -> `gpt-image-2`.
    public static func fallbackChain(startingWith primary: String) -> [String] {
        let cleanPrimary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = cleanPrimary.isEmpty ? defaultCloudModel : migratedCloudModel(cleanPrimary)
        let candidates = [first, "gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2"]
        var seen = Set<String>()
        var result = [String]()
        for item in candidates {
            let key = item.lowercased()
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }

    /// Produces a sanitized, credential-free, IP-free summary label for `AssistantConfigSummary`.
    public func sanitizedSummary(policy: DataPolicy, hasOpenAIKey: Bool) -> String? {
        let sizeSuffix = defaultSize == Self.defaultSizeValue ? "" : "（\(defaultSize)）"
        let cloudDetails: String = {
            var parts = ["画质 \(defaultQuality)"]
            if defaultSize != Self.defaultSizeValue {
                parts.append(defaultSize)
            }
            return "（\(parts.joined(separator: "，"))）"
        }()
        switch policy {
        case .local:
            if hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "本地兼容端点（\(m)）\(sizeSuffix)"
            }
            return nil
        case .hybrid, .realtime:
            if preferLocal && hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "优先本地（\(m)）\(sizeSuffix)"
            }
            if hasOpenAIKey {
                return "云端 \(cloudModel)\(cloudDetails)"
            }
            if hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "本地兼容端点（\(m)）\(sizeSuffix)"
            }
            return nil
        }
    }
}

// MARK: - Compile-Time Policy Approval Token

/// Compile-time approval token for AI image generation (`generate_image`).
/// Initializer is strictly `internal` so callers must pass through `ExecutionPolicy.evaluateGenerateImage`.
public struct ImageGenerationRequest: Equatable, Sendable {
    public let prompt: String
    public let size: String
    public let quality: String?
    public let modelOverride: String?
    public let rawUtterance: String

    init(
        prompt: String,
        size: String,
        quality: String? = nil,
        modelOverride: String? = nil,
        rawUtterance: String
    ) {
        self.prompt = prompt
        self.size = size
        self.quality = quality
        self.modelOverride = modelOverride
        self.rawUtterance = rawUtterance
    }
}

public enum ImageGenerationDecision: Equatable, Sendable {
    case allow(ImageGenerationRequest)
    case deny(message: String)
}

public struct ImageGenerationResult: Equatable, Sendable {
    public let attachment: MediaAttachment?
    public let answer: String
    public let route: AuditRoute
    public let outbound: AuditOutbound
    public let provider: String
    public let warning: Bool
    public let latencyMs: Int
    public let actualModel: String?
    public let actualQuality: String?
    public let fallbackModelsTried: [String]

    public init(
        attachment: MediaAttachment?,
        answer: String,
        route: AuditRoute,
        outbound: AuditOutbound,
        provider: String,
        warning: Bool = false,
        latencyMs: Int = 0,
        actualModel: String? = nil,
        actualQuality: String? = nil,
        fallbackModelsTried: [String] = []
    ) {
        self.attachment = attachment
        self.answer = answer
        self.route = route
        self.outbound = outbound
        self.provider = provider
        self.warning = warning
        self.latencyMs = max(0, latencyMs)
        self.actualModel = actualModel
        self.actualQuality = actualQuality
        self.fallbackModelsTried = fallbackModelsTried
    }
}

// MARK: - Native Zero-Dependency AI Image Generator

/// Pure native Swift 6 image generator supporting:
/// - Cloud OpenAI `/v1/images/generations` (default `gpt-image-2.6-flare`, reusing existing OpenAI credentials under `DataPolicy`),
/// - Optional local OpenAI-compatible image endpoint (`jarvis.image.local.address`/`model`, loopback/authorized LAN only in `.local`).
/// Enforces `DataPolicy`, `NoCloudRedirect`, 4 MB attachment ceiling, and base64-free audit logging.
public struct ImageGenerator: Sendable {
    public static let openAIImagesURL = URL(string: "https://api.openai.com/v1/images/generations")!
    public static let requestTimeoutSeconds: TimeInterval = 60.0
    public static let maxResponseBytes = 24 * 1024 * 1024

    public static let localUnconfiguredPrompt =
        "当前为仅本地模式（Local），且未配置本地画图服务地址；为保护隐私不会自动调用公网画图，请在 Mac 高级设置中配置本地图像端点或切到混合模式。"

    public static let hybridUnconfiguredPrompt =
        "还没有配置可用的图像生成服务：可以在 Mac 大脑设置中配置 OpenAI 密钥，或在高级设置中填入本地 OpenAI 兼容图像端点。"

    private let transport: CloudBrain.Transport?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 65
        return URLSession(configuration: config, delegate: NoCloudRedirect(), delegateQueue: nil)
    }()

    public init(transport: CloudBrain.Transport? = nil) {
        self.transport = transport
    }

    // MARK: - Natural Mandarin Draw Intent Detection

    private static let drawExclusions = [
        "画面", "画质", "动画", "漫画", "电影", "电视", "视频", "播放", "摄像头", "摄像机", "监控", "截屏", "截图"
    ]

    private static let drawPrefixes = [
        "请帮我画一张", "请帮我画一幅", "请帮我画一只", "请帮我画一个", "请帮我画个", "请帮我画",
        "帮我画一张", "帮我画一幅", "帮我画一只", "帮我画一个", "帮我画个", "帮我画",
        "给我画一张", "给我画一幅", "给我画一只", "给我画一个", "给我画个", "给我画",
        "请你画一张", "请你画一幅", "请你画一只", "请你画一个", "请你画个", "请你画",
        "请画一张", "请画一幅", "请画一只", "请画一个", "请画个", "画一张", "画一幅", "画一只", "画一个", "画个",
        "帮我生成一张", "给我生成一张", "生成一张", "ai画一张", "ai画一幅", "ai画一只", "ai画一个", "ai画"
    ]

    /// Detects explicit AI image drawing utterances while rejecting negation, quotes, and video/camera phrases.
    public static func detectDrawIntent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
        if ExecutionPolicy.isRichMediaSendSuppressedByUtterance(trimmed) {
            return nil
        }
        let compact = trimmed.filter { !$0.isWhitespace }
        let lower = compact.lowercased()
        if drawExclusions.contains(where: { lower.contains($0) }) {
            return nil
        }
        for prefix in drawPrefixes {
            if lower.hasPrefix(prefix) {
                let tail = String(lower.dropFirst(prefix.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!？? "))
                if tail.count >= 2 {
                    return trimmed
                }
            }
        }
        return nil
    }

    /// Conservatively infers optional per-turn `quality` or `model` overrides from explicit user phrasing
    /// (e.g. "画精细一点" -> `high`, "用 sunburst 画" -> `gpt-image-2.6-sunburst`).
    public static func inferOverrides(from utterance: String) -> (quality: String?, model: String?) {
        let lower = utterance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return (nil, nil) }

        var inferredModel: String?
        if lower.contains("gpt-image-2.6-sunburst") || lower.contains("2.6-sunburst") {
            inferredModel = "gpt-image-2.6-sunburst"
        } else if lower.contains("gpt-image-2.5-sunburst") || lower.contains("2.5-sunburst") {
            inferredModel = "gpt-image-2.5-sunburst"
        } else if lower.contains("gpt-image-2.6-flare") || lower.contains("2.6-flare") {
            inferredModel = "gpt-image-2.6-flare"
        } else if lower.contains("gpt-image-2.5-flare") || lower.contains("2.5-flare") {
            inferredModel = "gpt-image-2.5-flare"
        } else if lower.contains("sunburst") {
            inferredModel = "gpt-image-2.6-sunburst"
        } else if lower.contains("flare") {
            inferredModel = "gpt-image-2.6-flare"
        } else if lower.contains("gpt-image-2") {
            inferredModel = "gpt-image-2"
        }

        var inferredQuality: String?
        let highHints = ["高画质", "画精细", "精细一点", "精细些", "精画", "高质量画", "高清一点", "画高清", "画得精细", "高清", "超清", "精修"]
        let lowHints = ["低画质", "极速画", "快速草图", "省钱画", "画快一点", "快点画", "随便快速画"]
        let mediumHints = ["中画质", "标准画质", "均衡画质"]
        if highHints.contains(where: { lower.contains($0) }) {
            inferredQuality = "high"
        } else if lowHints.contains(where: { lower.contains($0) }) {
            inferredQuality = "low"
        } else if mediumHints.contains(where: { lower.contains($0) }) {
            inferredQuality = "medium"
        }

        return (inferredQuality, inferredModel)
    }

    // MARK: - Generation Entry Point

    /// Generates an image authorized by an `ExecutionPolicy`-issued `ImageGenerationRequest`.
    /// Enforces `DataPolicy` BEFORE constructing or sending any HTTP request.
    public func generate(
        _ approved: ImageGenerationRequest,
        settings: ImageGenerationSettings,
        policy: DataPolicy,
        allowLAN: Bool = false,
        openAIKey: String? = nil,
        localAPIKey: String? = nil,
        memberName: String = "默认成员",
        auditSource: AuditSource = .mac,
        auditStore: AuditLogStore? = nil
    ) async throws -> ImageGenerationResult {
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let cleanOpenAIKey = (openAIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCloudKey = !cleanOpenAIKey.isEmpty && !cleanOpenAIKey.contains(where: \.isWhitespace)
        let hasLocal = settings.hasLocalEndpoint

        func recordAudit(
            route: AuditRoute,
            outbound: AuditOutbound,
            summary: String,
            actions: [String],
            verified: Bool
        ) async -> Int {
            let ms = Self.elapsedMs(since: started)
            if let auditStore {
                await auditStore.record(AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: route,
                    outbound: outbound,
                    summary: summary,
                    actionsExecuted: actions,
                    verified: verified,
                    latencyMs: ms,
                    canceled: false
                ))
            }
            return ms
        }

        func runLocalEndpoint() async throws -> ImageGenerationResult {
            let endpoint = try CompatibleEndpoint(settings.localAddress)
            // Hard DataPolicy gate: in `.local` blocks public internet and unauthorized LAN before any socket opens.
            try policy.validateEndpoint(endpoint, allowLAN: allowLAN)
            let url = endpoint.baseURL.appending(path: "images/generations")
            let modelName = settings.localModel.isEmpty ? (approved.modelOverride ?? settings.cloudModel) : settings.localModel
            let cleanLocalKey = (localAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveSize = approved.size.isEmpty ? settings.defaultSize : approved.size
            let isLocalNet = endpoint.isLoopback || endpoint.isLAN
            let outbound: AuditOutbound = isLocalNet ? .none : .cloud
            let route: AuditRoute = isLocalNet ? .localLLM : .cloud
            do {
                // Never inject OpenAI-specific `quality` into local/third-party compatible endpoints.
                let rawImage = try await invokeImagesAPI(
                    url: url,
                    model: modelName,
                    prompt: approved.prompt,
                    size: effectiveSize,
                    quality: nil,
                    bearerKey: cleanLocalKey.isEmpty ? nil : cleanLocalKey,
                    policy: policy,
                    allowLAN: allowLAN
                )
                let attachment = try Self.makeBoundedAttachment(
                    rawImageData: rawImage,
                    caption: "AI 绘图 · 本地 \(modelName)"
                )
                let provider = isLocalNet ? "本地图像 · \(modelName)" : "兼容图像 · \(modelName)"
                let answer = "画好了，已生成图片并发送给你。"
                let ms = await recordAudit(
                    route: route,
                    outbound: outbound,
                    summary: "[AI 绘图 · \(modelName)] \(AuditRedactor.redact(approved.prompt, maxLength: 80)) → 已生成 \(attachment.filename)（\(attachment.formattedByteCount)）",
                    actions: ["AI 绘图（\(provider)）"],
                    verified: true
                )
                return ImageGenerationResult(
                    attachment: attachment,
                    answer: answer,
                    route: route,
                    outbound: outbound,
                    provider: provider,
                    warning: false,
                    latencyMs: ms,
                    actualModel: modelName,
                    fallbackModelsTried: [modelName]
                )
            } catch let apiErr as UpstreamImageError {
                let msg = apiErr.userFacingSummary(model: modelName)
                _ = await recordAudit(
                    route: route,
                    outbound: outbound,
                    summary: "[AI 绘图失败 · \(modelName)] \(AuditRedactor.redact(msg, maxLength: 140))",
                    actions: [],
                    verified: false
                )
                throw Problem.message(msg)
            } catch is CancellationError {
                _ = await recordAudit(
                    route: route,
                    outbound: outbound,
                    summary: "[AI 绘图取消 · \(modelName)] 已取消",
                    actions: [],
                    verified: false
                )
                throw CancellationError()
            } catch {
                let msg = AuditRedactor.redact(error.localizedDescription, maxLength: 140)
                _ = await recordAudit(
                    route: route,
                    outbound: outbound,
                    summary: "[AI 绘图失败 · \(modelName)] \(msg)",
                    actions: [],
                    verified: false
                )
                throw error
            }
        }

        func runCloudOpenAI() async throws -> ImageGenerationResult {
            // Hard DataPolicy gate: NEVER call public OpenAI images endpoint in `.local`.
            guard policy.allowsCloudModels else {
                let msg = Self.localUnconfiguredPrompt
                let ms = await recordAudit(
                    route: .fastPath,
                    outbound: .none,
                    summary: "[AI 绘图] 本地模式硬拦截公网调用",
                    actions: [],
                    verified: false
                )
                return ImageGenerationResult(
                    attachment: nil,
                    answer: msg,
                    route: .fastPath,
                    outbound: .none,
                    provider: "本地策略拦截",
                    warning: true,
                    latencyMs: ms
                )
            }
            guard hasCloudKey else {
                let msg = Self.hybridUnconfiguredPrompt
                let ms = await recordAudit(
                    route: .fastPath,
                    outbound: .none,
                    summary: "[AI 绘图] 未配置 OpenAI 密钥",
                    actions: [],
                    verified: false
                )
                return ImageGenerationResult(
                    attachment: nil,
                    answer: msg,
                    route: .fastPath,
                    outbound: .none,
                    provider: "图像未配置",
                    warning: true,
                    latencyMs: ms
                )
            }

            let normalizedCloud = ImageGenerationSettings.normalizeCloudModelAndQuality(
                model: approved.modelOverride ?? settings.cloudModel,
                quality: approved.quality
            )
            let primaryModel = normalizedCloud.model ?? settings.cloudModel
            let chain = ImageGenerationSettings.fallbackChain(startingWith: primaryModel)
            let effectiveSize = approved.size.isEmpty ? settings.defaultSize : approved.size
            let effectiveQuality = normalizedCloud.quality ?? settings.defaultQuality
            var triedModels = [String]()
            var failureSummaries = [String]()

            for (idx, candidateModel) in chain.enumerated() {
                try Task.checkCancellation()
                triedModels.append(candidateModel)
                do {
                    let rawImage = try await invokeImagesAPI(
                        url: Self.openAIImagesURL,
                        model: candidateModel,
                        prompt: approved.prompt,
                        size: effectiveSize,
                        quality: effectiveQuality,
                        bearerKey: cleanOpenAIKey,
                        policy: policy,
                        allowLAN: allowLAN
                    )
                    let attachment = try Self.makeBoundedAttachment(
                        rawImageData: rawImage,
                        caption: "AI 绘图 · \(candidateModel)"
                    )
                    let usedFallback = idx > 0
                    let provider = "OpenAI 图像 · \(candidateModel)"
                    let answer = usedFallback
                        ? "画好了（主模型不可用，已自动回退到 \(candidateModel)），已生成图片并发送给你。"
                        : "画好了，已生成图片并发送给你。"
                    let fallbackNote = usedFallback
                        ? "（回退链：\(triedModels.joined(separator: "→"))）"
                        : ""
                    let ms = await recordAudit(
                        route: .cloud,
                        outbound: .cloud,
                        summary: "[AI 绘图 · \(candidateModel) · quality=\(effectiveQuality)\(fallbackNote)] \(AuditRedactor.redact(approved.prompt, maxLength: 70)) → 已生成 \(attachment.filename)（\(attachment.formattedByteCount)）",
                        actions: ["AI 绘图（\(provider) · quality=\(effectiveQuality)）"],
                        verified: true
                    )
                    return ImageGenerationResult(
                        attachment: attachment,
                        answer: answer,
                        route: .cloud,
                        outbound: .cloud,
                        provider: provider,
                        warning: false,
                        latencyMs: ms,
                        actualModel: candidateModel,
                        actualQuality: effectiveQuality,
                        fallbackModelsTried: triedModels
                    )
                } catch let apiErr as UpstreamImageError {
                    failureSummaries.append("\(candidateModel): \(apiErr.compactTag)")
                    let hasNext = idx + 1 < chain.count
                    if hasNext && apiErr.shouldFallbackToNextModel {
                        continue
                    }
                    let finalMsg: String
                    if failureSummaries.count > 1 {
                        finalMsg = "图像生成失败（已依次尝试 \(failureSummaries.joined(separator: "；"))）：\(apiErr.shortReason)"
                    } else {
                        finalMsg = apiErr.userFacingSummary(model: candidateModel)
                    }
                    _ = await recordAudit(
                        route: .cloud,
                        outbound: .cloud,
                        summary: "[AI 绘图失败 · \(triedModels.joined(separator: "→")) · quality=\(effectiveQuality)] \(AuditRedactor.redact(finalMsg, maxLength: 140))",
                        actions: [],
                        verified: false
                    )
                    throw Problem.message(finalMsg)
                } catch is CancellationError {
                    _ = await recordAudit(
                        route: .cloud,
                        outbound: .cloud,
                        summary: "[AI 绘图取消 · \(candidateModel)] 已取消",
                        actions: [],
                        verified: false
                    )
                    throw CancellationError()
                } catch {
                    let msg = AuditRedactor.redact(error.localizedDescription, maxLength: 140)
                    _ = await recordAudit(
                        route: .cloud,
                        outbound: .cloud,
                        summary: "[AI 绘图失败 · \(candidateModel)] \(msg)",
                        actions: [],
                        verified: false
                    )
                    throw error
                }
            }

            let exhausted = "图像生成失败（已尝试 \(failureSummaries.joined(separator: "；"))）。"
            _ = await recordAudit(
                route: .cloud,
                outbound: .cloud,
                summary: "[AI 绘图失败] \(AuditRedactor.redact(exhausted, maxLength: 140))",
                actions: [],
                verified: false
            )
            throw Problem.message(exhausted)
        }

        switch policy {
        case .local:
            guard hasLocal else {
                let ms = await recordAudit(
                    route: .fastPath,
                    outbound: .none,
                    summary: "[AI 绘图] 本地模式未配置本地图像端点，未上云",
                    actions: [],
                    verified: false
                )
                return ImageGenerationResult(
                    attachment: nil,
                    answer: Self.localUnconfiguredPrompt,
                    route: .fastPath,
                    outbound: .none,
                    provider: "本地图像未配置",
                    warning: true,
                    latencyMs: ms
                )
            }
            return try await runLocalEndpoint()

        case .hybrid, .realtime:
            if settings.preferLocal {
                if hasLocal { return try await runLocalEndpoint() }
                if hasCloudKey { return try await runCloudOpenAI() }
            } else {
                if hasCloudKey { return try await runCloudOpenAI() }
                if hasLocal { return try await runLocalEndpoint() }
            }
            let ms = await recordAudit(
                route: .fastPath,
                outbound: .none,
                summary: "[AI 绘图] 未配置可用图像生成服务",
                actions: [],
                verified: false
            )
            return ImageGenerationResult(
                attachment: nil,
                answer: Self.hybridUnconfiguredPrompt,
                route: .fastPath,
                outbound: .none,
                provider: "图像未配置",
                warning: true,
                latencyMs: ms
            )
        }
    }

    // MARK: - Structured Upstream Error Parsing & Redaction

    public struct UpstreamImageError: Error, Equatable, Sendable {
        public let statusCode: Int
        public let errorCode: String?
        public let errorParam: String?
        public let errorMessage: String?

        public init(statusCode: Int, errorCode: String? = nil, errorParam: String? = nil, errorMessage: String? = nil) {
            self.statusCode = statusCode
            self.errorCode = errorCode
            self.errorParam = errorParam
            self.errorMessage = errorMessage
        }

        public static func parse(statusCode: Int, data: Data) -> UpstreamImageError {
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = root["error"] as? [String: Any] {
                let code = (err["code"] as? String ?? err["type"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let param = (err["param"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let rawMsg = (err["message"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanCode = (code?.isEmpty == false) ? AuditRedactor.redact(code!, maxLength: 48) : nil
                let cleanParam = (param?.isEmpty == false) ? AuditRedactor.redact(param!, maxLength: 32) : nil
                let cleanMsg = (rawMsg?.isEmpty == false) ? Self.scrubCredentials(rawMsg!) : nil
                return UpstreamImageError(
                    statusCode: statusCode,
                    errorCode: cleanCode,
                    errorParam: cleanParam,
                    errorMessage: cleanMsg
                )
            }
            let snippet = String(decoding: data.prefix(240), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return UpstreamImageError(
                statusCode: statusCode,
                errorCode: nil,
                errorParam: nil,
                errorMessage: snippet.isEmpty ? nil : Self.scrubCredentials(snippet)
            )
        }

        private static func scrubCredentials(_ raw: String) -> String {
            var text = AuditRedactor.redact(raw, maxLength: 140)
            let extraPatterns = [
                #"(?i)cookie\s*[:=]\s*[^\s,;]+"#,
                #"(?i)set-cookie\s*[:=]\s*[^\s,;]+"#,
                #"(?i)x-api-key\s*[:=]\s*[^\s,;]+"#
            ]
            for pattern in extraPatterns {
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "[REDACTED]")
                }
            }
            return text
        }

        /// True when the error indicates org verification / unsupported or unavailable model -> safe to try next model.
        public var shouldFallbackToNextModel: Bool {
            guard statusCode == 400 || statusCode == 403 || statusCode == 404 else {
                return false
            }
            let code = (errorCode ?? "").lowercased()
            let param = (errorParam ?? "").lowercased()
            let msg = (errorMessage ?? "").lowercased()
            if code.contains("invalid_api_key") || msg.contains("incorrect api key") {
                return false
            }
            let markers = [
                "must be verified",
                "organization must be verified",
                "verify organization",
                "model_not_found",
                "does not exist",
                "do not have access",
                "unsupported",
                "not supported",
                "unknown model",
                "invalid model"
            ]
            if markers.contains(where: { code.contains($0) || msg.contains($0) }) {
                return true
            }
            if param == "model" && (code.contains("invalid") || statusCode == 400 || statusCode == 404) {
                return true
            }
            if statusCode == 403 || statusCode == 404 {
                return true
            }
            return false
        }

        public var compactTag: String {
            var pieces = ["HTTP \(statusCode)"]
            if let errorCode, !errorCode.isEmpty { pieces.append("code=\(errorCode)") }
            if let errorParam, !errorParam.isEmpty { pieces.append("param=\(errorParam)") }
            return pieces.joined(separator: ",")
        }

        public var shortReason: String {
            if let errorMessage, !errorMessage.isEmpty {
                return errorMessage
            }
            switch statusCode {
            case 401: return "API 密钥无效或无权限"
            case 403: return "当前账号/组织暂无该生图模型访问权限"
            case 404: return "所选生图模型不存在"
            case 429: return "触发限流或额度不足"
            default: return "请检查生图模型名称、参数与服务状态"
            }
        }

        public func userFacingSummary(model: String) -> String {
            if statusCode == 401 {
                return "图像生成服务拒绝访问，请核对 API 密钥（\(model) · \(compactTag)）。"
            }
            if statusCode == 429 {
                return "图像生成服务触发限流或额度不足，请稍后再试（\(model) · \(compactTag)）。"
            }
            return "图像生成失败（\(model) · \(compactTag)）：\(shortReason)"
        }
    }

    // MARK: - Strict Per-Model Request Builder & HTTP Helpers

    public static func isGPTImageModel(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("gpt-image")
    }

    /// Normalizes requested image size so `gpt-image-2*` and compatible endpoints always receive a legal size.
    public static func normalizedSize(_ rawSize: String, for model: String) -> String {
        let lower = rawSize.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isGPTImageModel(model) {
            let allowed = ["1024x1024", "1536x1024", "1024x1536", "auto"]
            return allowed.contains(lower) ? lower : "1024x1024"
        }
        return ImageGenerationSettings.supportedSizes.contains(lower) ? lower : "1024x1024"
    }

    /// Builds a strictly validated JSON payload for `/v1/images/generations`.
    /// - Never sends legacy `response_format` (which triggers HTTP 400 on `gpt-image-2*`).
    /// - Includes `"quality"` only when explicitly set to `"low"`, `"medium"`, or `"high"` (`"auto"` / `nil` omitted).
    public static func buildRequestPayload(
        model: String,
        prompt: String,
        size: String,
        quality: String? = nil
    ) throws -> Data {
        let resolvedSize = normalizedSize(size, for: model)
        var payload: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "n": 1,
            "size": resolvedSize
        ]
        if let rawQuality = quality?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["low", "medium", "high"].contains(rawQuality) {
            payload["quality"] = rawQuality
        }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    private func invokeImagesAPI(
        url: URL,
        model: String,
        prompt: String,
        size: String,
        quality: String?,
        bearerKey: String?,
        policy: DataPolicy,
        allowLAN: Bool
    ) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerKey, !bearerKey.isEmpty {
            request.setValue("Bearer \(bearerKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try Self.buildRequestPayload(model: model, prompt: prompt, size: size, quality: quality)

        let data: Data
        let status: Int
        do {
            if let transport {
                (data, status) = try await transport(request)
            } else {
                let (respData, response) = try await Self.session.data(for: request)
                data = respData
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch {
            throw Problem.message("图像生成服务连接失败或超时，请检查网络或服务状态。")
        }

        try Task.checkCancellation()
        guard data.count <= Self.maxResponseBytes else {
            throw Problem.message("图像生成接口返回体积过大，已安全拦截。")
        }

        guard (200..<300).contains(status) else {
            throw UpstreamImageError.parse(statusCode: status, data: data)
        }

        return try await extractOrFetchImageBytes(from: data, policy: policy, allowLAN: allowLAN)
    }

    private func extractOrFetchImageBytes(
        from responseData: Data,
        policy: DataPolicy,
        allowLAN: Bool
    ) async throws -> Data {
        if let inline = try? Self.extractImageBytes(from: responseData) {
            return inline
        }
        guard let url = Self.extractImageURL(from: responseData) else {
            throw Problem.message("图像生成接口未返回可用的图片数据（无 b64_json 或合法图片 url）。")
        }
        try Self.validateImageDownloadURL(url, policy: policy, allowLAN: allowLAN)
        var req = URLRequest(url: url, timeoutInterval: 30.0)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let imgData: Data
        let code: Int
        do {
            if let transport {
                (imgData, code) = try await transport(req)
            } else {
                let (bytes, response) = try await Self.session.data(for: req)
                imgData = bytes
                code = (response as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch {
            throw Problem.message("拉取生成的图片链接失败，请稍后重试。")
        }
        guard (200..<300).contains(code), !imgData.isEmpty, imgData.count <= Self.maxResponseBytes else {
            throw Problem.message("拉取生成的图片失败（HTTP \(code)）。")
        }
        return imgData
    }

    static func extractImageURL(from responseData: Data) -> URL? {
        guard let root = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return nil
        }
        let rawURL: String?
        if let items = root["data"] as? [[String: Any]], let first = items.first, let u = first["url"] as? String {
            rawURL = u
        } else if let u = root["url"] as? String {
            rawURL = u
        } else {
            rawURL = nil
        }
        guard let rawURL, let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return url
    }

    static func validateImageDownloadURL(_ url: URL, policy: DataPolicy, allowLAN: Bool) throws {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw Problem.message("生成的图片下载地址不合法，已安全拦截。")
        }
        let isLoopback = DataPolicy.isLoopbackHost(host)
        let isLAN = DataPolicy.isLANHost(host)
        switch policy {
        case .local:
            guard scheme == "https" || (scheme == "http" && (isLoopback || (allowLAN && isLAN))) else {
                throw Problem.message("当前为本地数据策略（Local），已拦截公网图片链接下载。")
            }
            if !isLoopback && !(allowLAN && isLAN) {
                throw Problem.message("当前为本地数据策略（Local），已拦截公网图片链接下载。")
            }
        case .hybrid, .realtime:
            guard scheme == "https" || (scheme == "http" && isLoopback) else {
                throw Problem.message("仅允许通过 HTTPS 或本机回环地址下载生成图片。")
            }
        }
    }

    static func extractImageBytes(from responseData: Data) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw Problem.message("未能解析图像生成接口的返回内容。")
        }
        if let items = root["data"] as? [[String: Any]], let first = items.first {
            if let b64 = first["b64_json"] as? String,
               let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
               !decoded.isEmpty {
                return decoded
            }
            if let b64 = first["image_base64"] as? String,
               let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
               !decoded.isEmpty {
                return decoded
            }
        }
        if let b64 = root["b64_json"] as? String,
           let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
           !decoded.isEmpty {
            return decoded
        }
        throw Problem.message("图像生成接口未返回可用的内联图片数据。")
    }

    /// Validates image bytes and guarantees the returned attachment stays within `MediaAttachment.maxImageBytes` (4 MB).
    static func makeBoundedAttachment(rawImageData: Data, caption: String) throws -> MediaAttachment {
        guard !rawImageData.isEmpty else {
            throw Problem.message("生成的图片数据为空。")
        }
        let stamp = timestampTag()
        // Detect format via magic bytes; if valid PNG/JPEG/WebP and <= 4 MB, preserve original quality.
        if rawImageData.count <= MediaAttachment.maxImageBytes,
           let format = detectImageFormat(rawImageData) {
            return try MediaAttachment.validated(
                kind: .image,
                filename: "jarvis-art-\(stamp).\(format.ext)",
                mimeType: format.mime,
                data: rawImageData,
                caption: caption
            )
        }
        // Oversized (> 4 MB) or other CGImage-decodable format: downsample purely in memory to bounded JPEG.
        let downsampled = try CameraImageProcessor.downsampleToJPEG(
            rawImageData,
            maxDimension: 1536,
            quality: 0.82,
            maxOutputBytes: MediaAttachment.maxImageBytes
        )
        return try MediaAttachment.validated(
            kind: .image,
            filename: "jarvis-art-\(stamp).jpg",
            mimeType: "image/jpeg",
            data: downsampled.data,
            caption: "\(caption) · \(downsampled.width)×\(downsampled.height)"
        )
    }

    private static func detectImageFormat(_ data: Data) -> (ext: String, mime: String)? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        // PNG: 89 50 4E 47
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return ("png", "image/png")
        }
        // JPEG: FF D8 FF
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return ("jpg", "image/jpeg")
        }
        // WebP: RIFF....WEBP
        if bytes.count >= 12 &&
            bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
            bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return ("webp", "image/webp")
        }
        return nil
    }

    private static func timestampTag() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let comps = start.duration(to: .now).components
        return Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
    }
}
