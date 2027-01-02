import AppKit
import IOKit

public enum Problem: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let reason): return reason }
    }
}

extension Command {
    public var call: ToolCall {
        switch self {
        case .resume: .init(.play)
        case .pause: .init(.pause)
        case .previous: .init(.previousTrack)
        case .next: .init(.nextTrack)
        case .seek(let seconds): .init(.seek,value:seconds)
        }
    }
}

/// macOS routes the transport keys to the current Now Playing session.
/// The play key is a toggle. Posting an event does not acknowledge a state change.
@MainActor public enum Media {
    public typealias Handler = @MainActor (ToolCall, NSRunningApplication?) async throws -> String

    static func event(_ tool: Tool, down: Bool) throws -> NSEvent {
        let code: Int
        switch tool {
        case .play,.pause: code = Int(NX_KEYTYPE_PLAY)
        case .nextTrack: code = Int(NX_KEYTYPE_NEXT)
        case .previousTrack: code = Int(NX_KEYTYPE_PREVIOUS)
        default: throw Problem.message("不支持的媒体键")
        }
        let flags = down ? 0xa00 : 0xb00
        guard let event = NSEvent.otherEvent(with:.systemDefined, location:.zero,
            modifierFlags:.init(rawValue:UInt(flags)), timestamp:ProcessInfo.processInfo.systemUptime,
            windowNumber:0, context:nil, subtype:Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
            data1:(code << 16) | flags, data2:-1) else { throw Problem.message("无法创建媒体键") }
        return event
    }

    /// Normalized metadata for an active/running macOS app used by deterministic player selection (100% unit-testable).
    public struct RunningAppInfo: Equatable, Sendable {
        public let bundleID: String
        public let localizedName: String
        public let isActive: Bool
        public let isHidden: Bool
        public let isTerminated: Bool

        public init(
            bundleID: String,
            localizedName: String,
            isActive: Bool = false,
            isHidden: Bool = false,
            isTerminated: Bool = false
        ) {
            self.bundleID = bundleID
            self.localizedName = localizedName
            self.isActive = isActive
            self.isHidden = isHidden
            self.isTerminated = isTerminated
        }
    }

    public static let dedicatedVideoBundles: Set<String> = [
        "com.youku.mac", "com.youku.Youku", "com.alibaba.youku",
        "com.iqiyi.player", "com.qiyi.video",
        "com.tencent.tenvideo",
        "tv.danmaku.bili", "com.bilibili.bilibili",
        "com.colliderli.iina",
        "org.videolan.vlc",
        "com.firecore.infuse", "com.firecore.infuse-mac",
        "com.apple.TV"
    ]

    public static let browserPlayerBundles: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "com.microsoft.edgemac"
    ]

    public static let quickTimeBundleID = "com.apple.QuickTimePlayerX"

    public static func isDedicatedVideoPlayer(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        if dedicatedVideoBundles.contains(where: { $0.lowercased() == lower }) { return true }
        return lower.contains("youku") || lower.contains("iqiyi") || lower.contains("tenvideo") || lower.contains("bilibili")
    }

    public static func isRecognizedVideoOrBrowser(_ bundleID: String) -> Bool {
        isDedicatedVideoPlayer(bundleID)
            || browserPlayerBundles.contains(bundleID)
            || bundleID == quickTimeBundleID
    }

    /// Matches a running app against a user/agent-supplied preferred name (supporting Chinese/English aliases & bundle IDs,
    /// e.g. `"优酷"` <-> `"Youku"` / `"com.youku.mac"`, `"哔哩哔哩"` <-> `"bilibili"` / `"tv.danmaku.bili"`).
    public static func matchesAppName(_ app: RunningAppInfo, preferredName: String) -> Bool {
        let clean = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let key = clean.lowercased().filter { !$0.isWhitespace }
        let appName = app.localizedName.lowercased().filter { !$0.isWhitespace }
        let appBundle = app.bundleID.lowercased()

        if !appName.isEmpty && (appName == key || appName.contains(key) || key.contains(appName)) {
            return true
        }
        if !appBundle.isEmpty && appBundle.contains(key) {
            return true
        }
        if let resolved = try? MacAppCatalog.resolve(clean) {
            if appBundle == resolved.bundleIdentifier.lowercased() {
                return true
            }
            let canonicalKey = resolved.canonicalName.lowercased().filter { !$0.isWhitespace }
            if !appName.isEmpty && (appName == canonicalKey || appName.contains(canonicalKey)) {
                return true
            }
            for alias in resolved.aliases where !alias.isEmpty {
                if appBundle.contains(alias) || appName.contains(alias) {
                    return true
                }
            }
        }
        let familyTokens: [[String]] = [
            ["优酷", "优酷视频", "youku", "com.youku.mac", "com.youku.youku", "com.alibaba.youku"],
            ["腾讯视频", "qqlive", "tenvideo", "com.tencent.tenvideo"],
            ["爱奇艺", "iqiyi", "com.iqiyi.player", "com.qiyi.video"],
            ["哔哩哔哩", "b站", "bilibili", "tv.danmaku.bili", "com.bilibili.bilibili"],
            ["iina", "com.colliderli.iina"],
            ["infuse", "com.firecore.infuse", "com.firecore.infuse-mac"],
            ["vlc", "org.videolan.vlc"],
            ["safari", "com.apple.safari"],
            ["chrome", "谷歌浏览器", "com.google.chrome"]
        ]
        for group in familyTokens where group.contains(where: { key.contains($0) || $0.contains(key) }) {
            if group.contains(where: { appBundle.contains($0) || (!appName.isEmpty && appName.contains($0)) }) {
                return true
            }
        }
        return false
    }

    /// Deterministically selects the right video player for targeted pause/play/fullscreen:
    /// 1) Strictly prioritize the current REAL foreground active video/browser window;
    /// 2) Next, the most recently controlled/played video app (`recentAppName` or `recentTarget`) if still running;
    /// 3) Only when unambiguous (exactly ONE visible dedicated video player running), fall back to that player —
    ///    NEVER blindly fire Space into a background Tencent Video when multiple video apps exist or another app was used!
    /// 4) Never silently pick an inactive/background QuickTime Player!
    public static func selectTargetVideoPlayer(
        frontmost: RunningAppInfo?,
        recentTarget: RunningAppInfo?,
        recentAppName: String? = nil,
        runningApps: [RunningAppInfo]
    ) -> RunningAppInfo? {
        if let frontmost, !frontmost.isTerminated, isRecognizedVideoOrBrowser(frontmost.bundleID) {
            return frontmost
        }
        if let recentAppName, !recentAppName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let matchedRecent = runningApps.first(where: {
                !$0.isTerminated
                    && isRecognizedVideoOrBrowser($0.bundleID)
                    && ($0.bundleID != quickTimeBundleID || !$0.isHidden)
                    && matchesAppName($0, preferredName: recentAppName)
            }) {
                return matchedRecent
            }
        }
        if let recentTarget, !recentTarget.isTerminated, isRecognizedVideoOrBrowser(recentTarget.bundleID) {
            if recentTarget.bundleID != quickTimeBundleID || !recentTarget.isHidden {
                return recentTarget
            }
        }
        let visibleDedicated = runningApps.filter {
            !$0.isTerminated && !$0.isHidden && isDedicatedVideoPlayer($0.bundleID)
        }
        if visibleDedicated.count == 1 {
            return visibleDedicated[0]
        }
        if visibleDedicated.isEmpty {
            let visibleBrowsers = runningApps.filter {
                !$0.isTerminated && !$0.isHidden && browserPlayerBundles.contains($0.bundleID)
            }
            if visibleBrowsers.count == 1 {
                return visibleBrowsers[0]
            }
        }
        return nil
    }

    public static func perform(_ call: ToolCall, target: NSRunningApplication?) async throws -> String {
        try await perform(call, target: target, exitFullScreenOnPause: false, recentAppName: nil)
    }

    public static func perform(
        _ call: ToolCall,
        target: NSRunningApplication?,
        exitFullScreenOnPause: Bool,
        recentAppName: String? = nil
    ) async throws -> String {
        guard call.valid, call.action.media else { throw Problem.message("无效的媒体操作") }
        try JarvisStorage.requireLiveGUISideEffects("Media.perform(\(call.action.rawValue))")
        guard AXIsProcessTrusted() else { throw Problem.message("请在控制台授权辅助功能，以便发送媒体键") }
        if call.action == .seek { return try await seek(call.value, target: target) }

        if call.action == .play || call.action == .pause {
            let workspace = NSWorkspace.shared
            let ownPID = getpid()
            let frontApp = workspace.frontmostApplication.flatMap { $0.processIdentifier == ownPID ? nil : $0 }
            let runningRegular = workspace.runningApplications.filter {
                $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ownPID
            }

            func toInfo(_ app: NSRunningApplication) -> RunningAppInfo {
                RunningAppInfo(
                    bundleID: app.bundleIdentifier ?? "",
                    localizedName: app.localizedName ?? "",
                    isActive: app.isActive,
                    isHidden: app.isHidden,
                    isTerminated: app.isTerminated
                )
            }

            let chosenInfo = selectTargetVideoPlayer(
                frontmost: frontApp.map(toInfo),
                recentTarget: target.flatMap { $0.isTerminated ? nil : toInfo($0) },
                recentAppName: recentAppName,
                runningApps: runningRegular.map(toInfo)
            )
            if let chosenInfo,
               let chosenApp = runningRegular.first(where: { ($0.bundleIdentifier ?? "") == chosenInfo.bundleID }) ?? target {
                let appName = chosenApp.localizedName ?? chosenInfo.localizedName
                try await Desktop.activate(chosenApp)
                let verb = call.action == .pause ? "暂停" : "播放"
                if triggerAXPlayPauseButton(in: chosenApp, preferPause: call.action == .pause) {
                    var note = "已在「\(appName)」执行\(verb)控制"
                    if exitFullScreenOnPause, call.action == .pause, fullScreen(chosenApp) == true {
                        _ = try? await MacAction.exitFullScreen.perform(target: chosenApp, foreground: chosenApp, automatic: true)
                        note += "并退出全屏"
                    }
                    return note
                }
                if !isTextInputFocused(in: chosenApp) {
                    try key(49, in: chosenApp)
                    var note = "已向「\(appName)」播放窗口发送\(verb)控制（空格键）"
                    if exitFullScreenOnPause, call.action == .pause, fullScreen(chosenApp) == true {
                        _ = try? await MacAction.exitFullScreen.perform(target: chosenApp, foreground: chosenApp, automatic: true)
                        note += "并退出全屏"
                    }
                    return note
                }
                throw Problem.message("「\(appName)」当前焦点在输入框内，未能直接\(verb)，请先切回视频播放画面。")
            }
        }

        let pair = try [true, false].map { pressed -> CGEvent in
            guard let key = try event(call.action, down: pressed).cgEvent else { throw Problem.message("无法创建媒体键") }
            return key
        }
        for event in pair { event.post(tap: .cghidEventTap) }
        let name = call.action == .nextTrack ? "下一曲" : call.action == .previousTrack ? "上一曲" : "播放 / 暂停"
        if call.action == .pause || call.action == .play {
            return "未检测到活跃的视频播放窗口，已尝试发送系统全局媒体键（\(name)），若未生效请确认播放器窗口可见。"
        }
        return "已发送全局媒体键 · " + name + "，由当前播放器响应"
    }

    private static func isTextInputFocused(in app: NSRunningApplication) -> Bool {
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        var role: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(raw as! AXUIElement, kAXRoleAttribute as CFString, &role)
        return ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role as? String ?? "")
    }

    private static func triggerAXPlayPauseButton(in app: NSRunningApplication, preferPause: Bool) -> Bool {
        guard let window = focusedWindow(app) else { return false }
        let targetWords = preferPause
            ? ["暂停", "pause", "停止播放"]
            : ["播放", "继续播放", "play"]
        var queue: [AXUIElement] = [window]
        var idx = 0
        while idx < queue.count && idx < 180 {
            let node = queue[idx]
            idx += 1
            var roleRaw: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRaw)
            let role = roleRaw as? String ?? ""
            if role == "AXButton" || role == "AXMenuItem" {
                var titleRaw: CFTypeRef?
                var descRaw: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &titleRaw)
                _ = AXUIElementCopyAttributeValue(node, kAXDescriptionAttribute as CFString, &descRaw)
                let combined = ((titleRaw as? String ?? "") + " " + (descRaw as? String ?? "")).lowercased()
                if targetWords.contains(where: { combined.contains($0) }) {
                    if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            var childrenRaw: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRaw) == .success,
               let children = childrenRaw as? [AXUIElement] {
                let remaining = 180 - queue.count
                if remaining > 0 { queue.append(contentsOf: children.prefix(remaining)) }
            }
        }
        return false
    }

    /// Verify the focused player, not an animated poster on the search page.
    /// Samples stay in memory. Motion cannot establish which episode is playing.
    public struct Playback {
        public let message:String
        public let movingWindow:CGWindowID?
        init(_ message:String, id:CGWindowID? = nil) { self.message = message; movingWindow = id }
    }

    public static func shouldExpand(_ raw:String,enabled:Bool) -> Bool {
        let text = raw.filter { !$0.isWhitespace && !$0.isPunctuation }
        if ["别全屏","不全屏","不要全屏","不用全屏","不需要全屏","无需全屏","退出全屏","取消全屏",
            "不要自动全屏","别自动全屏","窗口播放","窗口模式","窗口看","小窗","画中画","半屏","非全屏"].contains(where:text.contains) { return false }
        if text.range(of:"(别|不要|不用|无需|不想|不必|不需要|不希望).{0,6}全屏",options:.regularExpression) != nil { return false }
        return enabled || text.contains("全屏")
    }

    public static func isMovieWindow(_ app:NSRunningApplication) -> Bool {
        guard app.isActive, AXIsProcessTrusted(), let bundle = app.bundleIdentifier else { return false }
        if bundle == "com.tencent.tenvideo" { return videoFocused(app) }
        if isDedicatedVideoPlayer(bundle) {
            return focusedWindow(app) != nil
        }
        if browserPlayerBundles.contains(bundle) {
            return focusedWindow(app) != nil
        }
        // A visible player name alone cannot distinguish its library, settings or an audio file.
        guard bundle == quickTimeBundleID,
              let window = focusedWindow(app) else { return false }
        var raw:CFTypeRef?
        guard AXUIElementCopyAttributeValue(window,kAXDocumentAttribute as CFString,&raw) == .success,
              let document = raw as? String, let url = URL(string:document), url.isFileURL else { return false }
        return ["mp4","m4v","mov","mkv","avi","webm","mpg","mpeg","m2ts"].contains(url.pathExtension.lowercased())
    }

    /// Expands the active or preferred video player window into fullscreen without ever switching to an unrelated app.
    public static func expandActiveVideoPlayer(
        preferredAppName: String? = nil,
        fallbackTarget: NSRunningApplication? = nil
    ) async throws -> String? {
        try Task.checkCancellation()
        try JarvisStorage.requireLiveGUISideEffects("Media.expandActiveVideoPlayer")
        guard AXIsProcessTrusted() else { return nil }
        let workspace = NSWorkspace.shared
        let ownPID = getpid()
        let running = workspace.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ownPID
        }
        let targetApp: NSRunningApplication?
        if let preferred = preferredAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            targetApp = running.first(where: { app in
                let info = RunningAppInfo(
                    bundleID: app.bundleIdentifier ?? "",
                    localizedName: app.localizedName ?? "",
                    isActive: app.isActive,
                    isHidden: app.isHidden,
                    isTerminated: app.isTerminated
                )
                return matchesAppName(info, preferredName: preferred)
            }) ?? workspace.frontmostApplication.flatMap { $0.processIdentifier == ownPID ? nil : $0 }
        } else {
            let front = workspace.frontmostApplication.flatMap { $0.processIdentifier == ownPID ? nil : $0 }
            if let front, isRecognizedVideoOrBrowser(front.bundleIdentifier ?? "") {
                targetApp = front
            } else if let fallbackTarget, !fallbackTarget.isTerminated, isRecognizedVideoOrBrowser(fallbackTarget.bundleIdentifier ?? "") {
                targetApp = fallbackTarget
            } else {
                targetApp = nil
            }
        }
        guard let app = targetApp, isRecognizedVideoOrBrowser(app.bundleIdentifier ?? "") else {
            return nil
        }
        try await Desktop.activate(app)
        if fullScreen(app) == true {
            return "已在全屏播放"
        }
        let (msg, _) = try await MacAction.fullScreen.perform(target: app, foreground: app, automatic: true)
        return msg
    }

    private static func focusedWindow(_ app:NSRunningApplication) -> AXUIElement? {
        var raw:CFTypeRef?
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementCopyAttributeValue(owner,kAXFocusedWindowAttribute as CFString,&raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    public static func fullScreen(_ app:NSRunningApplication) -> Bool? {
        guard let window = focusedWindow(app) else { return nil }
        var raw:CFTypeRef?
        _ = AXUIElementCopyAttributeValue(window,"AXFullScreen" as CFString,&raw)
        return raw as? Bool
    }

    public static func checkPlayback(_ app: NSRunningApplication, watch:WindowWatch? = nil) async throws -> Playback {
        let name = app.localizedName ?? "视频"
        for _ in 0..<14 {
            if isMovieWindow(app) { break }
            try await Task.sleep(for:.milliseconds(150))
        }
        let unknown = Playback("已发出播放操作，暂时无法确认播放窗口。")
        guard isMovieWindow(app), let id = Desktop.frontWindow(app) else { return unknown }
        func sample() async throws -> Desktop.Frame? {
            try Task.checkCancellation()
            guard isMovieWindow(app), Desktop.frontWindow(app) == id else { return nil }
            if let frame = watch?.recent(app,maxAge:.milliseconds(175)) { return frame }
            return try? await Desktop.capture(app,id:id)
        }
        guard let first = try await sample() else { return unknown }
        func videoRegion(_ image:CGImage) -> CGImage? {
            let rect = CGRect(x:0,y:0,width:image.width,height:image.height)
            return image.cropping(to:rect.insetBy(dx:rect.width * 0.15,dy:rect.height * 0.2))
        }
        guard var previous = videoRegion(first.image) else { return unknown }
        var changed = 0
        for interval in [210,240,320,420,600,900] {
            try await Task.sleep(for:.milliseconds(interval))
            guard let frame = try await sample(),
                  let current = videoRegion(frame.image),
                  let delta = Desktop.frameChange(previous,current) else { return unknown }
            previous = current
            if delta > 1.25 { changed += 1 }
            if changed >= 2 { return Playback(name + "播放窗口已打开，画面正在变化。",id:id) }
        }
        return Playback(name + "播放窗口已打开，暂未检测到连续画面变化。")
    }

    public static func expandMovie(_ app:NSRunningApplication,window:CGWindowID) async throws -> String {
        try Task.checkCancellation()
        guard isMovieWindow(app), Desktop.frontWindow(app) == window, let full = fullScreen(app) else {
            throw Problem.message("播放窗口已切换或无法确认全屏状态")
        }
        if full { return "已在全屏播放窗口" }
        return try await MacAction.fullScreen.perform(target:app,foreground:app,automatic:true).0
    }

    private static func videoFocused(_ app: NSRunningApplication) -> Bool {
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        func element(_ attribute:String) -> AXUIElement? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner,attribute as CFString,&raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return (raw as! AXUIElement)
        }
        func attribute(_ node: AXUIElement,_ name:String) -> String? {
            var raw: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node,name as CFString,&raw)
            return raw as? String
        }
        guard let window = element(kAXFocusedWindowAttribute),
              attribute(window,kAXSubroleAttribute) == "AXStandardWindow" else { return false }
        if let focus = element(kAXFocusedUIElementAttribute),
           let role = attribute(focus,kAXRoleAttribute), role != "AXWindow" && role != "AXImage" {
            return false
        }
        var nodes = [window]
        var cursor = 0
        var images = 0
        while cursor < nodes.count && cursor < 160 {
            let node = nodes[cursor]
            cursor += 1
            let role = attribute(node,kAXRoleAttribute)
            if role == "AXImage" { images += 1 }
            if role == "AXTextField" || role == "AXTextArea" || role == "AXWebArea" { return false }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(node,kAXChildrenAttribute as CFString,&children) == .success,
               let values = children as? [AXUIElement] { nodes += values.prefix(160) }
        }
        return images > 0 && nodes.count <= 160
    }

    private static func key(_ code: CGKeyCode,in app: NSRunningApplication) throws {
        guard app.isActive, let down = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true),
              let up = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:false)
        else { throw Problem.message("无法向目标播放器发送按键") }
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }

    static func player(_ id: String) -> Bool {
        isRecognizedVideoOrBrowser(id) || [
            "com.apple.Music", "com.tencent.QQMusicMac", "com.netease.163music"
        ].contains(id)
    }

    private static func seek(_ seconds: Int, target: NSRunningApplication?) async throws -> String {
        let front = NSWorkspace.shared.frontmostApplication
        guard let app = [target,front].compactMap({ $0 }).first(where: {
            !$0.isTerminated && player($0.bundleIdentifier ?? "")
        }) else { throw Problem.message("请先打开或切换到播放窗口，再快进或后退") }
        try await Desktop.activate(app)
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var focus: CFTypeRef?
        if AXUIElementCopyAttributeValue(element,kAXFocusedUIElementAttribute as CFString,&focus) == .success,
           let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
            var role: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(focus as! AXUIElement,kAXRoleAttribute as CFString,&role)
            if ["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(role as? String ?? "") {
                throw Problem.message("输入框正在编辑，请先选中视频画面")
            }
        }
        try key(seconds > 0 ? 124 : 123,in:app)
        return "已向" + (app.localizedName ?? "播放窗口") + "发送一次" + (seconds > 0 ? "右" : "左") +
            "方向键 · 请求 \(abs(seconds)) 秒，实际步长由播放器决定"
    }
}
