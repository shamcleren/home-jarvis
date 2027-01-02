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
        model.wakeWordListener.syncWithConfig()
        Task { await model.restoreFamilyTimersOnStartup() }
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
            var tickCount = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(2)) } catch { break }
                tickCount += 1
                // Avoid calling CGPreflightScreenCaptureAccess() every 2s (which triggers TCCAccessRequest IPC);
                // only re-check permissions periodically while missing and when the app is active.
                if (!model.screenAuthorized || !model.accessibilityAuthorized) && NSApp.isActive && tickCount % 15 == 0 {
                    model.refreshPermissions()
                }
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
        model.wakeWordListener.stop()
        model.macSpeech.stop()
        model.desktopCanvas.close()
        maintenance?.cancel()
        companion?.stop()
        model.stop()
        model.stopShortcut()
        model.server.stop()
    }
}

@MainActor enum MenuBarIcon {
    // Keep the 19 pt silhouette independent of the menu font and SF Symbol margins.
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { bounds in
            NSColor.black.set()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.25, dy: 1.25))
            ring.lineWidth = 1.5
            ring.stroke()
            for (index, height) in [CGFloat(4), 8, 12, 6, 4].enumerated() {
                let bar = NSRect(x: CGFloat(3 + 3 * index), y: bounds.midY - height / 2, width: 2, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }()
}

@main struct HomeJarvis: App {
    @NSApplicationDelegateAdaptor(HomeDelegate.self) private var delegate
    @State private var inMenu = !CloudSetup.isDiagnostic
    var body: some Scene {
        MenuBarExtra(isInserted: $inMenu) {
            Text(delegate.model.connectionStatus)
            Button("呼出快捷指令条    ⌥空格") { delegate.companion?.toggle() }
            Toggle("右上角微缩停靠", isOn: Binding(
                get: { UserDefaults.standard.bool(forKey: "jarvis.palettePinned") },
                set: { delegate.companion?.setPinned($0) }
            ))
            Button("打开悬浮涂鸦画板") {
                delegate.model.desktopCanvas.openBlankSketchpad()
            }
            Button("全局透明屏幕批注") {
                delegate.model.desktopCanvas.openBlankSketchpad(mode: .transparentOverlay)
            }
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
        } label: {
            Image(nsImage: MenuBarIcon.image)
                .renderingMode(.template)
                .accessibilityLabel("家庭助手")
        }
    }
}

enum ConsoleCopy {
    static func boundary(_ policy: DataPolicy, allowLAN: Bool) -> String {
        switch policy {
        case .local: allowLAN ? "本地 · 允许局域网" : "仅本地"
        case .hybrid: "混合"
        case .realtime: "允许云端实时语音"
        }
    }

    static func voice(realtime: Bool, connected: Bool, asr: LocalVoicePipeline.Source,
                      tts: LocalVoicePipeline.Source) -> String {
        if realtime { return connected ? "实时语音 · 已连接" : "实时语音 · 未连接" }
        func source(_ service: LocalVoicePipeline.Source) -> String {
            switch service {
            case .apple: "系统"
            case .loopback: "本机"
            case .lan: "局域网"
            case .external: "外部"
            case .unconfigured: "待配置"
            }
        }
        return "识别：\(source(asr)) · 播报：\(source(tts))"
    }

    static func listener(listening: Bool, remote: Bool, status: String) -> String {
        guard listening else { return "中枢 · " + status }
        return remote ? "中枢监听中 · 远程备选" : "中枢监听中 · 局域网"
    }

    static func emptyHint(compatible: Bool) -> String {
        if compatible {
            return "可用文字对话，或查询已配置的灯具状态。"
        }
        return "输入文字、点麦克风，或在已配对的 iPhone 上按住说话。"
    }

    static func starterPrompts(compatible: Bool, hasCloud: Bool) -> [String] {
        if compatible { return ["你好", "客厅灯开着吗", "今天适合散步吗"] }
        return hasCloud ? ["打开腾讯视频", "下一首", "查看系统音量"] : ["暂停", "继续播放", "下一首"]
    }

    static func inputPlaceholder(busy: Bool, compatible: Bool, hasCloud: Bool = false) -> String {
        if busy { return "输入更正，回车中断当前任务…" }
        if compatible { return "输入文字对话或只读查询，例如「客厅灯开着吗」" }
        return hasCloud ? "说说想做什么，例如「打开腾讯视频搜索三体」" : "输入指令，例如「暂停」"
    }
}

private struct Console: View {
    @Bindable var model: Controller
    @State private var text = ""
    @State private var confirmReset = false
    @State private var connection = false
    @State private var servicesPopover = false
    @State private var pairingMembers = [FamilyMember]()
    @FocusState private var editing: Bool

    private var provider: String {
        if let endpoint = model.compatibleBrain?.endpoint {
            let location = endpoint.isLoopback ? "本机" : endpoint.isLAN ? "局域网" : "外部"
            return location + " · " + model.activeModelLabel
        }
        if model.brain == nil && !model.realtimeEnabled { return "本地规则" }
        return model.providerLabel
    }

    private var isCompatibleMode: Bool {
        model.compatibleBrain != nil
    }

    private var starterPrompts: [String] {
        ConsoleCopy.starterPrompts(compatible: isCompatibleMode, hasCloud: model.brain != nil)
    }

    var body: some View {
        VStack(spacing:0) {
            titleBar
            statusStrip
            controls
            if !model.permissionHint.isEmpty || !model.screenAuthorized || !model.accessibilityAuthorized {
                Text(model.permissionHint.isEmpty ? "点击上方警告图标前往系统设置。授权后如未生效，请退出并重开家庭助手。" : model.permissionHint)
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal,16).padding(.bottom,8)
            }
            Divider()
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
            if case .macDangerous(let dangerous) = model.pending {
                HStack {
                    Label(dangerous.summary, systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("取消") { Task { _ = await model.handle(.cancel(dangerous.id)) } }
                    Button("确认执行") { Task { _ = await model.handle(.confirm(dangerous.id)) } }
                        .buttonStyle(.borderedProminent).tint(.red)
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
                Divider().frame(height: 18)
                TextField(ConsoleCopy.inputPlaceholder(busy: model.busy, compatible: isCompatibleMode, hasCloud: model.brain != nil), text: $text, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...3).font(.body).onSubmit(send).focused($editing)
                Button(action:send) {
                    Image(systemName:"arrow.up.circle.fill").font(.title).foregroundStyle(.tint)
                }.buttonStyle(.plain).disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || text.count > 240)
                    .accessibilityLabel("发送")
                    .keyboardShortcut(.return,modifiers:[])
            }.padding(12).background(.background,in:RoundedRectangle(cornerRadius:14))
                .overlay(RoundedRectangle(cornerRadius:14).strokeBorder(editing ? Color.accentColor : Color.primary.opacity(0.12)))
                .padding(.horizontal,16).padding(.vertical,12).disabled(model.pending != nil)
        }.frame(minWidth:650,minHeight:430).background(.regularMaterial).ignoresSafeArea(.container,edges:.top)
        .sheet(isPresented:$model.welcomeVisible) { WelcomePanel(model:model) }
        .sheet(isPresented:$model.homeSettingsVisible) { HomePanel(controller:model) }
        .sheet(isPresented:$model.settingsVisible) { BrainPanel(controller:model) }
        .sheet(isPresented:$model.showCode) {
            VStack(spacing:12) {
                Text("配对家庭遥控").font(.title2.bold())
                if !pairingMembers.isEmpty {
                    Picker("为哪位家庭成员生成配对码", selection: Binding<String?>(
                        get: { model.selectedPairingMemberName },
                        set: { model.selectedPairingMemberName = $0 }
                    )) {
                        Text("默认（当前 / 主人）").tag(String?.none)
                        ForEach(pairingMembers) { member in
                            Text("\(member.name)（\(member.role.shortLabel)）").tag(Optional(member.name))
                        }
                    }
                    .frame(maxWidth: 280)
                }
                if let qr = model.qr(forMember: model.selectedPairingMemberName) {
                    Image(nsImage:qr).interpolation(.none).resizable().frame(width:228,height:228).padding(14).background(.white)
                }
                if let chosenName = model.selectedPairingMemberName,
                   let chosen = pairingMembers.first(where: { $0.name == chosenName }) {
                    Text("扫码后将自动识别为「\(chosen.name)（\(chosen.role.shortLabel)）」，自动应用对应权限与个人记忆；配对码不含任何云端 API Key。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 300)
                } else {
                    Text("在 iPhone 上扫码一次即可。配对码长期有效（不含云端 API Key），请勿分享。")
                        .font(.callout).multilineTextAlignment(.center)
                }
                if model.pairing?.remoteHost != nil {
                    Text("已包含离家远程地址（Tailscale），手机离家时将自动切到远程直连。")
                        .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Button("关闭") { model.showCode = false }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            .task {
                pairingMembers = await model.familyMemberStore.list()
                if let selected = model.selectedPairingMemberName,
                   !pairingMembers.contains(where: { $0.name == selected }) {
                    model.selectedPairingMemberName = nil
                }
            }
        }
        .confirmationDialog("重置后所有手机需要重新扫码",isPresented:$confirmReset,titleVisibility:.visible) {
            Button("重置配对码",role:.destructive) { model.resetPairing() }
            Button("取消",role:.cancel) {}
        }
    }

    private var titleBar: some View {
        HStack(spacing: 12) {
            Text("家庭助手").font(.headline)
            Label(ConsoleCopy.boundary(model.dataPolicy, allowLAN: model.allowLAN),
                  systemImage: model.dataPolicy == .local ? "lock.shield" : "cloud")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
                .help(model.dataPolicy.boundaryDescription)
            Button {
                servicesPopover.toggle()
            } label: {
                let snap = model.servicesSnapshot
                let color: Color = snap == nil ? .secondary : (snap!.hasIssue ? .orange : .green)
                HStack(spacing: 4) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(snap?.summaryLabel ?? "本地服务")
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(color.opacity(0.12), in: Capsule())
            }
            .help("查看 LLM / ASR / TTS 本地三服务健康状态与一键重检")
            .popover(isPresented: $servicesPopover) { serviceHealthPanel }
            if let active = model.activeMember {
                Text("\(active.name) · \(active.role.shortLabel)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(active.role.isRestricted ? Color.orange : Color.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .help(active.role.permissionSummary)
            }
            Spacer()
            permission("屏幕", model.screenAuthorized, screen: true)
            permission("辅助", model.accessibilityAuthorized, screen: false)
            Button { model.refreshPermissions() } label: { Image(systemName: "arrow.clockwise") }
                .help("刷新权限状态").accessibilityLabel("刷新权限状态").disabled(model.busy)
            Divider().frame(height: 16)
            Toggle("自动执行", isOn: $model.automatic).toggleStyle(.switch).controlSize(.small).disabled(model.busy)
        }.buttonStyle(.plain).font(.callout).padding(.leading, 82).padding(.trailing, 16).frame(height: 46)
    }

    // Only the status strip samples the non-observable sessions. Never connect or probe from a view.
    private var statusStrip: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let hub = model.realtimeHub
            let pipeline = hub.localVoicePipeline
            let voice = ConsoleCopy.voice(realtime: model.realtimeEnabled, connected: hub.isRealtimeConnected,
                                          asr: pipeline.asrSource, tts: pipeline.ttsSource)
            let listener = ConsoleCopy.listener(listening: model.pairing != nil, remote: model.pairing?.remoteHost != nil,
                                                status: model.connectionStatus)
            let catalog = model.hub == nil ? "未配置" : model.catalogSyncing ? "正在同步…" : model.catalogNotice
            HStack(spacing: 0) {
                Button { model.settingsVisible = true } label: {
                    status("slider.horizontal.3", provider, voice)
                }.help("大脑设置 · \(provider)\niPhone 语音 · \(voice)").disabled(model.busy)
                Divider().frame(height: 28)
                Button { connection.toggle() } label: {
                    status("iphone", hub.hasPhoneConnection ? "iPhone · 已连接" : "iPhone · 未连接", listener)
                }.help("家庭遥控 · \(model.connectionStatus)")
                Divider().frame(height: 28)
                Button { model.homeSettingsVisible = true } label: {
                    status("house", "米家 · Home Assistant", catalog)
                }.help("家居设置 · \(catalog)").disabled(model.busy || model.pending != nil)
            }
            .buttonStyle(.plain)
            .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
        }.padding(.horizontal, 16)
            .popover(isPresented: $connection) { connectionPanel }
    }

    private func status(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold)).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
        }.lineLimit(1).padding(.horizontal, 11).padding(.vertical, 10).contentShape(Rectangle())
    }

    private var controls: some View {
        HStack(spacing: 14) {
            if let name = model.watch.name {
                Label("正在看 · " + name, systemImage: "eye").lineLimit(1).help(name)
            } else {
                Text("最近对话 · \(model.history.turns.count) 轮").foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("观影全屏", isOn: $model.movieFullScreen)
                .help("自动执行时，确认独立视频窗口画面变化后进入全屏。也可说「这次用小窗播放」。")
            Toggle("桌面控制", isOn: $model.desktopEnabled)
            if model.brain != nil {
                Toggle("云端视觉", isOn: Binding(get: { model.cloudVision }, set: { model.setCloudVision($0) }))
            }
            Divider().frame(height: 14)
            Button { model.clearHistory() } label: { Label("清空", systemImage: "trash") }
                .help("清除本机会话和上下文").disabled(model.history.turns.isEmpty || model.pending != nil)
        }.font(.callout).buttonStyle(.plain).controlSize(.small).disabled(model.busy)
            .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func permission(_ title:String,_ granted:Bool,screen:Bool) -> some View {
        Button { model.permissionSettings(screen:screen) } label: {
            HStack(spacing:4) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(granted ? Color.green : Color.orange)
                Text(title)
            }
        }.accessibilityValue(granted ? "已授权" : "未授权")
            .help((screen ? "授权窗口读取" : "授权辅助功能") + (granted ? " · 已授权" : " · 未授权"))
    }

    private var timeline: some View {
        ConversationList(model.history).overlay {
            if model.history.turns.isEmpty && !model.busy {
                VStack(spacing: 10) {
                    ViewThatFits(in: .vertical) {
                        VStack(spacing: 10) {
                            Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(.tint)
                            Text("想让我做什么？").font(.title2.weight(.semibold))
                        }
                        EmptyView()
                    }
                    Text(ConsoleCopy.emptyHint(compatible: isCompatibleMode)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack {
                        ForEach(starterPrompts, id: \.self) { line in
                            Button(line) { text = line; editing = true }
                        }
                    }.buttonStyle(.bordered)
                    Button("首次设置") { model.welcomeVisible = true }.buttonStyle(.link)
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var connectionPanel: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("家庭遥控").font(.headline)
            Text("中枢 · " + model.connectionStatus)
            if let last = model.lastPhoneContact {
                Text("最近通信 " + last.formatted(date:.abbreviated,time:.standard)).foregroundStyle(.secondary)
            } else if model.pairing != nil { Text("等待手机连接").foregroundStyle(.secondary) }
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
                if model.dataPolicy == .local {
                    Toggle("仅本地模式下允许 Tailscale 远程连回家", isOn: Binding(
                        get: { model.isRemoteAllowedInLocal },
                        set: { enabled in
                            if enabled && model.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               let ts = Controller.tailscaleAddresses().first {
                                model.remoteHost = ts
                            }
                            model.setAllowRemoteInLocal(enabled)
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    Text("仅用于手机经自建 Tailscale 加密内网直连家中 Mac，仍零云端大模型出网；修改后请让手机重新扫码生效。")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 270, alignment: .leading)
                }
                if !model.remoteHost.isEmpty && !Pairing.isValidRemoteHost(model.remoteHost) {
                    Text("请输入有效的 Tailscale IPv4 或域名").font(.caption2).foregroundStyle(.orange)
                } else if model.pairing?.remoteHost != nil {
                    Text("已监听局域网 + 远程（需重扫码同步到手机）").font(.caption2).foregroundStyle(.green)
                } else if !model.remoteHost.isEmpty && model.dataPolicy == .local && !model.isRemoteAllowedInLocal {
                    Text("当前本地策略已停用远程备选地址（开启上方开关即可放行）。").font(.caption2).foregroundStyle(.secondary)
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

    private var serviceHealthPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地三服务健康巡检").font(.headline)
                Spacer()
                Button {
                    Task { await model.inspectLocalServices() }
                } label: {
                    if model.inspectingServices {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("一键重检", systemImage: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .disabled(model.inspectingServices)
            }
            if let snap = model.servicesSnapshot {
                Text("最近检查：\(snap.checkedAt.formatted(date: .omitted, time: .standard))")
                    .font(.caption2).foregroundStyle(.secondary)
                ForEach(snap.records) { rec in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(serviceStateColor(rec.state))
                            .frame(width: 8, height: 8)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(rec.service.displayName).font(.callout.weight(.medium))
                                Text(rec.state.label)
                                    .font(.caption2.bold())
                                    .foregroundStyle(serviceStateColor(rec.state))
                            }
                            Text(rec.detail).font(.caption).foregroundStyle(.secondary)
                            if let hint = rec.recoveryHint {
                                Text(hint).font(.caption2).foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if let guidance = snap.degradedGuidance {
                    Divider()
                    Text(guidance)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("尚未执行本地服务探活。点击右上角「一键重检」查看本机 LLM / ASR / TTS 状态。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("7×24 开机自启：可在中枢运行 Scripts/install-local-services.sh --dry-run 预览 launchd 配置。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 340)
    }

    private func serviceStateColor(_ state: ServiceHealthState) -> Color {
        switch state {
        case .healthy: .green
        case .degraded: .orange
        case .down: .red
        case .disabled: .secondary
        }
    }

    private func send() {
        let sentence = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !sentence.isEmpty, model.pending == nil, sentence.count <= 240 else { return }
        text = ""
        Task { await model.steer(sentence) }
    }
}
