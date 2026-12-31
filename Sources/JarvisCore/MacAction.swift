import AppKit
import Carbon.HIToolbox

/// A model can select one operation, never a key code, script, arbitrary URL or shell.
public enum MacAction:String,CaseIterable,Sendable {
    case frontApp, listApps, previousApp, minimize, restore, maximize, leftHalf, rightHalf, center
    case fullScreen, exitFullScreen, nextTab, previousTab, pageUp, pageDown, top, bottom, find

    public var query:Bool { self == .frontApp || self == .listApps }
    public static var names:String { allCases.map(\.rawValue).joined(separator:",") }

    @MainActor public func perform(target:NSRunningApplication?,foreground:NSRunningApplication?,
                                   automatic:Bool) async throws -> (String,NSRunningApplication?) {
        let workspace = NSWorkspace.shared
        if self == .listApps {
            let names = workspace.runningApplications.filter { $0.activationPolicy == .regular }
                .compactMap(\.localizedName).sorted().prefix(24)
            return ("正在运行 · " + names.joined(separator:"、"),nil)
        }
        if self == .frontApp {
            guard let name = foreground?.localizedName else { throw Problem.message("无法读取前台应用") }
            return ("前台应用 · " + name,nil)
        }
        guard automatic else { throw Problem.message("自动执行已关闭，请手动调整窗口或开启自动执行") }
        if self == .previousApp {
            guard let target, !target.isTerminated, target.activationPolicy == .regular,
                  target.processIdentifier != getpid() else { throw Problem.message("上一个应用不可用，请说出应用名") }
            try await Desktop.activate(target)
            return ("已切回 " + (target.localizedName ?? "上一个应用"),target)
        }
        guard AXIsProcessTrusted() else { throw Problem.message("请先授权辅助功能") }
        guard let app = target ?? foreground, !app.isTerminated, app.processIdentifier != getpid(),
              app.activationPolicy == .regular else { throw Problem.message("请先说出需要控制的应用名称") }
        let name = app.localizedName ?? "目标应用"
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        func attribute(_ node:AXUIElement,_ key:String) -> CFTypeRef? {
            var result:CFTypeRef?
            guard AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success else { return nil }
            return result
        }
        func focused() -> AXUIElement? {
            guard let raw = attribute(owner,kAXFocusedWindowAttribute),CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return (raw as! AXUIElement)
        }
        try Task.checkCancellation()
        if self == .restore {
            let windows = attribute(owner,kAXWindowsAttribute) as? [AXUIElement] ?? []
            let minimized = windows.filter { attribute($0,kAXMinimizedAttribute) as? Bool == true }
            guard minimized.count == 1, let window = minimized.first else {
                throw Problem.message(minimized.isEmpty ? "没有最小化的窗口" : "有多个最小化窗口，无法唯一确定目标")
            }
            try set(window,kAXMinimizedAttribute,kCFBooleanFalse)
            try await Desktop.activate(app)
            try await verify { attribute(window,kAXMinimizedAttribute) as? Bool == false }
            return ("已还原 " + name,app)
        }
        guard app.isActive else { throw Problem.message("目标已切换，请先打开或切换到" + name) }
        for _ in 0..<12 where focused() == nil { try await Task.sleep(for:.milliseconds(80)) }
        guard app.isActive, let window = focused(), attribute(window,kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole else {
            throw Problem.message("未找到普通窗口，请先关闭弹窗或切回目标应用")
        }
        switch self {
        case .minimize, .fullScreen, .exitFullScreen:
            let key = self == .minimize ? kAXMinimizedAttribute : "AXFullScreen"
            let value = self != .exitFullScreen
            if self != .minimize, attribute(window,key) as? Bool == value {
                return (name + (value ? "已在全屏模式" : "已在窗口模式"),app)
            }
            try Task.checkCancellation()
            try set(window,key,value ? kCFBooleanTrue : kCFBooleanFalse)
            if self == .minimize {
                try await verify { attribute(window,key) as? Bool == value }
            } else {
                // A Space transition can replace the AX window. Re-read the
                // focused window after animation rather than trusting the old one.
                try await Task.sleep(for:.milliseconds(450))
                var samples = 0
                for _ in 0..<18 {
                    try await Task.sleep(for:.milliseconds(100))
                    guard app.isActive else { throw Problem.message("已切换应用，无法核实全屏状态") }
                    let matches = Media.fullScreen(app) == value && Desktop.frontWindow(app) != nil
                    samples = matches ? samples + 1 : 0
                    if samples == 3 { break }
                }
                guard samples == 3 else { throw Problem.message("已请求调整，未能核实全屏状态") }
            }
            return ((self == .minimize ? "已最小化 " : value ? "已进入全屏 " : "已退出全屏 ") + name,app)
        case .center, .leftHalf, .rightHalf, .maximize:
            func frame() -> CGRect? {
                var p = CGPoint.zero, s = CGSize.zero
                guard let a = attribute(window,kAXPositionAttribute), CFGetTypeID(a) == AXValueGetTypeID(),
                      let b = attribute(window,kAXSizeAttribute), CFGetTypeID(b) == AXValueGetTypeID(),
                      AXValueGetValue(a as! AXValue,.cgPoint,&p),AXValueGetValue(b as! AXValue,.cgSize,&s)
                else { return nil }
                return CGRect(origin:p,size:s)
            }
            guard let initial = frame(), let primary = NSScreen.screens.first,
                  attribute(window,"AXFullScreen") as? Bool != true else { throw Problem.message("无法调整该窗口，请先退出全屏") }
            func quartz(_ box:CGRect) -> CGRect {
                CGRect(x:box.minX,y:primary.frame.maxY-box.maxY,width:box.width,height:box.height)
            }
            let screen = NSScreen.screens.first { quartz($0.frame).contains(CGPoint(x:initial.midX,y:initial.midY)) } ?? primary
            let goal = bounds(initial,in:quartz(screen.visibleFrame))
            var size = goal.size, point = goal.origin
            guard let newSize = AXValueCreate(.cgSize,&size), let newPoint = AXValueCreate(.cgPoint,&point) else {
                throw Problem.message("无法计算窗口位置")
            }
            if self != .center { try set(window,kAXSizeAttribute,newSize) }
            try set(window,kAXPositionAttribute,newPoint)
            // Cocoa constrains the initial height at the old Y coordinate.
            if self != .center, frame()?.size != goal.size {
                try await Task.sleep(for:.milliseconds(90))
                guard app.isActive, let check = focused(), CFEqual(check,window) else { throw Problem.message("窗口焦点已改变") }
                try set(window,kAXSizeAttribute,newSize)
                try set(window,kAXPositionAttribute,newPoint)
            }
            try await verify {
                guard let current = frame() else { return false }
                return goal.insetBy(dx:-3,dy:-3).contains(current) && current.insetBy(dx:-3,dy:-3).contains(goal)
            }
            return (name + (self == .center ? "已居中" : self == .maximize ? "已最大化" : self == .leftHalf ? "已移至左半屏" : "已移至右半屏"),app)
        default:
            let key: (Int,CGEventFlags,String)
            switch self {
            case .pageDown: key = (kVK_PageDown,[],"向下翻页")
            case .pageUp: key = (kVK_PageUp,[],"向上翻页")
            case .top: key = (kVK_Home,[],"回到顶部")
            case .bottom: key = (kVK_End,[],"前往底部")
            case .nextTab: key = (kVK_Tab,.maskControl,"下一标签页")
            case .previousTab: key = (kVK_Tab,[.maskControl,.maskShift],"上一标签页")
            case .find: key = (kVK_ANSI_F,.maskCommand,"查找")
            default: throw Problem.message("无法识别该操作")
            }
            guard let id = app.bundleIdentifier, !["terminal","iterm","scripteditor","password","keychain","wallet","systempreferences"].contains(where:id.lowercased().contains),
                  app.isActive, let check = focused(), CFEqual(check,window) else { throw Problem.message("焦点改变或应用受保护，未发送按键") }
            try Task.checkCancellation()
            for down in [true,false] {
                guard let event = CGEvent(keyboardEventSource:nil,virtualKey:CGKeyCode(key.0),keyDown:down) else { throw Problem.message("无法构建按键") }
                event.flags = key.1
                event.postToPid(app.processIdentifier)
            }
            return ("已向" + name + "发送「" + key.2 + "」按键，效果由应用决定",app)
        }
    }

    func bounds(_ frame:CGRect,in area:CGRect) -> CGRect {
        switch self {
        case .leftHalf: return area.divided(atDistance:floor(area.width/2),from:.minXEdge).slice
        case .rightHalf: return area.divided(atDistance:floor(area.width/2),from:.minXEdge).remainder
        case .center: return CGRect(x:round(area.midX - frame.width/2),y:round(area.midY - frame.height/2),width:frame.width,height:frame.height)
        default: return area
        }
    }

    private func set(_ node:AXUIElement,_ key:String,_ value:CFTypeRef) throws {
        guard AXUIElementSetAttributeValue(node,key as CFString,value) == .success else { throw Problem.message("应用不允许此窗口调整") }
    }
    @MainActor private func verify(_ condition:() -> Bool) async throws {
        for _ in 0..<15 {
            if condition() { return }
            try await Task.sleep(for:.milliseconds(80))
        }
        throw Problem.message("已请求调整，窗口状态与目标不符，请核对")
    }
}
