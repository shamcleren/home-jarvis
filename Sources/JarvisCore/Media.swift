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
    public static func checkTencentPlayback(_ app: NSRunningApplication) async throws -> String {
        for _ in 0..<5 {
            try await Task.sleep(for:.milliseconds(350))
            if app.isActive && videoFocused(app) { break }
        }
        let unknown = "已点击播放入口，还没能确认视频是否在播放。"
        guard app.isActive, videoFocused(app),
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], 0) as? [[String:Any]],
              let id = windows.first(where:{ ($0[kCGWindowLayer as String] as? Int) == 0 &&
                  ($0[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier })?[kCGWindowNumber as String] as? CGWindowID,
              let first = try? await Desktop.capture(app,id:id) else { return unknown }
        func videoRegion(_ image:CGImage) -> CGImage? {
            let rect = CGRect(x:0,y:0,width:image.width,height:image.height)
            return image.cropping(to:rect.insetBy(dx:rect.width * 0.15,dy:rect.height * 0.2))
        }
        guard var previous = videoRegion(first.image) else { return unknown }
        var changed = 0
        for interval in [300,320,460,700,900] {
            try await Task.sleep(for:.milliseconds(interval))
            guard app.isActive, videoFocused(app),
                  let frame = try? await Desktop.capture(app,id:id),
                  let current = videoRegion(frame.image),
                  let delta = Desktop.frameChange(previous,current) else { return unknown }
            previous = current
            if delta > 1.25 { changed += 1 }
            if changed >= 2 { return "腾讯视频播放窗口已打开，画面正在变化。" }
        }
        return "腾讯视频播放窗口已打开，暂未检测到连续画面变化。"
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
