import SwiftUI
import JarvisCore
import JarvisLink

// The system can restore an app without a visible window. Keep the phone endpoint alive
// for the lifetime of the application, including when the window is closed.
@MainActor final class HomeDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Controller()
    private var maintenance: Task<Void,Never>?

    private var console: NSWindow?
    private(set) var companion: Companion?
    func toggleConsole() {
        if console?.isVisible == true && console?.isMiniaturized == false { console?.close() }
        else { present() }
    }

    func present(pair: Bool = false) {
        if console == nil {
            let window = NSWindow(contentViewController:NSHostingController(rootView:Console(model:model)))
            window.title = "家庭助手"
            window.styleMask = [.titled,.closable,.resizable,.miniaturizable,.fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.setContentSize(NSSize(width:730,height:570))
            window.minSize = NSSize(width:650,height:430)
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("JarvisConsole")
            console = window
        }
        model.showCode = pair && model.pairing != nil
        NSApp.activate(ignoringOtherApps:true)
        console?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.talk.stop()
        model.microphone.cancel()
        UserDefaults.standard.set(false,forKey:"jarvis.showConsoleOnLaunch")
        model.showCode = false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        present()
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !CloudSetup.runIfRequested() else { return }
        if let icon = Bundle.main.image(forResource:"AppIcon") { NSApp.applicationIconImage = icon }
        model.refreshPermissions()
        model.restoreBrain()
        model.enableListener()
        model.scheduleCatalog()
        model.showConsole = { [weak self] in self?.present() }
        companion = Companion(model)
        let args = CommandLine.arguments
        if !args.contains("--background"), UserDefaults.standard.bool(forKey:"jarvis.palettePinned") {
            companion?.show(focus:false)
        }
        if args.contains("--shortcut-demo"), let host = Controller.addresses().first {
            model.startShortcut(host)
            present()
        } else if args.contains("--console") || (!args.contains("--background") &&
                    UserDefaults.standard.object(forKey:"jarvis.showConsoleOnLaunch") as? Bool ?? true) {
            present()
        }
        if CommandLine.arguments.contains("--device-status") { CloudSetup.deviceStatus(model) }
        maintenance = Task { [model] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(2)) } catch { break }
                model.refreshPermissions()
                model.maintainListener()
                model.scheduleCatalog()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard maintenance != nil else { return }
        model.refreshPermissions()
        model.maintainListener()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        model.talk.stop()
        model.microphone.cancel()
        maintenance?.cancel()
        companion?.stop()
        model.stop()
        model.stopShortcut()
        model.server.stop()
    }
}

@main struct HomeJarvis: App {
    @NSApplicationDelegateAdaptor(HomeDelegate.self) private var delegate
    @State private var inMenu = !CloudSetup.isDiagnostic
    var body: some Scene {
        MenuBarExtra("家庭助手", systemImage:"waveform.circle", isInserted:$inMenu) {
            Text(delegate.model.connectionStatus)
            Button("呼出快捷指令条    ⌥空格") { delegate.companion?.toggle() }
            Toggle("右上角微缩停靠", isOn: Binding(
                get: { UserDefaults.standard.bool(forKey: "jarvis.palettePinned") },
                set: { delegate.companion?.setPinned($0) }
            ))
            if delegate.model.busy { Button("停止当前任务") { delegate.model.interrupt() } }
            Button("显示 / 隐藏控制台") { delegate.toggleConsole() }.keyboardShortcut("o")
            Button("首次设置") {
                delegate.present()
                delegate.model.welcomeVisible = true
            }.disabled(delegate.model.busy)
            Toggle("启动时显示控制台",isOn:Binding(get:{
                UserDefaults.standard.object(forKey:"jarvis.showConsoleOnLaunch") as? Bool ?? true
            },set:{ UserDefaults.standard.set($0,forKey:"jarvis.showConsoleOnLaunch") }))
            Button("配对 iPhone") { delegate.present(pair:true) }.disabled(delegate.model.pairing == nil)
            Divider()
            Button("退出家庭助手") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}

enum ConsoleCopy {
    static func emptyHint(compatible: Bool) -> String {
        if compatible {
            return "当前为兼容模型文字模式（仅支持对话与已配置灯具只读查询），请在 Mac 或已配对 iPhone 上输入文字。"
        }
        return "输入文字，点麦克风说话，或在 iPhone 上按住说话。"
    }

    static func starterPrompts(compatible: Bool, hasCloud: Bool) -> [String] {
        if compatible { return ["你好", "客厅灯开着吗", "今天适合散步吗"] }
        return hasCloud ? ["打开腾讯视频", "下一首", "查看系统音量"] : ["暂停", "继续播放", "下一首"]
    }

    static func inputPlaceholder(busy: Bool, compatible: Bool) -> String {
        if busy { return "输入更正，回车中断当前任务…" }
        if compatible { return "输入文字对话或只读查询，例如「客厅灯开着吗」" }
        return "说说想做什么，例如「打开腾讯视频搜索三体」"
    }
}

private struct Console: View {
    @Bindable var model: Controller
    @State private var text = ""
    @State private var confirmReset = false
    @State private var connection = false
    @FocusState private var editing: Bool

    private var provider: String {
        model.providerLabel
    }

    private var isCompatibleMode: Bool {
        model.compatibleBrain != nil
    }

    private var starterPrompts: [String] {
        ConsoleCopy.starterPrompts(compatible: isCompatibleMode, hasCloud: model.brain != nil)
    }

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:10) {
                Button { model.settingsVisible = true } label: {
                    Label(provider,systemImage:"slider.horizontal.3")
                }.disabled(model.busy).help("大脑设置")
                Spacer()
                Button { connection.toggle() } label: {
                    Label(model.pairing == nil ? "离线" : "iPhone",systemImage:"iphone.radiowaves.left.and.right")
                        .foregroundStyle(model.pairing == nil ? Color.orange : Color.mint)
                }.popover(isPresented:$connection) { connectionPanel }
                permission("屏幕",model.screenAuthorized,screen:true)
                permission("辅助",model.accessibilityAuthorized,screen:false)
                Toggle("自动执行",isOn:$model.automatic).toggleStyle(.switch).controlSize(.small).disabled(model.busy)
            }.buttonStyle(.plain).font(.callout).padding(.leading,82).padding(.trailing,16).frame(height:48)
            Divider()
            HStack(spacing:16) {
                if let name = model.watch.name {
                    Label("正在看 · " + name,systemImage:"eye").foregroundStyle(.mint)
                } else { Text(model.connectionStatus).foregroundStyle(.secondary) }
                Spacer()
                Button { model.homeSettingsVisible = true } label: { Label("米家",systemImage:"house") }
                    .disabled(model.pending != nil)
                Toggle("观影全屏",isOn:$model.movieFullScreen)
                    .help("自动执行时，确认独立视频窗口画面变化后进入全屏。也可说「这次用小窗播放」。")
                Toggle("桌面控制",isOn:$model.desktopEnabled)
                if model.brain != nil {
                    Toggle("云端视觉",isOn:Binding(get:{model.cloudVision},set:{model.setCloudVision($0)}))
                }
                Button { model.refreshPermissions() } label: { Image(systemName:"arrow.clockwise") }.help("刷新状态")
                Button { model.clearHistory() } label: { Image(systemName:"trash") }
                    .help("清除本机会话和上下文").disabled(model.history.turns.isEmpty || model.pending != nil)
            }.font(.caption).buttonStyle(.plain).controlSize(.small).disabled(model.busy).padding(.horizontal,18).padding(.vertical,10)
            if !model.permissionHint.isEmpty || !model.screenAuthorized || !model.accessibilityAuthorized {
                Text(model.permissionHint.isEmpty ? "点击红灯前往系统设置。授权后如未生效，请退出并重开家庭助手。" : model.permissionHint)
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal,16).padding(.bottom,8)
            }
            timeline
            if !model.talk.hint.isEmpty {
                Label(model.talk.hint, systemImage:model.talk.listening ? "waveform" : "mic.slash")
                    .font(.callout).foregroundStyle(model.talk.listening ? Color.mint : Color.secondary)
                    .lineLimit(2)
            }
            if !model.microphone.hint.isEmpty {
                Text(model.microphone.hint).font(.caption).foregroundStyle(.secondary)
            }
            if model.busy {
                Button("停止当前任务  ·  Esc") { model.interrupt() }
                    .buttonStyle(.bordered).tint(.red)
            }
            if case .home(let home) = model.pending {
                HStack {
                    Label(home.summary,systemImage:"house")
                    Spacer()
                    Button("取消") { Task { _ = await model.handle(.cancel(home.id)) } }
                    Button("确认控制设备") { Task { _ = await model.handle(.confirm(home.id)) } }
                }.padding().disabled(model.busy)
            }
            if case .desktop(let item) = model.pending {
                VStack {
                    Image(decorative:item.frame.image,scale:1).resizable()
                        .overlay { GeometryReader { geo in
                            if let p = item.point {
                                Circle().stroke(.red,lineWidth:3).frame(width:23,height:23)
                                    .position(x:p.x * geo.size.width,y:p.y * geo.size.height)
                            }
                        }}.aspectRatio(contentMode:.fit).frame(maxHeight:220)
                    HStack {
                        Text(item.summary).lineLimit(2)
                        Spacer()
                        Button("取消") { Task { _ = await model.handle(.cancel(item.id)) } }
                        Button(item.step == .enter ? "确认提交" : "确认这一步") {
                            Task { _ = await model.handle(.confirm(item.id)) }
                        }.buttonStyle(.borderedProminent)
                    }
                }.padding(12).disabled(model.busy)
            }
            HStack {
                if model.talk.enabled {
                    Button { model.talk.speak.toggle() } label: {
                        Image(systemName: model.talk.speak ? "speaker.wave.2.fill" : "speaker.slash")
                    }.accessibilityLabel(model.talk.speak ? "关闭回答播报" : "开启回答播报")
                }
                Button(model.talk.enabled ? "关闭免按键" : "免按键") {
                    Task { await model.toggleTalk() }
                }.buttonStyle(.borderless)
                    .disabled(!model.talk.enabled && (model.busy || model.microphone.preparing))
                    .help("开启后持续在本机听唤醒词，回复后可直接追问 8 秒。关窗即退出。")
                Button {
                    if model.microphone.recording { model.microphone.send() }
                    else { Task { await model.microphone.start(model) } }
                } label: {
                    if model.microphone.recording {
                        Label("结束并发送",systemImage:"waveform").foregroundStyle(.red)
                    } else {
                        Image(systemName:"mic.fill").font(.title3)
                    }
                }.buttonStyle(.plain)
                    .help("点一下开始说话，再点发送。12 秒后自动取消。")
                    .disabled(model.talk.enabled || model.microphone.preparing || (model.busy && !model.microphone.recording))
                TextField(ConsoleCopy.inputPlaceholder(busy: model.busy, compatible: isCompatibleMode), text: $text, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...3).font(.body).onSubmit(send).focused($editing)
                Button(action:send) {
                    Image(systemName:"arrow.up.circle.fill").font(.title).foregroundStyle(.mint)
                }.buttonStyle(.plain).disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || text.count > 240)
                    .keyboardShortcut(.return,modifiers:[])
            }.padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:16))
                .padding(16).disabled(model.pending != nil)
        }.frame(minWidth:650,minHeight:430).background(.regularMaterial).ignoresSafeArea(.container,edges:.top)
        .sheet(isPresented:$model.welcomeVisible) { WelcomePanel(model:model) }
        .sheet(isPresented:$model.homeSettingsVisible) { HomePanel(controller:model) }
        .sheet(isPresented:$model.settingsVisible) { BrainPanel(controller:model) }
        .sheet(isPresented:$model.showCode) {
            VStack(spacing:12) {
                Text("配对家庭遥控").font(.title2.bold())
                if let qr = model.qr {
                    Image(nsImage:qr).interpolation(.none).resizable().frame(width:228,height:228).padding(14).background(.white)
                }
                Text("在 iPhone 上扫码一次即可。配对码长期有效，请勿分享。").font(.callout)
                Button("关闭") { model.showCode = false }.keyboardShortcut(.cancelAction)
            }.padding(24)
        }
        .confirmationDialog("重置后所有手机需要重新扫码",isPresented:$confirmReset,titleVisibility:.visible) {
            Button("重置配对码",role:.destructive) { model.resetPairing() }
            Button("取消",role:.cancel) {}
        }
    }

    private func permission(_ title:String,_ granted:Bool,screen:Bool) -> some View {
        Button { model.permissionSettings(screen:screen) } label: {
            HStack(spacing:4) {
                Circle().fill(granted ? Color.green : Color.red).frame(width:7,height:7)
                Text(title)
            }
        }.help((screen ? "授权窗口读取" : "授权辅助功能") + (granted ? " · 已授权" : " · 未授权"))
    }

    private var timeline: some View {
        ConversationList(model.history).overlay {
                if model.history.turns.isEmpty && !model.busy {
                    VStack(spacing:12) {
                        Image(systemName:"waveform.circle.fill").font(.system(size:46)).foregroundStyle(.mint)
                        Text("家庭助手").font(.title2.bold())
                        Text(ConsoleCopy.emptyHint(compatible: isCompatibleMode)).foregroundStyle(.secondary)
                        Button("首次设置") { model.welcomeVisible = true }
                        HStack {
                            ForEach(starterPrompts,id:\.self) { line in
                                Button(line) { text = line; editing = true }
                            }
                        }.buttonStyle(.bordered)
                    }
                }
        }
    }

    private var connectionPanel: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("家庭遥控").font(.headline)
            Text(model.connectionStatus)
            if let last = model.lastPhoneContact {
                Text("上次连接 " + last.formatted(date:.omitted,time:.standard)).foregroundStyle(.secondary)
            } else { Text("等待手机连接").foregroundStyle(.secondary) }
            if model.pairing != nil {
                HStack {
                    Button("显示配对码") { connection = false; model.showCode = true }
                    Button("重置配对码…") { connection = false; confirmReset = true }
                    Button("停止遥控") { model.stop() }
                }
            } else { Button("开启遥控") { model.enableListener() } }
            if Controller.addresses().count > 1 {
                Menu("切换网络地址") {
                    ForEach(Controller.addresses(),id:\.self) { host in
                        Button(host) { connection = false; model.start(host) }
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("离家远程地址（可选，如 Tailscale IP）").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("100.x.x.x 或域名", text: Binding(
                        get: { model.remoteHost },
                        set: { model.remoteHost = $0 }
                    )).textFieldStyle(.roundedBorder).frame(width: 190)
                    if let ts = Controller.tailscaleAddresses().first, ts != model.remoteHost {
                        Button("填入 Tailscale") { model.remoteHost = ts }.controlSize(.small)
                    } else if !model.remoteHost.isEmpty {
                        Button("清除") { model.remoteHost = "" }.controlSize(.small)
                    }
                }
                if !model.remoteHost.isEmpty && !Pairing.isValidRemoteHost(model.remoteHost) {
                    Text("请输入有效的 Tailscale IPv4 或域名").font(.caption2).foregroundStyle(.orange)
                } else if model.pairing?.remoteHost != nil {
                    Text("修改后请重新扫码，手机在局域网不可达时将自动切到远程。").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Divider()
            if let s = model.shortcutSession {
                Text("POST " + s.url).textSelection(.enabled)
                Text("X-Jarvis-Token  " + s.token).textSelection(.enabled)
                Text("仅媒体键 · 明文 HTTP · " + s.expires.formatted(date:.omitted,time:.shortened) + " 到期").font(.caption)
                Button("停止快捷指令") { model.stopShortcut() }
            } else if let host = model.pairing?.host {
                Button("临时开启快捷指令") { model.startShortcut(host) }
            }
        }.padding(18).disabled(model.busy)
    }

    private func send() {
        let sentence = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !sentence.isEmpty, model.pending == nil, sentence.count <= 240 else { return }
        text = ""
        Task { await model.steer(sentence) }
    }
}
