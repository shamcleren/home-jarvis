import Foundation

// MARK: - Local Service Kinds & Health Model

public enum LocalServiceKind: String, CaseIterable, Codable, Sendable {
    case llm
    case asr
    case tts
    case hubApp

    public var displayName: String {
        switch self {
        case .llm: "本地大模型 (llama-server)"
        case .asr: "本地语音识别 (whisper-server)"
        case .tts: "本地语音合成 (Kokoro-FastAPI)"
        case .hubApp: "家庭助手主应用 (HomeJarvis)"
        }
    }

    public var shortName: String {
        switch self {
        case .llm: "LLM"
        case .asr: "ASR"
        case .tts: "TTS"
        case .hubApp: "主应用"
        }
    }

    public var defaultLabel: String {
        switch self {
        case .llm: "local.homejarvis.llama-server"
        case .asr: "local.homejarvis.whisper-server"
        case .tts: "local.homejarvis.kokoro-tts"
        case .hubApp: "local.homejarvis.app"
        }
    }
}

public enum ServiceHealthState: String, CaseIterable, Codable, Sendable {
    case healthy
    case degraded
    case down
    case disabled

    public var label: String {
        switch self {
        case .healthy: "正常"
        case .degraded: "降级"
        case .down: "离线"
        case .disabled: "未启用"
        }
    }

    public var isOperational: Bool {
        self == .healthy || self == .disabled
    }
}

public struct ServiceHealthRecord: Equatable, Identifiable, Sendable {
    public var id: String { service.rawValue }
    public let service: LocalServiceKind
    public let state: ServiceHealthState
    public let endpoint: String?
    public let detail: String
    public let recoveryHint: String?
    public let checkedAt: Date
    public let latencyMs: Int?

    public init(
        service: LocalServiceKind,
        state: ServiceHealthState,
        endpoint: String? = nil,
        detail: String,
        recoveryHint: String? = nil,
        checkedAt: Date = Date(),
        latencyMs: Int? = nil
    ) {
        self.service = service
        self.state = state
        self.endpoint = endpoint
        self.detail = detail
        self.recoveryHint = recoveryHint
        self.checkedAt = checkedAt
        self.latencyMs = latencyMs
    }
}

public struct LocalServicesSnapshot: Equatable, Sendable {
    public let llm: ServiceHealthRecord
    public let asr: ServiceHealthRecord
    public let tts: ServiceHealthRecord
    public let checkedAt: Date

    public init(
        llm: ServiceHealthRecord,
        asr: ServiceHealthRecord,
        tts: ServiceHealthRecord,
        checkedAt: Date = Date()
    ) {
        self.llm = llm
        self.asr = asr
        self.tts = tts
        self.checkedAt = checkedAt
    }

    public var records: [ServiceHealthRecord] { [llm, asr, tts] }

    public var allHealthy: Bool {
        records.allSatisfy { $0.state == .healthy || $0.state == .disabled }
    }

    public var hasIssue: Bool { !allHealthy }

    public var summaryLabel: String {
        let downList = records.filter { $0.state == .down || $0.state == .degraded }
        if downList.isEmpty {
            let activeCount = records.filter { $0.state == .healthy }.count
            return activeCount > 0 ? "本地服务正常（\(activeCount)/3 在线）" : "本地服务未启用"
        }
        let names = downList.map(\.service.shortName).joined(separator: "/")
        return "\(names) 异常"
    }

    public var degradedGuidance: String? {
        var hints = [String]()
        if llm.state == .down || llm.state == .degraded {
            hints.append("本地模型不可用时，快捷媒体控制与本地规则仍可继续响应，不会静默回落云端。")
        }
        if asr.state == .down || asr.state == .degraded {
            hints.append("外部 ASR 不可用时，可在大脑设置临时切回 Apple 设备端听写。")
        }
        if tts.state == .down || tts.state == .degraded {
            hints.append("外部 TTS 不可用时，可在大脑设置临时切回 Apple 系统语音播报。")
        }
        return hints.isEmpty ? nil : hints.joined(separator: " ")
    }
}

// MARK: - launchd LaunchAgent Plist Generator

public struct LaunchAgentPlist: Equatable, Sendable {
    public let label: String
    public let filename: String
    public let xmlData: Data

    public init(label: String, xmlData: Data) {
        self.label = label
        self.filename = "\(label).plist"
        self.xmlData = xmlData
    }

    public var xmlString: String {
        String(data: xmlData, encoding: .utf8) ?? ""
    }
}

public enum LaunchAgentGenerator {
    /// Strict loopback host enforced for all local inference/speech services.
    public static let loopbackHost = "127.0.0.1"

    public struct LLMConfig: Equatable, Sendable {
        public var label: String
        public var executablePath: String
        public var modelPath: String
        public var port: Int
        public var contextSize: Int
        public var cacheReuse: Int?
        public var extraArgs: [String]
        public var logDirectory: String

        public init(
            label: String = LocalServiceKind.llm.defaultLabel,
            executablePath: String,
            modelPath: String,
            port: Int = 11434,
            contextSize: Int = 4096,
            cacheReuse: Int? = 256,
            extraArgs: [String] = [],
            logDirectory: String
        ) {
            self.label = label
            self.executablePath = executablePath
            self.modelPath = modelPath
            self.port = port
            self.contextSize = contextSize
            self.cacheReuse = cacheReuse
            self.extraArgs = extraArgs
            self.logDirectory = logDirectory
        }
    }

    public struct WhisperConfig: Equatable, Sendable {
        public var label: String
        public var executablePath: String
        public var modelPath: String
        public var port: Int
        public var language: String
        public var extraArgs: [String]
        public var logDirectory: String

        public init(
            label: String = LocalServiceKind.asr.defaultLabel,
            executablePath: String,
            modelPath: String,
            port: Int = 8080,
            language: String = "zh",
            extraArgs: [String] = [],
            logDirectory: String
        ) {
            self.label = label
            self.executablePath = executablePath
            self.modelPath = modelPath
            self.port = port
            self.language = language
            self.extraArgs = extraArgs
            self.logDirectory = logDirectory
        }
    }

    public struct KokoroConfig: Equatable, Sendable {
        public var label: String
        public var executablePath: String
        public var workingDirectory: String
        public var port: Int
        public var appModule: String
        public var extraArgs: [String]
        public var environment: [String: String]
        public var logDirectory: String

        public init(
            label: String = LocalServiceKind.tts.defaultLabel,
            executablePath: String,
            workingDirectory: String,
            port: Int = 8880,
            appModule: String = "api.src.main:app",
            extraArgs: [String] = [],
            environment: [String: String] = [:],
            logDirectory: String
        ) {
            self.label = label
            self.executablePath = executablePath
            self.workingDirectory = workingDirectory
            self.port = port
            self.appModule = appModule
            self.extraArgs = extraArgs
            self.environment = environment
            self.logDirectory = logDirectory
        }
    }

    public struct HomeJarvisAppConfig: Equatable, Sendable {
        public var label: String
        public var executablePath: String
        public var arguments: [String]
        public var keepAlive: Bool
        public var logDirectory: String

        public init(
            label: String = LocalServiceKind.hubApp.defaultLabel,
            executablePath: String = "/Applications/HomeJarvis.app/Contents/MacOS/HomeJarvis",
            arguments: [String] = ["--background"],
            keepAlive: Bool = true,
            logDirectory: String
        ) {
            self.label = label
            self.executablePath = executablePath
            self.arguments = arguments
            self.keepAlive = keepAlive
            self.logDirectory = logDirectory
        }
    }

    public static func generateLLM(_ config: LLMConfig) throws -> LaunchAgentPlist {
        try validateNonEmpty(config.label, field: "label")
        try validateNonEmpty(config.executablePath, field: "executablePath")
        try validateNonEmpty(config.modelPath, field: "modelPath")
        try validatePort(config.port)
        try validateNonEmpty(config.logDirectory, field: "logDirectory")

        var args = [
            config.executablePath,
            "--host", loopbackHost,
            "--port", String(config.port),
            "-m", config.modelPath,
            "-c", String(max(512, config.contextSize))
        ]
        if let reuse = config.cacheReuse, reuse > 0 {
            args.append(contentsOf: ["--cache-reuse", String(reuse)])
        }
        args.append(contentsOf: config.extraArgs)

        return try serializeAgent(
            label: config.label,
            programArguments: args,
            workingDirectory: nil,
            environment: nil,
            keepAlive: true,
            logDirectory: config.logDirectory,
            logPrefix: "llama-server"
        )
    }

    public static func generateWhisper(_ config: WhisperConfig) throws -> LaunchAgentPlist {
        try validateNonEmpty(config.label, field: "label")
        try validateNonEmpty(config.executablePath, field: "executablePath")
        try validateNonEmpty(config.modelPath, field: "modelPath")
        try validatePort(config.port)
        try validateNonEmpty(config.logDirectory, field: "logDirectory")

        var args = [
            config.executablePath,
            "--host", loopbackHost,
            "--port", String(config.port),
            "-m", config.modelPath
        ]
        let lang = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty {
            args.append(contentsOf: ["-l", lang])
        }
        args.append(contentsOf: config.extraArgs)

        return try serializeAgent(
            label: config.label,
            programArguments: args,
            workingDirectory: nil,
            environment: nil,
            keepAlive: true,
            logDirectory: config.logDirectory,
            logPrefix: "whisper-server"
        )
    }

    public static func generateKokoro(_ config: KokoroConfig) throws -> LaunchAgentPlist {
        try validateNonEmpty(config.label, field: "label")
        try validateNonEmpty(config.executablePath, field: "executablePath")
        try validateNonEmpty(config.workingDirectory, field: "workingDirectory")
        try validatePort(config.port)
        try validateNonEmpty(config.logDirectory, field: "logDirectory")

        var args = [
            config.executablePath,
            "-m", "uvicorn",
            config.appModule,
            "--host", loopbackHost,
            "--port", String(config.port)
        ]
        args.append(contentsOf: config.extraArgs)

        var env = config.environment
        env["HOST"] = loopbackHost
        env["PORT"] = String(config.port)

        return try serializeAgent(
            label: config.label,
            programArguments: args,
            workingDirectory: config.workingDirectory,
            environment: env,
            keepAlive: true,
            logDirectory: config.logDirectory,
            logPrefix: "kokoro-tts"
        )
    }

    public static func generateHomeJarvisApp(_ config: HomeJarvisAppConfig) throws -> LaunchAgentPlist {
        try validateNonEmpty(config.label, field: "label")
        try validateNonEmpty(config.executablePath, field: "executablePath")
        try validateNonEmpty(config.logDirectory, field: "logDirectory")

        let args = [config.executablePath] + config.arguments
        return try serializeAgent(
            label: config.label,
            programArguments: args,
            workingDirectory: nil,
            environment: nil,
            keepAlive: config.keepAlive,
            logDirectory: config.logDirectory,
            logPrefix: "home-jarvis"
        )
    }

    private static func serializeAgent(
        label: String,
        programArguments: [String],
        workingDirectory: String?,
        environment: [String: String]?,
        keepAlive: Bool,
        logDirectory: String,
        logPrefix: String
    ) throws -> LaunchAgentPlist {
        let cleanLogDir = logDirectory.hasSuffix("/") ? String(logDirectory.dropLast()) : logDirectory
        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": programArguments,
            "RunAtLoad": true,
            "KeepAlive": keepAlive,
            "ProcessType": "Interactive",
            "StandardOutPath": "\(cleanLogDir)/\(logPrefix).stdout.log",
            "StandardErrorPath": "\(cleanLogDir)/\(logPrefix).stderr.log"
        ]
        if let workingDirectory, !workingDirectory.isEmpty {
            plist["WorkingDirectory"] = workingDirectory
        }
        if let environment, !environment.isEmpty {
            plist["EnvironmentVariables"] = environment
        }
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        return LaunchAgentPlist(label: label, xmlData: data)
    }

    private static func validateNonEmpty(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("LaunchAgent 参数 \(field) 不能为空")
        }
    }

    private static func validatePort(_ port: Int) throws {
        guard (1...65535).contains(port) else {
            throw Problem.message("服务端口无效：\(port)")
        }
    }
}

// MARK: - Injectable Service Health Supervisor

public struct ServiceProbeResult: Equatable, Sendable {
    public let state: ServiceHealthState
    public let detail: String
    public let latencyMs: Int?

    public init(state: ServiceHealthState, detail: String, latencyMs: Int? = nil) {
        self.state = state
        self.detail = detail
        self.latencyMs = latencyMs
    }
}

public struct LocalServiceTarget: Equatable, Sendable {
    public let kind: LocalServiceKind
    public let enabled: Bool
    public let probeURL: URL?
    public let displayEndpoint: String?

    public init(
        kind: LocalServiceKind,
        enabled: Bool,
        probeURL: URL? = nil,
        displayEndpoint: String? = nil
    ) {
        self.kind = kind
        self.enabled = enabled
        self.probeURL = probeURL
        self.displayEndpoint = displayEndpoint ?? probeURL?.absoluteString
    }
}

public struct LocalServiceTargets: Equatable, Sendable {
    public let llm: LocalServiceTarget
    public let asr: LocalServiceTarget
    public let tts: LocalServiceTarget

    public init(
        llm: LocalServiceTarget,
        asr: LocalServiceTarget,
        tts: LocalServiceTarget
    ) {
        self.llm = llm
        self.asr = asr
        self.tts = tts
    }
}

public actor ServiceSupervisor {
    public typealias Probe = @Sendable (LocalServiceKind, URL) async -> ServiceProbeResult

    private let probe: Probe
    private var latest: LocalServicesSnapshot?

    public init(probe: Probe? = nil) {
        self.probe = probe ?? Self.defaultHTTPProbe
    }

    public func latestSnapshot() -> LocalServicesSnapshot? {
        latest
    }

    @discardableResult
    public func inspect(targets: LocalServiceTargets, now: Date = Date()) async -> LocalServicesSnapshot {
        async let llmRecord = inspectSingle(targets.llm, now: now)
        async let asrRecord = inspectSingle(targets.asr, now: now)
        async let ttsRecord = inspectSingle(targets.tts, now: now)
        let snapshot = await LocalServicesSnapshot(
            llm: llmRecord,
            asr: asrRecord,
            tts: ttsRecord,
            checkedAt: now
        )
        latest = snapshot
        return snapshot
    }

    private func inspectSingle(_ target: LocalServiceTarget, now: Date) async -> ServiceHealthRecord {
        guard target.enabled else {
            return ServiceHealthRecord(
                service: target.kind,
                state: .disabled,
                endpoint: target.displayEndpoint,
                detail: "当前未启用外部服务",
                recoveryHint: nil,
                checkedAt: now
            )
        }
        guard let url = target.probeURL else {
            return ServiceHealthRecord(
                service: target.kind,
                state: .down,
                endpoint: target.displayEndpoint,
                detail: "服务地址未配置或格式无效",
                recoveryHint: Self.recoveryHint(for: target.kind),
                checkedAt: now
            )
        }
        let result = await probe(target.kind, url)
        let hint = (result.state == .healthy || result.state == .disabled)
            ? nil
            : Self.recoveryHint(for: target.kind)
        return ServiceHealthRecord(
            service: target.kind,
            state: result.state,
            endpoint: target.displayEndpoint,
            detail: result.detail,
            recoveryHint: hint,
            checkedAt: now,
            latencyMs: result.latencyMs
        )
    }

    public static func recoveryHint(for kind: LocalServiceKind) -> String {
        switch kind {
        case .llm:
            return "请检查本机 llama-server 是否运行在 127.0.0.1，或使用 Scripts/install-local-services.sh status 排查。"
        case .asr:
            return "请检查本机 whisper-server 状态，或在设置中临时切回 Apple 设备端听写。"
        case .tts:
            return "请检查本机 Kokoro-FastAPI 状态，或在设置中临时切回 Apple 系统语音。"
        case .hubApp:
            return "请确认 HomeJarvis.app 已安装并运行。"
        }
    }

    /// Lightweight read-only HTTP probe strictly restricted to loopback/LAN hosts (never reaches public internet).
    public static func defaultHTTPProbe(kind: LocalServiceKind, url: URL) async -> ServiceProbeResult {
        guard let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
                || host.hasPrefix("192.168.") || host.hasPrefix("10.")
                || (16...31).contains(where: { host.hasPrefix("172.\($0).") }) else {
            return ServiceProbeResult(state: .disabled, detail: "非本机/局域网地址，已跳过本地探活")
        }

        let start = ContinuousClock.now
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 2.5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await session.data(for: request)
            let elapsed = start.duration(to: .now).components
            let ms = Int(max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            guard let http = response as? HTTPURLResponse else {
                return ServiceProbeResult(state: .degraded, detail: "收到非 HTTP 响应", latencyMs: ms)
            }
            if (200..<400).contains(http.statusCode) {
                return ServiceProbeResult(state: .healthy, detail: "在线（HTTP \(http.statusCode)，\(ms) ms）", latencyMs: ms)
            }
            if http.statusCode == 404 || http.statusCode == 405 {
                // Server is reachable and listening on loopback even if /health is not mounted on that path.
                return ServiceProbeResult(state: .healthy, detail: "端口已响应（HTTP \(http.statusCode)，\(ms) ms）", latencyMs: ms)
            }
            return ServiceProbeResult(state: .degraded, detail: "服务响应异常（HTTP \(http.statusCode)）", latencyMs: ms)
        } catch {
            return ServiceProbeResult(state: .down, detail: "无法连接：\(error.localizedDescription)")
        }
    }

    /// Derives a safe probe URL from an OpenAI-compatible base URL (e.g. `http://127.0.0.1:11434/v1` -> `.../v1/models`).
    public static func probeURL(fromBaseURL base: URL, kind: LocalServiceKind) -> URL {
        switch kind {
        case .llm, .tts:
            return base.appendingPathComponent("models")
        case .asr:
            var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
            comps?.path = "/health"
            return comps?.url ?? base
        case .hubApp:
            return base
        }
    }
}
