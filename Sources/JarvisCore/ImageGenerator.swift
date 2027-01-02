import Foundation
import ImageIO
import JarvisLink
import UniformTypeIdentifiers

// MARK: - Image Generation Settings (Zero Hardcoded IPs or Credentials)

public struct ImageGenerationSettings: Codable, Equatable, Sendable {
    public static let defaultCloudModel = "gpt-image-1"
    public static let cloudModelKey = "jarvis.image.cloud.model"
    public static let localAddressKey = "jarvis.image.local.address"
    public static let localModelKey = "jarvis.image.local.model"
    public static let preferLocalKey = "jarvis.image.preferLocal"

    public static let supportedSizes: [String] = ["1024x1024", "1024x1536", "1536x1024"]

    public var cloudModel: String
    public var localAddress: String
    public var localModel: String
    public var preferLocal: Bool

    public init(
        cloudModel: String = ImageGenerationSettings.defaultCloudModel,
        localAddress: String = "",
        localModel: String = "",
        preferLocal: Bool = false
    ) {
        let cleanCloud = cloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudModel = cleanCloud.isEmpty ? Self.defaultCloudModel : String(cleanCloud.prefix(64))
        self.localAddress = localAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localModel = String(localModel.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        self.preferLocal = preferLocal
    }

    public var hasLocalEndpoint: Bool {
        !localAddress.isEmpty
    }

    public static func load(from defaults: UserDefaults = .standard) -> ImageGenerationSettings {
        let cloud = defaults.string(forKey: cloudModelKey) ?? defaultCloudModel
        let addr = defaults.string(forKey: localAddressKey) ?? ""
        let localModel = defaults.string(forKey: localModelKey) ?? ""
        let prefer = defaults.bool(forKey: preferLocalKey)
        return ImageGenerationSettings(
            cloudModel: cloud,
            localAddress: addr,
            localModel: localModel,
            preferLocal: prefer
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(cloudModel, forKey: Self.cloudModelKey)
        defaults.set(localAddress, forKey: Self.localAddressKey)
        defaults.set(localModel, forKey: Self.localModelKey)
        defaults.set(preferLocal, forKey: Self.preferLocalKey)
    }

    /// Produces a sanitized, credential-free, IP-free summary label for `AssistantConfigSummary`.
    public func sanitizedSummary(policy: DataPolicy, hasOpenAIKey: Bool) -> String? {
        switch policy {
        case .local:
            if hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "本地兼容端点（\(m)）"
            }
            return nil
        case .hybrid, .realtime:
            if preferLocal && hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "优先本地（\(m)）"
            }
            if hasOpenAIKey {
                return "云端 \(cloudModel)"
            }
            if hasLocalEndpoint {
                let m = localModel.isEmpty ? "兼容模型" : localModel
                return "本地兼容端点（\(m)）"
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
    public let rawUtterance: String

    init(prompt: String, size: String, rawUtterance: String) {
        self.prompt = prompt
        self.size = size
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

    public init(
        attachment: MediaAttachment?,
        answer: String,
        route: AuditRoute,
        outbound: AuditOutbound,
        provider: String,
        warning: Bool = false,
        latencyMs: Int = 0
    ) {
        self.attachment = attachment
        self.answer = answer
        self.route = route
        self.outbound = outbound
        self.provider = provider
        self.warning = warning
        self.latencyMs = max(0, latencyMs)
    }
}

// MARK: - Native Zero-Dependency AI Image Generator

/// Pure native Swift 6 image generator supporting:
/// - Cloud OpenAI `/v1/images/generations` (default `gpt-image-1`, reusing existing OpenAI credentials under `DataPolicy`),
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
            let modelName = settings.localModel.isEmpty ? settings.cloudModel : settings.localModel
            let cleanLocalKey = (localAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawImage = try await invokeImagesAPI(
                url: url,
                model: modelName,
                prompt: approved.prompt,
                size: approved.size,
                bearerKey: cleanLocalKey.isEmpty ? nil : cleanLocalKey,
                includeResponseFormatB64: false
            )
            let attachment = try Self.makeBoundedAttachment(
                rawImageData: rawImage,
                caption: "AI 绘图 · 本地 \(modelName)"
            )
            let isLocalNet = endpoint.isLoopback || endpoint.isLAN
            let outbound: AuditOutbound = isLocalNet ? .none : .cloud
            let route: AuditRoute = isLocalNet ? .localLLM : .cloud
            let provider = isLocalNet ? "本地图像 · \(modelName)" : "兼容图像 · \(modelName)"
            let answer = "画好了，已生成图片并发送给你。"
            let ms = await recordAudit(
                route: route,
                outbound: outbound,
                summary: "[AI 绘图] \(AuditRedactor.redact(approved.prompt, maxLength: 80)) → 已生成 \(attachment.filename)（\(attachment.formattedByteCount)）",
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
                latencyMs: ms
            )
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
            let modelName = settings.cloudModel
            let includeRespFmt = modelName.lowercased().hasPrefix("dall-e")
            let rawImage = try await invokeImagesAPI(
                url: Self.openAIImagesURL,
                model: modelName,
                prompt: approved.prompt,
                size: approved.size,
                bearerKey: cleanOpenAIKey,
                includeResponseFormatB64: includeRespFmt
            )
            let attachment = try Self.makeBoundedAttachment(
                rawImageData: rawImage,
                caption: "AI 绘图 · \(modelName)"
            )
            let provider = "OpenAI 图像 · \(modelName)"
            let answer = "画好了，已生成图片并发送给你。"
            let ms = await recordAudit(
                route: .cloud,
                outbound: .cloud,
                summary: "[AI 绘图] \(AuditRedactor.redact(approved.prompt, maxLength: 80)) → 已生成 \(attachment.filename)（\(attachment.formattedByteCount)）",
                actions: ["AI 绘图（\(provider)）"],
                verified: true
            )
            return ImageGenerationResult(
                attachment: attachment,
                answer: answer,
                route: .cloud,
                outbound: .cloud,
                provider: provider,
                warning: false,
                latencyMs: ms
            )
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

    // MARK: - HTTP & Image Bounding Helpers

    private func invokeImagesAPI(
        url: URL,
        model: String,
        prompt: String,
        size: String,
        bearerKey: String?,
        includeResponseFormatB64: Bool
    ) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerKey, !bearerKey.isEmpty {
            request.setValue("Bearer \(bearerKey)", forHTTPHeaderField: "Authorization")
        }

        var payload: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "n": 1,
            "size": size
        ]
        if includeResponseFormatB64 {
            payload["response_format"] = "b64_json"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])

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
        } catch {
            throw Problem.message("图像生成服务连接失败或超时，请检查网络或服务状态。")
        }

        try Task.checkCancellation()
        guard data.count <= Self.maxResponseBytes else {
            throw Problem.message("图像生成接口返回体积过大，已安全拦截。")
        }

        switch status {
        case 200:
            break
        case 401, 403:
            throw Problem.message("图像生成服务拒绝访问，请核对 API 密钥与权限（HTTP \(status)）。")
        case 429:
            throw Problem.message("图像生成服务触发限流或额度不足，请稍后再试（HTTP 429）。")
        default:
            throw Problem.message("图像生成失败（HTTP \(status)），请检查模型名称与服务状态。")
        }

        return try Self.extractImageBytes(from: data)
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
        throw Problem.message("图像生成接口未返回可用的图片数据（仅接受内联图像数据，不自动跳转外部链接）。")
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
