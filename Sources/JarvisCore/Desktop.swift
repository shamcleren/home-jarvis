import AppKit
import ScreenCaptureKit

public enum Intent: Sendable, Equatable {
    case media(Command)
    case open(String)
    case click(String)
    case type(String)
    case enter
    case search(String, play: Bool)
    case orca(String)

    public static func parse(_ raw: String) -> Self? {
        if let command = Command.parse(raw) { return .media(command) }
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.count <= 240, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        switch text {
        case "按回车", "按回车。": return .enter
        default: break
        }
        let verbs: [(String, (String) -> Self)] = [
            ("打开腾讯视频搜索播放", { .search($0, play: true) }),
            ("腾讯视频搜索播放", { .search($0, play: true) }),
            ("打开腾讯视频搜索", { .search($0, play: false) }),
            ("腾讯视频搜索", { .search($0, play: false) }),
            ("打开Orca发送消息", Self.orca), ("Orca发送消息", Self.orca),
            ("打开奥卡发送消息", Self.orca), ("奥卡发送消息", Self.orca),
            ("打开", Self.open), ("点击", Self.click), ("输入", Self.type)
        ]
        for (verb, make) in verbs {
            var suffix = text[...]
            var matches = true
            for character in verb {
                suffix = suffix.drop(while: { $0.isWhitespace })
                guard suffix.first?.lowercased() == character.lowercased() else { matches = false; break }
                suffix = suffix.dropFirst()
            }
            guard matches else { continue }
            let value = suffix.trimmingCharacters(in: .whitespaces)
            let arg = verb == "输入" ? value : value.trimmingCharacters(in: CharacterSet(charactersIn:"。！"))
            guard !arg.isEmpty else { return nil }
            return make(arg)
        }
        return nil
    }
}

@MainActor
public enum Desktop {
    public struct Frame {
        public let window: SCWindow
        public let image: CGImage
        // The movie picker needs large posters, not small desktop text. Keep
        // the original for the independent pixel check immediately before clicking.
        func moviePreview() throws -> Data {
            let longest = max(image.width,image.height)
            guard longest > 960 else { return try jpeg }
            let width = image.width * 960 / longest
            let height = image.height * 960 / longest
            guard let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return try jpeg }
            ctx.interpolationQuality = .high
            ctx.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
            guard let scaled = ctx.makeImage() else { return try jpeg }
            return try Frame(window:window,image:scaled).jpeg
        }

        public var jpeg: Data {
            get throws {
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.84])
                else { throw Problem.message("无法读取窗口图像") }
                return data
            }
        }
    }

    public static func find(_ name: String) throws -> URL {
        let key = name.lowercased().filter { !$0.isWhitespace }
        let aliases = ["计算器":"com.apple.calculator","计算机":"com.apple.calculator","文本编辑":"com.apple.TextEdit",
                       "文本编辑器":"com.apple.TextEdit","预览":"com.apple.Preview","日历":"com.apple.iCal",
                       "浏览器":"com.apple.Safari","谷歌浏览器":"com.google.Chrome","chrome":"com.google.Chrome",
                       "safari浏览器":"com.apple.Safari","音乐":"com.apple.Music","快捷指令":"com.apple.shortcuts",
                       "腾讯视频": "com.tencent.tenvideo", "优酷": "com.youku.mac", "优酷视频": "com.youku.mac", "youku": "com.youku.mac",
                       "爱奇艺": "com.iqiyi.player", "iqiyi": "com.iqiyi.player",
                       "哔哩哔哩": "tv.danmaku.bili", "b站": "tv.danmaku.bili", "bilibili": "tv.danmaku.bili",
                       "infuse": "com.firecore.infuse", "iina": "com.colliderli.iina", "vlc": "org.videolan.vlc",
                       "orca": "com.stablyai.orca",
                       "奥卡": "com.stablyai.orca", "访达": "com.apple.finder",
                       "微信":"com.tencent.xinWeChat","地图":"com.apple.Maps","照片":"com.apple.Photos",
                       "邮件":"com.apple.mail","提醒事项":"com.apple.reminders","时钟":"com.apple.clock",
                       "备忘录": "com.apple.Notes", "系统设置": "com.apple.systempreferences"]
        if let id = aliases[key], let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return url
        }
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        for dir in dirs {
            let files = (try? FileManager.default.contentsOfDirectory(at: URL(filePath: dir),
                            includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            for file in files where file.pathExtension == "app" {
                let names = [file.deletingPathExtension().lastPathComponent, FileManager.default.displayName(atPath: file.path)]
                if names.contains(where: { $0.lowercased().filter { !$0.isWhitespace } == key }) { return file }
            }
        }
        throw Problem.message("找不到这个应用，请使用应用程序目录里的完整名称")
    }

    public static func open(_ name: String) async throws -> NSRunningApplication {
        let url = try find(name)
        try JarvisStorage.requireLiveGUISideEffects("Desktop.open(\(name))")
        let app = try await NSWorkspace.shared.openApplication(at:url,configuration:.init())
        // Launch completion precedes the app's first activation on a cold launch.
        if app.activationPolicy == .regular {
            for _ in 0..<24 where !app.isActive { try await Task.sleep(for:.milliseconds(50)) }
            guard app.isActive else { throw Problem.message("已启动应用，未切到前台，请核对") }
        }
        return app
    }

    static func frontWindow(_ app:NSRunningApplication) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]] else { return nil }
        return frontWindowID(list,pid:app.processIdentifier)
    }

    // Full-screen QQLive puts a separate, often offscreen title strip before
    // the player in z-order. Apply the same size limits as capture().
    static func frontWindowID(_ list:[[String:Any]],pid:pid_t) -> CGWindowID? {
        for entry in list {
            guard entry[kCGWindowLayer as String] as? Int == 0,
                  entry[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let raw = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation:raw),
                  bounds.width > 100, bounds.height > 100,
                  let id = entry[kCGWindowNumber as String] as? CGWindowID else { continue }
            return id
        }
        return nil
    }

    public static func capture(_ app: NSRunningApplication, id: CGWindowID? = nil, front:Bool = false) async throws -> Frame {
        try JarvisStorage.requireLiveGUISideEffects("Desktop.capture")
        let id = id ?? (front ? frontWindow(app) : nil)
        guard !app.isTerminated, app.processIdentifier != getpid() else { throw Problem.message("请先打开目标应用") }
        guard CGPreflightScreenCaptureAccess() else {
            throw Problem.message("请在系统设置中允许家庭助手录制屏幕，然后重启")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.owningApplication?.processID == app.processIdentifier && $0.windowLayer == 0
                && $0.frame.width > 100 && $0.frame.height > 80 && (id == nil || $0.windowID == id)
        }
        guard let window = windows.max(by: { $0.frame.width*$0.frame.height < $1.frame.width*$1.frame.height })
        else { throw Problem.message("没有可见的目标窗口，请先恢复窗口") }
        let config = SCStreamConfiguration()
        let scale = min(1, 1280 / max(window.frame.width, window.frame.height))
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return Frame(window: window, image: image)
    }
}

public enum Step: Equatable, Sendable {
    case click(String), type(String), enter
    public var label: String {
        switch self {
        case .click(let target): "点击「\(target)」"
        case .type(let content): "输入「\(content)」"
        case .enter: "按回车，可能发送消息或提交表单"
        }
    }
}

extension Desktop {
    public struct Proposal {
        public let id = UUID()
        public let expires = ContinuousClock.now + .seconds(45)
        public let frame: Frame
        public let app: NSRunningApplication
        public let point: CGPoint?
        public let step: Step
        public let remaining: [Step]

        public var summary: String { "\(app.localizedName ?? "目标应用") · \(step.label)" }
    }

    public static func propose(_ steps: [Step], in app: NSRunningApplication, cloud: CloudBrain? = nil, watch:WindowWatch? = nil) async throws -> Proposal {
        guard let step = steps.first else { throw Problem.message("缺少动作") }
        let frame: Frame
        if let recent = watch?.recent(app) { frame = recent }
        else { frame = try await capture(app,front:true) }
        var point: CGPoint?
        if case .click(let target) = step {
            if let cloud {
                let movie = app.bundleIdentifier == "com.tencent.tenvideo" && target.hasPrefix("片名完全等于「")
                point = try await cloud.locate(target, jpeg:movie ? frame.moviePreview() : frame.jpeg)
            } else if app.bundleIdentifier == "com.tencent.tenvideo", ["顶部搜索框", "搜索框"].contains(target) {
                let height = max(1, frame.image.height / 5)
                let bounds = CGRect(x: 0, y: 0, width: frame.image.width, height: height)
                guard let strip = frame.image.cropping(to: bounds) else { throw Problem.message("无法读取搜索栏") }
                let header = Frame(window: frame.window, image: strip)
                let hit = try await LocalVision.locate("腾讯视频顶栏中带放大镜的搜索输入框，框内可能是推荐片名", jpeg: header.jpeg)
                point = CGPoint(x: hit.x, y: hit.y * Double(height) / Double(frame.image.height))
            } else {
                point = try await LocalVision.locate(target, jpeg: frame.jpeg)
            }
        }
        return Proposal(frame: frame, app: app, point: point, step: step, remaining: Array(steps.dropFirst()))
    }

    public static func activate(_ app: NSRunningApplication) async throws {
        try Task.checkCancellation()
        guard !app.isTerminated else { throw Problem.message("目标应用已退出") }
        try JarvisStorage.requireLiveGUISideEffects("Desktop.activate(\(app.localizedName ?? "app"))")
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.UserNotificationCenter" {
            throw Problem.message("请先在 Mac 处理系统权限弹窗，再重新发起")
        }
        if !app.isActive {
            _ = app.activate(options:[])
            for _ in 0..<16 where !app.isActive { try await Task.sleep(for:.milliseconds(60)) }
        }
        guard app.isActive else { throw Problem.message("目标应用未在前台，请先切换到该窗口") }
    }

    public static func searchFocused(_ app:NSRunningApplication) -> Bool {
        guard app.isActive, app.bundleIdentifier == "com.tencent.tenvideo" else { return false }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        var raw:CFTypeRef?, subrole:CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner,kAXFocusedUIElementAttribute as CFString,&raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let field = raw as! AXUIElement
        return AXUIElementCopyAttributeValue(field,kAXSubroleAttribute as CFString,&subrole) == .success &&
            subrole as? String == "AXSearchField"
    }

    // QQLive has separate browsing and playback windows. Raise the browsing
    // window before capturing the search bar. Never click through a covering window.
    public static func focusBrowser(_ app: NSRunningApplication, select: Bool) async throws -> Bool {
        guard app.bundleIdentifier == "com.tencent.tenvideo", AXIsProcessTrusted() else { return false }
        try await activate(app)
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner,kAXWindowsAttribute as CFString,&value) == .success,
              let windows = value as? [AXUIElement] else { return false }
        for window in windows {
            var queue = [window]
            var index = 0
            while index < min(queue.count,180) {
                let item = queue[index]
                index += 1
                var subrole: CFTypeRef?
                if AXUIElementCopyAttributeValue(item,kAXSubroleAttribute as CFString,&subrole) == .success,
                   subrole as? String == "AXSearchField" {
                    _ = AXUIElementPerformAction(window,kAXRaiseAction as CFString)
                    try await Task.sleep(for:.milliseconds(240))
                    return select && app.isActive &&
                        AXUIElementSetAttributeValue(item,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success
                }
                var children: CFTypeRef?
                if AXUIElementCopyAttributeValue(item,kAXChildrenAttribute as CFString,&children) == .success,
                   let nodes = children as? [AXUIElement] { queue += nodes.prefix(180) }
            }
        }
        return false
    }

    // Never send a global keystroke to whichever application happens to be active.
    public static func execute(_ proposal: Proposal, searchTitle: String? = nil) async throws {
        guard proposal.expires > .now else { throw Problem.message("确认已过期，请重新发起") }
        try JarvisStorage.requireLiveGUISideEffects("Desktop.execute")
        guard AXIsProcessTrusted() else { throw Problem.message("请在系统设置的辅助功能中允许家庭助手") }
        let app = proposal.app
        let needsActivation = !app.isActive
        try await activate(app)
        if needsActivation { try await Task.sleep(for: .milliseconds(220)) }
        let original = proposal.frame.window
        let current = try await capture(app, id: original.windowID)
        let frame = current.window.frame
        let pid = app.processIdentifier
        try Task.checkCancellation()
        guard app.isActive, original.frame == frame,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]],
              let front = list.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }),
              front[kCGWindowNumber as String] as? CGWindowID == original.windowID else {
            throw Problem.message("目标窗口已移动或被遮挡，请重新发起")
        }

        if proposal.point == nil {
            let application = AXUIElementCreateApplication(pid)
            var element: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &element) == .success,
                  let element, CFGetTypeID(element) == AXUIElementGetTypeID() else {
                throw Problem.message("无法确认输入焦点，请先选中输入框")
            }
            let field = element as! AXUIElement
            var role: CFTypeRef?
            var subtype: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role)
            _ = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subtype)
            guard ["AXTextField","AXTextArea","AXComboBox"].contains(role as? String ?? ""),
                  subtype as? String != "AXSecureTextField", app.isActive else {
                throw Problem.message("焦点不在普通输入框，未输入或提交")
            }
            if let searchTitle {
                guard app.bundleIdentifier == "com.tencent.tenvideo", subtype as? String == "AXSearchField" else {
                    throw Problem.message("未聚焦腾讯视频搜索框，已停止")
                }
                if case .type(let text) = proposal.step {
                    guard text == searchTitle,
                          AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,text as CFString) == .success
                    else { throw Problem.message("无法写入搜索词，已停止") }
                }
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(field,kAXValueAttribute as CFString,&value) == .success,
                      value as? String == searchTitle else { throw Problem.message("片名与输入内容不一致，未提交") }
                if case .type = proposal.step { return }
            }
        }
        switch proposal.step {
        case .click:
            guard let p = proposal.point else { throw Problem.message("无法定位") }
            let at = CGPoint(x: frame.minX + p.x * frame.width, y: frame.minY + p.y * frame.height)
            // Check the visible pixels around the proposed point again after human review.
            guard similar(proposal.frame.image, current.image, at: p) else {
                throw Problem.message("点击位置的内容已改变，请重新发起")
            }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)
                else { throw Problem.message("无法创建鼠标事件") }
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer,value:Int64(original.windowID))
                event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,value:Int64(original.windowID))
                if searchTitle != nil && app.bundleIdentifier == "com.tencent.tenvideo" {
                    // QQLive's custom result cards listen for a normal pointer event.
                    // Only use this route after checking the foreground window and captured pixels.
                    if type == .leftMouseDown {
                        guard app.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                            throw Problem.message("目标已切换，取消点击")
                        }
                    }
                    event.post(tap:.cghidEventTap)
                    if type == .leftMouseDown { try? await Task.sleep(for:.milliseconds(55)) }
                } else { event.postToPid(pid) }
            }
        case .type(let text):
            let chars = Array(text.utf16)
            for down in [true, false] {
                guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                else { throw Problem.message("无法创建输入事件") }
                key.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
                key.postToPid(pid)
            }
        case .enter:
            guard searchTitle != nil || similar(proposal.frame.image, current.image, at: nil) else {
                throw Problem.message("提交前窗口内容已改变，请重新核实")
            }
            for down in [true, false] {
                CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)?.postToPid(pid)
            }
        }
    }

    private static func similar(_ a: CGImage, _ b: CGImage, at point: CGPoint?) -> Bool {
        guard let delta = frameChange(a,b,at:point) else { return false }
        return delta < 8
    }

    static func frameChange(_ a: CGImage, _ b: CGImage, at point: CGPoint? = nil) -> Double? {
        func sample(_ image: CGImage) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: 64*64)
            return bytes.withUnsafeMutableBytes { ptr -> [UInt8]? in
                guard let ctx = CGContext(data: ptr.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                                          bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
                else { return nil }
                let source: CGImage
                if let point {
                    let rect = CGRect(x: point.x * Double(image.width)-32, y: point.y * Double(image.height)-32,
                                      width: 64, height: 64)
                    guard let crop = image.cropping(to: rect) else { return nil }
                    source = crop
                } else { source = image }
                ctx.draw(source, in: CGRect(x: 0, y: 0, width: 64, height: 64))
                return Array(ptr)
            }
        }
        guard let left = sample(a), let right = sample(b) else { return nil }
        let difference = zip(left, right).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(difference) / Double(left.count)
    }
}
