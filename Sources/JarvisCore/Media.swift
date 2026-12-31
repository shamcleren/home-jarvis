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

    public static func perform(_ call: ToolCall, target: NSRunningApplication?) async throws -> String {
        guard call.valid, call.action.media else { throw Problem.message("无效的媒体操作") }
        guard AXIsProcessTrusted() else { throw Problem.message("请在控制台授权辅助功能，以便发送媒体键") }
        if call.action == .seek { return try await seek(call.value, target:target) }
        // QQLive's standalone player does not consistently subscribe to macOS media keys.
        // Space is scoped to that process and only used with the playback window itself focused.
        if call.action == .play || call.action == .pause,
           let front = NSWorkspace.shared.frontmostApplication {
            let app = front.processIdentifier == getpid() ? target : front
            if let app, app.bundleIdentifier == "com.tencent.tenvideo" {
                try await Desktop.activate(app)
                if videoFocused(app) {
                    try key(49,in:app)
                    return "已向腾讯视频播放窗口发送播放 / 暂停快捷键"
                }
            }
        }
        let pair = try [true,false].map { pressed -> CGEvent in
            guard let key = try event(call.action,down:pressed).cgEvent else { throw Problem.message("无法创建媒体键") }
            return key
        }
        for event in pair { event.post(tap:.cghidEventTap) }
        let name = call.action == .nextTrack ? "下一曲" : call.action == .previousTrack ? "上一曲" : "播放 / 暂停"
        return "已发送全局媒体键 · " + name + "，由当前播放器响应"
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
        // A visible player name alone cannot distinguish its library, settings or an audio file.
        guard ["com.apple.QuickTimePlayerX","com.colliderli.iina","org.videolan.vlc","com.firecore.infuse","com.firecore.infuse-mac"].contains(bundle),
              let window = focusedWindow(app) else { return false }
        var raw:CFTypeRef?
        guard AXUIElementCopyAttributeValue(window,kAXDocumentAttribute as CFString,&raw) == .success,
              let document = raw as? String, let url = URL(string:document), url.isFileURL else { return false }
        return ["mp4","m4v","mov","mkv","avi","webm","mpg","mpeg","m2ts"].contains(url.pathExtension.lowercased())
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
        ["com.tencent.tenvideo","com.apple.QuickTimePlayerX","com.colliderli.iina","org.videolan.vlc",
         "com.firecore.infuse","com.firecore.infuse-mac","com.apple.TV","com.apple.Music",
         "com.tencent.QQMusicMac","com.netease.163music","com.apple.Safari","com.google.Chrome",
         "org.mozilla.firefox","com.microsoft.edgemac"].contains(id)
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
