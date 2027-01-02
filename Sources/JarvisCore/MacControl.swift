import AppKit
import Darwin
import Foundation

/// Truly high-risk or irreversible Mac operations that ALWAYS require explicit user confirmation
/// (even in `autonomous` mode) and are completely blocked in compatible/local mode.
public enum MacDangerousOperation: String, CaseIterable, Codable, Sendable {
    case shutdown
    case restart
    case sleep
    case forceQuit = "force_quit"
    case deleteFile = "delete_file"
    case desktopWrite = "desktop_write"

    public var label: String {
        switch self {
        case .shutdown: "关机"
        case .restart: "重启"
        case .sleep: "进入睡眠"
        case .forceQuit: "强制退出进程"
        case .deleteFile: "删除文件"
        case .desktopWrite: "执行桌面写入操作"
        }
    }

    public func confirmationPrompt(target: String? = nil) -> String {
        let cleanTarget = target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch self {
        case .shutdown:
            return "这会把 Mac mini 关机，确认执行吗？"
        case .restart:
            return "这会重启 Mac mini，确认执行吗？"
        case .sleep:
            return "这会让 Mac mini 进入睡眠，确认执行吗？"
        case .forceQuit:
            return cleanTarget.isEmpty
                ? "这会强制退出关键进程，未保存的内容可能丢失，确认执行吗？"
                : "这会强制退出「\(cleanTarget)」，未保存的内容可能丢失，确认执行吗？"
        case .deleteFile:
            return cleanTarget.isEmpty
                ? "这会删除文件且可能无法恢复，确认执行吗？"
                : "这会删除「\(cleanTarget)」且可能无法恢复，确认执行吗？"
        case .desktopWrite:
            return cleanTarget.isEmpty
                ? "这会在电脑桌面执行写入点击，确认执行吗？"
                : "这会在电脑桌面执行「\(cleanTarget)」，确认执行吗？"
        }
    }
}

/// Whitelisted everyday Mac application entry resolved by safe alias matching (never shell execution).
public struct MacWhitelistedApp: Equatable, Sendable {
    public let canonicalName: String
    public let bundleIdentifier: String
    public let aliases: [String]

    public init(canonicalName: String, bundleIdentifier: String, aliases: [String]) {
        self.canonicalName = canonicalName
        self.bundleIdentifier = bundleIdentifier
        self.aliases = aliases
    }
}

/// Safe catalog for opening/switching everyday Mac apps without ever invoking a shell.
public enum MacAppCatalog {
    /// Allowed everyday apps for low-risk `mac_control(open_app)` calls.
    public static let whitelist: [MacWhitelistedApp] = [
        MacWhitelistedApp(
            canonicalName: "Infuse",
            bundleIdentifier: "com.firecore.infuse",
            aliases: ["infuse", "infuse播放器"]
        ),
        MacWhitelistedApp(
            canonicalName: "IINA",
            bundleIdentifier: "com.colliderli.iina",
            aliases: ["iina", "iina播放器"]
        ),
        MacWhitelistedApp(
            canonicalName: "VLC",
            bundleIdentifier: "org.videolan.vlc",
            aliases: ["vlc", "vlc播放器"]
        ),
        MacWhitelistedApp(
            canonicalName: "QuickTime Player",
            bundleIdentifier: "com.apple.QuickTimePlayerX",
            aliases: ["quicktime", "quicktimeplayer", "qt", "quicktime播放器"]
        ),
        MacWhitelistedApp(
            canonicalName: "腾讯视频",
            bundleIdentifier: "com.tencent.tenvideo",
            aliases: ["腾讯视频", "qqlive", "tenvideo"]
        ),
        MacWhitelistedApp(
            canonicalName: "优酷",
            bundleIdentifier: "com.youku.mac",
            aliases: ["优酷", "优酷视频", "youku"]
        ),
        MacWhitelistedApp(
            canonicalName: "爱奇艺",
            bundleIdentifier: "com.iqiyi.player",
            aliases: ["爱奇艺", "iqiyi"]
        ),
        MacWhitelistedApp(
            canonicalName: "哔哩哔哩",
            bundleIdentifier: "tv.danmaku.bili",
            aliases: ["哔哩哔哩", "b站", "bilibili"]
        ),
        MacWhitelistedApp(
            canonicalName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            aliases: ["safari", "safari浏览器", "浏览器"]
        ),
        MacWhitelistedApp(
            canonicalName: "Chrome",
            bundleIdentifier: "com.google.Chrome",
            aliases: ["chrome", "googlechrome", "谷歌浏览器", "谷歌"]
        ),
        MacWhitelistedApp(
            canonicalName: "音乐",
            bundleIdentifier: "com.apple.Music",
            aliases: ["音乐", "music", "applemusic", "苹果音乐"]
        ),
        MacWhitelistedApp(
            canonicalName: "电视",
            bundleIdentifier: "com.apple.TV",
            aliases: ["电视", "tv", "appletv", "苹果电视"]
        ),
        MacWhitelistedApp(
            canonicalName: "访达",
            bundleIdentifier: "com.apple.finder",
            aliases: ["访达", "finder", "文件管理", "文件管理器"]
        ),
        MacWhitelistedApp(
            canonicalName: "系统设置",
            bundleIdentifier: "com.apple.systempreferences",
            aliases: ["系统设置", "偏好设置", "系统偏好设置", "设置", "systemsettings", "systempreferences"]
        ),
        MacWhitelistedApp(
            canonicalName: "计算器",
            bundleIdentifier: "com.apple.calculator",
            aliases: ["计算器", "计算机", "calculator"]
        ),
        MacWhitelistedApp(
            canonicalName: "备忘录",
            bundleIdentifier: "com.apple.Notes",
            aliases: ["备忘录", "notes"]
        ),
        MacWhitelistedApp(
            canonicalName: "日历",
            bundleIdentifier: "com.apple.iCal",
            aliases: ["日历", "calendar"]
        ),
        MacWhitelistedApp(
            canonicalName: "提醒事项",
            bundleIdentifier: "com.apple.reminders",
            aliases: ["提醒事项", "reminders"]
        ),
        MacWhitelistedApp(
            canonicalName: "照片",
            bundleIdentifier: "com.apple.Photos",
            aliases: ["照片", "相册", "photos"]
        ),
        MacWhitelistedApp(
            canonicalName: "预览",
            bundleIdentifier: "com.apple.Preview",
            aliases: ["预览", "preview"]
        ),
        MacWhitelistedApp(
            canonicalName: "文本编辑",
            bundleIdentifier: "com.apple.TextEdit",
            aliases: ["文本编辑", "文本编辑器", "textedit"]
        ),
        MacWhitelistedApp(
            canonicalName: "邮件",
            bundleIdentifier: "com.apple.mail",
            aliases: ["邮件", "mail"]
        ),
        MacWhitelistedApp(
            canonicalName: "快捷指令",
            bundleIdentifier: "com.apple.shortcuts",
            aliases: ["快捷指令", "shortcuts"]
        ),
        MacWhitelistedApp(
            canonicalName: "时钟",
            bundleIdentifier: "com.apple.clock",
            aliases: ["时钟", "clock"]
        ),
        MacWhitelistedApp(
            canonicalName: "地图",
            bundleIdentifier: "com.apple.Maps",
            aliases: ["地图", "maps"]
        )
    ]

    /// Characters that are NEVER permitted in an application name (shell injection / path traversal defense).
    private static let forbiddenCharacters = CharacterSet(charactersIn: ";|&$`()<>\\\"'/\n\r\t{}[]*?~!")

    /// Sensitive system/admin apps that must never be launched by `mac_control(open_app)`.
    private static let deniedAppTokens = [
        "terminal", "终端", "iterm", "scripteditor", "脚本编辑器",
        "keychain", "钥匙串", "diskutility", "磁盘工具",
        "activitymonitor", "活动监视器", "sudo", "bash", "zsh", "sh"
    ]

    public static func isSafeAppNameInput(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        if trimmed.contains("..") || trimmed.hasPrefix("-") { return false }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return false
        }
        if trimmed.unicodeScalars.contains(where: { forbiddenCharacters.contains($0) }) {
            return false
        }
        return true
    }

    /// Validates input against injection characters and resolves to a whitelisted everyday Mac app.
    public static func resolve(_ raw: String) throws -> MacWhitelistedApp {
        guard isSafeAppNameInput(raw) else {
            throw Problem.message("这个应用名称格式不合法，我先没打开。")
        }
        let compact = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
            .lowercased()
            .filter { !$0.isWhitespace }
        guard !compact.isEmpty else {
            throw Problem.message("请告诉我你要打开哪个应用。")
        }
        if deniedAppTokens.contains(where: { compact == $0 || compact.contains($0) }) {
            throw Problem.message("出于安全考虑，我不能直接打开这类系统管理或终端应用。")
        }
        for app in whitelist {
            let canonicalKey = app.canonicalName.lowercased().filter { !$0.isWhitespace }
            if compact == canonicalKey || app.aliases.contains(compact) {
                return app
            }
        }
        throw Problem.message("暂时不支持直接打开「\(raw.trimmingCharacters(in: .whitespacesAndNewlines))」，目前支持常用观影和系统应用。")
    }

    public static var supportedNamesSummary: String {
        whitelist.prefix(11).map(\.canonicalName).joined(separator: "、")
    }
}

/// Read-only health snapshot of the Mac mini hub and configured local/home services.
public struct MacSystemSnapshot: Equatable, Sendable {
    public let hostLabel: String
    public let diskAvailableGB: Double
    public let diskTotalGB: Double
    public let memoryUsedGB: Double
    public let memoryTotalGB: Double
    public let frontmostApp: String?
    public let llmServiceOnline: Bool?
    public let speechServicesOnline: Bool?
    public let homeAssistantConnected: Bool?

    public init(
        hostLabel: String = "Mac mini",
        diskAvailableGB: Double,
        diskTotalGB: Double,
        memoryUsedGB: Double,
        memoryTotalGB: Double,
        frontmostApp: String? = nil,
        llmServiceOnline: Bool? = nil,
        speechServicesOnline: Bool? = nil,
        homeAssistantConnected: Bool? = nil
    ) {
        self.hostLabel = hostLabel
        self.diskAvailableGB = diskAvailableGB
        self.diskTotalGB = diskTotalGB
        self.memoryUsedGB = memoryUsedGB
        self.memoryTotalGB = memoryTotalGB
        self.frontmostApp = frontmostApp
        self.llmServiceOnline = llmServiceOnline
        self.speechServicesOnline = speechServicesOnline
        self.homeAssistantConnected = homeAssistantConnected
    }

    /// Concise, natural Mandarin spoken summary (no engineering jargon).
    public func spokenSummary() -> String {
        let diskText = formatGB(diskAvailableGB)
        let memFree = max(0, memoryTotalGB - memoryUsedGB)
        let memText = formatGB(memFree)

        var serviceNotes = [String]()
        if let llm = llmServiceOnline, let speech = speechServicesOnline {
            if llm && speech {
                serviceNotes.append("本地模型和语音服务都在线")
            } else if !llm && !speech {
                serviceNotes.append("本地模型和语音服务暂时离线")
            } else if !llm {
                serviceNotes.append("本地模型暂时离线，语音服务在线")
            } else {
                serviceNotes.append("本地模型在线，语音服务暂时离线")
            }
        } else if let llm = llmServiceOnline {
            serviceNotes.append(llm ? "本地模型在线" : "本地模型暂时离线")
        } else if let speech = speechServicesOnline {
            serviceNotes.append(speech ? "本地语音服务在线" : "本地语音服务暂时离线")
        }

        if let ha = homeAssistantConnected {
            serviceNotes.append(ha ? "智能家居已连上" : "智能家居还没连上")
        }

        let healthy = (llmServiceOnline ?? true) && (speechServicesOnline ?? true) && (homeAssistantConnected ?? true)
        let lead = healthy ? "\(hostLabel) 运行正常" : "\(hostLabel) 有项服务需要留意"

        var clauses = [lead, "磁盘还剩 \(diskText)，可用内存约 \(memText)"]
        if let app = frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            clauses.append("当前前台是\(app)")
        }
        if !serviceNotes.isEmpty {
            clauses.append(serviceNotes.joined(separator: "，"))
        }
        return clauses.joined(separator: "，") + "。"
    }

    private func formatGB(_ value: Double) -> String {
        let clamped = max(0, value)
        if clamped >= 10 {
            return "\(Int(clamped.rounded())) GB"
        }
        return String(format: "%.1f GB", clamped)
    }
}

/// Service health inputs supplied by Controller when querying Mac status.
public struct MacServiceHealthInput: Equatable, Sendable {
    public let llmConfiguredOnline: Bool?
    public let speechConfiguredOnline: Bool?
    public let homeAssistantConnected: Bool?

    public init(
        llmConfiguredOnline: Bool? = nil,
        speechConfiguredOnline: Bool? = nil,
        homeAssistantConnected: Bool? = nil
    ) {
        self.llmConfiguredOnline = llmConfiguredOnline
        self.speechConfiguredOnline = speechConfiguredOnline
        self.homeAssistantConnected = homeAssistantConnected
    }
}

/// Injectable, safe Mac control service for read-only system status and whitelisted app launching.
@MainActor
public final class MacControlService {
    public typealias StatusProvider = @MainActor (MacServiceHealthInput) async -> MacSystemSnapshot
    public typealias AppOpener = @MainActor (MacWhitelistedApp) async throws -> String

    private let statusProvider: StatusProvider
    private let appOpener: AppOpener

    public init(
        statusProvider: StatusProvider? = nil,
        appOpener: AppOpener? = nil
    ) {
        self.statusProvider = statusProvider ?? Self.defaultStatusProvider
        self.appOpener = appOpener ?? Self.defaultAppOpener
    }

    public func querySystemStatus(services: MacServiceHealthInput = .init()) async -> MacSystemSnapshot {
        await statusProvider(services)
    }

    public func openWhitelistedApp(_ rawName: String) async throws -> String {
        let app = try MacAppCatalog.resolve(rawName)
        return try await appOpener(app)
    }

    // MARK: - Default Safe Native Implementations (Zero Shell Execution)

    public static func defaultStatusProvider(_ services: MacServiceHealthInput) async -> MacSystemSnapshot {
        let (diskAvail, diskTotal) = readDiskSpaceGB()
        let (memUsed, memTotal) = readMemoryGB()
        let front = NSWorkspace.shared.frontmostApplication?.localizedName
        return MacSystemSnapshot(
            hostLabel: "Mac mini",
            diskAvailableGB: diskAvail,
            diskTotalGB: diskTotal,
            memoryUsedGB: memUsed,
            memoryTotalGB: memTotal,
            frontmostApp: front,
            llmServiceOnline: services.llmConfiguredOnline,
            speechServicesOnline: services.speechConfiguredOnline,
            homeAssistantConnected: services.homeAssistantConnected
        )
    }

    public static func defaultAppOpener(_ app: MacWhitelistedApp) async throws -> String {
        let workspace = NSWorkspace.shared
        let appURL: URL?
        if let byBundle = workspace.urlForApplication(withBundleIdentifier: app.bundleIdentifier) {
            appURL = byBundle
        } else {
            appURL = try? Desktop.find(app.canonicalName)
        }
        guard let url = appURL else {
            throw Problem.message("这台电脑上还没安装「\(app.canonicalName)」。")
        }
        try JarvisStorage.requireLiveGUISideEffects("MacControlService.openApplication(\(app.canonicalName))")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let running = try await workspace.openApplication(at: url, configuration: config)
        let display = running.localizedName ?? app.canonicalName
        return "已打开\(display)。"
    }

    private static func readDiskSpaceGB() -> (available: Double, total: Double) {
        let rootURL = URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey
        ]
        guard let values = try? rootURL.resourceValues(forKeys: keys) else {
            return (0, 0)
        }
        let bytesPerGB = 1_000_000_000.0
        let availableBytes: Int64
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            availableBytes = important
        } else {
            availableBytes = Int64(values.volumeAvailableCapacity ?? 0)
        }
        let totalBytes = Int64(values.volumeTotalCapacity ?? 0)
        return (Double(availableBytes) / bytesPerGB, Double(totalBytes) / bytesPerGB)
    }

    private static func readMemoryGB() -> (used: Double, total: Double) {
        let bytesPerGB = 1_073_741_824.0
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return (0, totalBytes / bytesPerGB)
        }
        let active = Double(stats.active_count)
        let wired = Double(stats.wire_count)
        let compressed = Double(stats.compressor_page_count)
        let usedBytes = (active + wired + compressed) * Double(pageSize)
        return (min(usedBytes, totalBytes) / bytesPerGB, totalBytes / bytesPerGB)
    }
}
