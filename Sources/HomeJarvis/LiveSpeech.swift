import AppKit
import JarvisCore
import JarvisLink

/// Provisional changes are limited to foregrounding an explicitly named app and
/// focusing its search box. A partial transcript never authorizes typing,
/// submission, playback, messages or cloud uploads.
@MainActor final class LiveSpeech {
    private var first: String?
    private var previous: NSRunningApplication?
    private var previousWindow: AXUIElement?
    private(set) var opened: NSRunningApplication?
    private(set) var attempted = false
    private var committed = false
    private var cancelled = false
    private var interim: Task<Void,Never>?
    private var focus: Task<Void,Never>?

    static func previewApp(_ text:String) -> String? {
        let line = text.filter { !$0.isWhitespace && !$0.isPunctuation }
        if ["不","没","别","等等","算了","取消","停止","如果","假如","先等","等下","改成","换成","吗"].contains(where:line.contains) { return nil }
        let prefixes = ["打开","先打开","帮我打开","请打开","请帮我打开","切到","切换到","帮我切到","帮我切换到"]
        for name in ["腾讯视频","爱奇艺","优酷","哔哩哔哩","Infuse","IINA","VLC","计算器","文本编辑","时钟"] {
            if prefixes.contains(where:{ line.lowercased().hasPrefix(($0+name).lowercased()) }) { return name }
        }
        return nil
    }

    static func refersToScreen(_ text:String) -> Bool {
        ["屏幕","当前窗口","当前页面","这个窗口","这个页面","这个界面","当前界面","现在的画面","眼前这个","这个画面","这是什么页面","这一页","现在播到","这是什么窗口"].contains(where:text.contains)
    }

    func observe(_ text:String, onOpen:@escaping @MainActor (NSRunningApplication) -> Void,
                 onFocus:@escaping @MainActor () -> Void) {
        guard !cancelled, !committed, JarvisStorage.allowsLiveGUISideEffects() else { return }
        let next = Self.previewApp(text)
        if first != next {
            first = next
            interim?.cancel()
            if attempted { restore(); return }
            guard let next else { return }
            previous = NSWorkspace.shared.frontmostApplication
            interim = Task {
                do {
                    try await Task.sleep(for:.milliseconds(280))
                    guard !cancelled, !committed, previous == NSWorkspace.shared.frontmostApplication else { return }
                    attempted = true
                    let app = try await Desktop.open(next)
                    opened = app
                    guard !cancelled, !Task.isCancelled, self.first == next else { restore(); return }
                    onOpen(app)
                } catch { return }
            }
        }
        guard next == "腾讯视频", text.contains("搜"), focus == nil else { return }
        focus = Task {
            await interim?.value
            guard !Task.isCancelled, !cancelled, !committed,
                  let opened, opened.isActive, AXIsProcessTrusted() else { return }
            var old: CFTypeRef?
            let owner = AXUIElementCreateApplication(opened.processIdentifier)
            if AXUIElementCopyAttributeValue(owner,kAXFocusedWindowAttribute as CFString,&old) == .success,
               let old, CFGetTypeID(old) == AXUIElementGetTypeID() {
                previousWindow = (old as! AXUIElement)
            }
            if (try? await Desktop.focusBrowser(opened,select:true)) == true, !Task.isCancelled { onFocus() }
        }
    }
    func seal() async {
        committed = true
        if !attempted { interim?.cancel() }
        await interim?.value
        await focus?.value
    }
    func restore() {
        cancelled = true
        interim?.cancel()
        focus?.cancel()
        if let opened, opened.isActive {
            if let previousWindow { _ = AXUIElementPerformAction(previousWindow,kAXRaiseAction as CFString) }
            if let previous, previous != opened { _ = previous.activate(options:[]) }
        }
        opened = nil
    }
}
