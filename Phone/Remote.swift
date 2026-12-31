import AVFoundation
import SwiftUI
import VisionKit

@MainActor @Observable private final class Phone {
    let talk = HandsFree()
    func toggleTalk() async {
        if talk.enabled { talk.stop(); return }
        guard pairing != nil, !held, !sending, !stopping, pending == nil, scene == nil else { return }
        await talk.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .draft(let id,let line):
                if !sending {
                    guard pairing != nil, !held, !stopping, pending == nil, scene == nil else { talk.stop(); return }
                    dictationID = id
                    send(.dictation(id))
                }
                if dictationID == id { client.appendTranscript(line) }
            case .commit(let id): if dictationID == id { client.endVoice(cancel:false) }
            case .discard(let id): if dictationID == id { client.endVoice(cancel:true) }
            case .interrupt(let id): if dictationID == id { stop() }
            }
        }
    }
    private var dictationID:UUID?
    var pairing: Pairing?
    var pending: UUID?
    var feedback: Feedback?
    var history = Timeline()
    var status = "连接你的 Mac"
    var scene:String?
    func openScene(_ name:String) {
        guard !sending, scene == name, let url = SceneLink.url(for:name) else { return }
        scene = nil
        feedback = nil
        UIApplication.shared.open(url,options:[:]) { [weak self] ok in
            self?.status = ok ? "已交给快捷指令，请核对米家状态" : "无法打开快捷指令"
        }
    }
    var verifying = false
    var sending = false
    var recording = false
    var held = false
    private var clip: AudioClip?
    private var pumping: Task<Void,Never>?
    private var streaming = false
    private func streamIfReady() {
        guard recording, !sending, !stopping, !streaming, !stopFailed, pending == nil, let clip else { return }
        streaming = true
        send(.live)
        pumping = Task {
            while !Task.isCancelled && streaming {
                client.appendVoice(clip.drain())
                do { try await Task.sleep(for:.milliseconds(80)) } catch { break }
            }
        }
    }
    private let engine = AVAudioEngine()
    private let client = Client()
    private let interruptClient = Client()
    var stopping = false

    private var correction: Data?
    private var stopFailed = false

    // Never submit the next utterance until both the old stream and the stop
    // connection have closed. A late stop must not cancel the replacement.
    private func resumeAfterStop() {
        guard !sending, !stopping, let audio = correction else { return }
        correction = nil
        guard !stopFailed, pending == nil else {
            feedback = nil
            status = "未能确认上一步停止，已丢弃新语音，请核对 Mac"
            return
        }
        send(.audio(audio))
    }

    func stop() {
        guard sending, !stopping, let pairing else { return }
        stopping = true
        stopFailed = false
        interruptClient.send(dictationID.map(Request.interrupt) ?? .stop,to:pairing) { [weak self] response in
            guard let self else { return }
            self.stopping = false
            self.stopFailed = response == nil
            if response == nil && self.sending { self.status = "停止请求未送达，请在 Mac 停止" }
            self.resumeAfterStop()
            self.streamIfReady()
        }
    }
    private var timeout: Task<Void, Never>?

    init() {
        do {
            if let bytes = try PairingStore.load() {
                let pair = try JSONDecoder().decode(Pairing.self,from:bytes)
                guard pair.key.count == 32, pair.port > 0, Pairing.isLAN(pair.host) else {
                    status = "原配对信息无效，请重新扫码"
                    return
                }
                pairing = pair
                status = "已恢复配对，按住说话或输入文字"
            }
        } catch { status = "无法读取配对，请解锁手机后重新扫码" }
    }

    func pair(_ newPair: Pairing) {
        guard !sending, !held, !stopping, scene == nil, pending == nil else { return }
        feedback = nil
        verifying = true
        sending = true
        status = "正在验证 Mac 配对码…"
        client.send(.ping, to:newPair) { [weak self] reply in
            guard let self else { return }
            self.sending = false
            self.verifying = false
            guard reply != nil else {
                self.status = self.client.failure ?? "未能连接，原配对未更改"
                return
            }
            do {
                try PairingStore.save(JSONEncoder().encode(newPair))
                self.history = Timeline()
                self.pairing = newPair
                self.status = "连接成功，按住说话或输入文字"
            } catch { self.status = "未能保存配对，请解锁手机并重新扫码" }
        }
    }

    func begin() {
        guard !held, pairing != nil, !stopping, correction == nil, pending == nil else { return }
        if talk.enabled { talk.stop() }
        held = true
        feedback = nil
        guard AVAudioApplication.shared.recordPermission == .granted else {
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in self.status = granted ? "已授权，请重新按住说话" : "请在设置中允许麦克风" }
            }
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard let audio = AudioClip(format) else { throw CocoaError(.coderInvalidValue) }
            clip = audio
            audio.install(on: input, format: format)
            try engine.start()
            recording = true
            stopFailed = false
            if sending { stop() } else { streamIfReady() }
            status = "实时收音 · 松开确认，上滑取消"
            timeout = Task {
                try? await Task.sleep(for: .seconds(12))
                if !Task.isCancelled {
                    end(cancel: true)
                    held = true  // Do not restart until the same touch ends.
                    status = "超时，已丢弃录音"
                }
            }
        } catch {
            end(cancel: true)
            status = "无法使用麦克风"
        }
    }

    func cancelRecording() {
        correction = nil
        end(cancel:true)
    }

    func end(cancel: Bool) {
        held = false
        timeout?.cancel()
        timeout = nil
        let audio = clip
        if audio != nil {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            clip = nil
        }
        if audio != nil || cancel {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        guard recording else { return }
        recording = false
        if streaming {
            pumping?.cancel()
            pumping = nil
            streaming = false
            let discard = cancel || audio?.finish() == nil
            if !discard, let audio { client.appendVoice(audio.drain()) }
            client.endVoice(cancel:discard)
            status = discard ? "已取消" : "正在核对指令…"
            return
        }
        guard !cancel else { status = "已取消"; return }
        guard let pcm = audio?.finish() else { status = "录音过短或过长"; return }
        if stopping || sending { status = "正在等待上一条指令停止…" }
        correction = pcm
        resumeAfterStop()
    }

    func send(_ request: Request) {
        guard let pairing, !sending, !stopping else { return }
        scene = nil
        sending = true
        feedback = nil
        pending = nil
        switch request {
        case .text(let text), .conversation(let text): history.begin(text)
        case .live, .audio, .dictation: history.begin("语音指令")
        case .confirm: history.begin("确认这一步")
        case .cancel: history.begin("取消这一步")
        case .ping,.stop,.interrupt: break
        }
        status = "正在连接 Mac…"
        client.send(request, to:pairing) { [weak self] update in
            self?.history.update(update)
            self?.feedback = update
            self?.status = update.answer ?? update.message
        } done: { [weak self] reply in
            guard let self else { return }
            if self.streaming {
                self.end(cancel:true)
                self.held = true
            }
            self.sending = false
            self.feedback = reply
            self.status = reply?.answer ?? reply?.message ?? self.client.failure ?? "未收到答复，请检查 Mac 状态"
            self.history.update(reply ?? Feedback(self.status,warning:true))
            self.pending = reply?.pending
            self.scene = reply?.phoneScene
            if case .dictation(let id) = request {
                self.dictationID = nil
                self.talk.replied(reply,for:id)
            }
            if self.recording { self.status = "实时收音 · 松开确认，上滑取消" }
            self.resumeAfterStop()
            self.streamIfReady()
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (Pairing) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    final class Coordinator: DataScannerViewControllerDelegate {
        let found: (Pairing) -> Void
        init(_ found: @escaping (Pairing) -> Void) { self.found = found }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                if let text = code.payloadStringValue,
                   let pair = try? JSONDecoder().decode(Pairing.self, from: Data(text.utf8)),
                   pair.key.count == 32, pair.port != 0, Pairing.isLAN(pair.host) {
                    scanner.stopScanning()
                    found(pair)
                    return
                }
            }
        }
    }
}

@main struct JarvisRemote: App {
    var body: some Scene { WindowGroup { RemoteScreen() } }
}

private struct RemoteScreen: View {
    @State private var phone = Phone()
    @State private var scan = false
    @State private var draft = ""
    @State private var keyboard = false
    @State private var cancelling = false
    @State private var clear = false
    @State private var scanError:String?
    @FocusState private var writing: Bool
    @Environment(\.scenePhase) private var phase
    private var locked: Bool {
        phone.sending || phone.stopping || phone.held || phone.pending != nil || phone.scene != nil
    }
    private var text: String { draft.trimmingCharacters(in:.whitespacesAndNewlines) }

    private func compose(_ value:String? = nil) {
        if let value { draft = value }
        if phone.talk.enabled || !phone.talk.hint.isEmpty { phone.talk.stop() }
        keyboard = true
        writing = true
    }
    private func sendText() {
        guard !text.isEmpty, text.count <= 240, !locked else { return }
        let message = text
        writing = false
        keyboard = false
        draft = ""
        phone.send(.text(message))
    }
    private func scanCode() {
        if phone.talk.enabled { phone.talk.stop() }
        writing = false
        Task {
            guard await AVCaptureDevice.requestAccess(for:.video) else {
                scanError = "请在系统设置中允许「家庭遥控」使用相机。"
                return
            }
            guard DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
                scanError = "相机暂时不可用，请在支持实况文本的 iPhone 上重试。"
                return
            }
            scan = true
        }
    }

    var body: some View {
        VStack(spacing:0) {
            header
            if phone.pairing == nil {
                introduction
                Button(action:scanCode) {
                    Label(phone.verifying ? "正在连接…" : "扫描 Mac 配对码",systemImage:"qrcode.viewfinder")
                        .font(.headline).frame(maxWidth:.infinity).frame(height:60)
                        .background(Palette.aqua,in:Capsule()).foregroundStyle(Palette.ink)
                }.disabled(locked)
                Text("仅需配对一次，之后自动恢复").font(.footnote).foregroundStyle(Palette.subtle).padding(.top,15)
            } else {
                if phone.history.turns.isEmpty { suggestions }
                else { RemoteThread(history:phone.history) }
                controls.padding(.top,12)
            }
        }
        .padding(.horizontal,22).padding(.bottom,12)
        .background {
            ZStack {
                Palette.ink
                RadialGradient(colors:[.cyan.opacity(0.105),.clear],center:UnitPoint(x:0.5,y:0.28),
                               startRadius:0,endRadius:360)
            }.ignoresSafeArea()
        }
        .tint(Palette.aqua).preferredColorScheme(.dark)
        .onChange(of:phase) {
            if phase != .active {
                if phone.talk.enabled && (phase == .background || phone.talk.listening || phone.talk.waiting) {
                    phone.talk.stop()
                }
                if phone.recording || phone.held { phone.cancelRecording() }
                cancelling = false
            }
        }
        .confirmationDialog("清空本机最近的对话记录？",isPresented:$clear,titleVisibility:.visible) {
            Button("清空记录",role:.destructive) {
                phone.history = Timeline()
                phone.feedback = nil
                phone.status = "已配对"
            }
        }
        .alert("无法扫描",isPresented:Binding(get:{scanError != nil},set:{if !$0 { scanError = nil }})) {
            Button("打开设置") { if let url = URL(string:UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
            Button("取消",role:.cancel) {}
        } message: { Text(scanError ?? "") }
        .sheet(isPresented:$scan) {
            NavigationStack {
                Scanner { pair in
                    scan = false
                    draft = ""
                    keyboard = false
                    phone.pair(pair)
                }.navigationTitle("扫描 Mac 配对码").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("取消") { scan = false } }
            }
        }
    }

    private var header: some View {
        HStack(spacing:10) {
            Image(systemName:"waveform").foregroundStyle(Palette.aqua).font(.title2.bold())
            Text("家庭遥控").font(.title3.bold())
            Spacer()
            if phone.pairing != nil {
                HStack(spacing:5) {
                    Circle().fill(Palette.aqua).frame(width:6,height:6)
                    Text("已配对").font(.caption)
                }.foregroundStyle(Palette.subtle)
                Menu {
                    Button(action:scanCode) { Label("重新配对 Mac",systemImage:"qrcode.viewfinder") }.disabled(locked)
                    Toggle("免按键时播报回答",isOn:Binding(get:{ phone.talk.speak },set:{phone.talk.speak = $0}))
                    Button(role:.destructive) { clear = true } label: { Label("清空对话",systemImage:"trash") }
                        .disabled(locked || phone.history.turns.isEmpty)
                } label: { Image(systemName:"ellipsis").frame(width:44,height:44).background(.white.opacity(0.07),in:Circle()) }
                    .accessibilityLabel("遥控设置").foregroundStyle(.white)
            }
        }.frame(minHeight:48).padding(.top,6)
    }

    private var introduction: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing:0) {
                    Spacer(minLength:10)
                    VoiceHalo(active:phone.verifying)
                        .scaleEffect(geo.size.height < 560 ? 0.71 : 1)
                        .frame(height:geo.size.height < 560 ? 190 : 260)
                    Text("连接你的 Mac").font(.largeTitle.bold()).padding(.top,14)
                    Text("用声音控制家里的灯光、影音和应用")
                        .font(.subheadline).foregroundStyle(Palette.subtle).padding(.top,10)
                    Spacer(minLength:28)
                    VStack(alignment:.leading,spacing:21) {
                        instruction("wifi","让 iPhone 和 Mac 连接同一个局域网")
                        instruction("menubar.rectangle","打开 Mac 菜单栏的「家庭助手」")
                        instruction("qrcode","选择「配对 iPhone」，扫描配对码")
                    }.padding(.horizontal,10).padding(.vertical,10)
                    if phone.status != "连接你的 Mac" {
                        Text(phone.status).foregroundStyle(phone.verifying ? Palette.aqua : .orange).font(.callout)
                            .padding(.top,16).multilineTextAlignment(.center)
                    }
                    Spacer(minLength:25)
                }.frame(maxWidth:.infinity,minHeight:geo.size.height)
            }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
        }
    }

    private func instruction(_ symbol:String,_ title:String) -> some View {
        HStack(spacing:14) {
            Image(systemName:symbol).font(.system(size:18,weight:.medium)).foregroundStyle(Palette.aqua).frame(width:26)
            Text(title).font(.callout).fixedSize(horizontal:false,vertical:true)
        }
    }

    private var suggestions: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing:0) {
                    Spacer(minLength:8)
                    VoiceHalo(active:phone.talk.enabled).scaleEffect(geo.size.height < 510 ? 0.53 : 0.89)
                        .frame(height:geo.size.height < 510 ? 140 : 234)
                    Text(phone.talk.enabled ? "我在听" : "想做点什么？").font(.title.bold())
                    Text(phone.talk.enabled ? "说「贾维斯」唤醒，回答后可直接追问" : "按住说话，或选一句试试")
                        .font(.subheadline).foregroundStyle(Palette.subtle).padding(.top,9)
                    Spacer(minLength:24)
                    VStack(spacing:10) {
                        suggestion("lightbulb.fill",.orange,"客厅的灯开着吗")
                        suggestion("play.rectangle.fill",.indigo,"打开腾讯视频，播放三体")
                        suggestion("macwindow",.cyan,"把当前窗口放到左半屏")
                    }.disabled(locked).padding(.bottom,18)
                    Spacer(minLength:4)
                }.frame(maxWidth:.infinity,minHeight:geo.size.height)
            }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
        }
    }

    private func suggestion(_ symbol:String,_ color:Color,_ title:String) -> some View {
        Button { compose(title) } label: {
            HStack(spacing:13) {
                Image(systemName:symbol).foregroundStyle(color).frame(width:25)
                Text(title).foregroundStyle(.white).font(.callout)
                Spacer()
                Image(systemName:"arrow.up.left").font(.footnote).foregroundStyle(Palette.subtle)
            }.padding(.horizontal,17).padding(.vertical,15).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:17))
        }.buttonStyle(.plain).accessibilityHint("填入输入框，可编辑后发送")
    }

    @ViewBuilder private var controls: some View {
        VStack(spacing:11) {
            if let name = phone.scene, !phone.sending {
                decision("运行「" + name + "」",approve:{ phone.openScene(name) },cancel:{
                    phone.scene = nil; phone.feedback = nil; phone.status = "已取消"
                })
            } else if let id = phone.pending {
                decision("确认执行",approve:{ phone.send(.confirm(id)) },cancel:{ phone.send(.cancel(id)) })
            } else if phone.verifying {
                ProgressView("正在验证配对…")
            } else {
                if phone.recording {
                    HStack(spacing:7) {
                        Image(systemName:cancelling ? "xmark.circle" : "waveform")
                            .symbolEffect(.variableColor.iterative,isActive:!cancelling)
                        Text(cancelling ? "松开取消" : "松开发送 · 上滑取消")
                    }.foregroundStyle(cancelling ? Color.orange : Palette.aqua).font(.subheadline.weight(.medium))
                } else if phone.sending {
                    Button { phone.stop() } label: {
                        Label(phone.stopping ? "正在停止…" : "停止当前任务",systemImage:"stop.circle.fill")
                            .font(.callout.bold()).frame(minHeight:44).padding(.horizontal,16)
                            .background(.red.opacity(0.14),in:Capsule()).foregroundStyle(.red)
                    }.disabled(phone.stopping)
                    if phone.status.contains("未送达") { Text(phone.status).foregroundStyle(.orange) }
                } else if !phone.talk.hint.isEmpty {
                    Text(phone.talk.hint).font(.footnote).foregroundStyle(phone.talk.enabled ? Palette.aqua : .orange)
                } else if phone.feedback == nil && !["已配对","连接成功，按住说话或输入文字","已恢复配对，按住说话或输入文字"].contains(phone.status) {
                    Text(phone.status).font(.footnote).foregroundStyle(Palette.subtle)
                }
                if keyboard && !phone.sending {
                    textBar
                } else {
                    HStack(spacing:12) {
                        Button { compose() } label: {
                            icon("keyboard",active:!draft.isEmpty)
                        }.accessibilityLabel("输入文字").disabled(locked)
                        holdButton
                        Button { Task { await phone.toggleTalk() } } label: {
                            icon(phone.talk.enabled ? "waveform.circle.fill" : "waveform",active:phone.talk.enabled)
                        }.accessibilityLabel(phone.talk.enabled ? "关闭免按键" : "开启免按键")
                            .disabled(!phone.talk.enabled && locked)
                    }.buttonStyle(.plain)
                    HStack {
                        Text("键盘").frame(width:50)
                        Spacer()
                        Text(phone.talk.enabled ? "免按键中" : "免按键").frame(width:55)
                    }.font(.caption).foregroundStyle(Palette.subtle)
                }
            }
        }.multilineTextAlignment(.center)
    }

    private var textBar: some View {
        HStack(alignment:.bottom,spacing:10) {
            Button { keyboard = false; writing = false } label: { icon("mic.fill") }.accessibilityLabel("切换到按住说话")
            TextField("输入指令",text:$draft,axis:.vertical)
                .lineLimit(1...4).focused($writing).multilineTextAlignment(.leading)
                .padding(.vertical,13).padding(.leading,16)
                .onSubmit(sendText).submitLabel(.send)
                .overlay(alignment:.topTrailing) {
                    if draft.count > 220 { Text("\(draft.count)/240").font(.caption2).foregroundStyle(.orange).offset(y:-17) }
                }
                .padding(.trailing,10).background(Palette.panel,in:RoundedRectangle(cornerRadius:23))
            Button(action:sendText) { icon("arrow.up",active:!text.isEmpty && text.count <= 240) }
                .disabled(locked || text.isEmpty || text.count > 240).accessibilityLabel("发送")
        }.onAppear { writing = true }
    }
    private func icon(_ name:String,active:Bool = false) -> some View {
        Image(systemName:name).font(.title3.weight(.medium)).frame(width:50,height:50)
            .foregroundStyle(active ? Palette.ink : Color.white)
            .background(active ? Palette.aqua : Palette.panel,in:Circle())
    }
    private var holdButton: some View {
        Label(phone.recording ? (cancelling ? "松开取消" : "正在听") : phone.sending ? "按住改口" : "按住说话",
              systemImage:phone.recording ? "waveform" : "mic.fill")
            .font(.headline).foregroundStyle(Palette.ink).frame(maxWidth:.infinity,minHeight:58)
            .background(cancelling ? Color.orange : Palette.aqua,in:Capsule())
            .contentShape(Capsule()).accessibilityAddTraits(.isButton)
            .accessibilityHint(phone.recording ? "双击发送，或使用取消录音操作" : "双击开始录音，再次双击发送")
            .accessibilityAction {
                if phone.held { phone.end(cancel:false) } else { phone.begin() }
            }
            .accessibilityAction(named:"取消录音") { phone.cancelRecording() }
            .gesture(DragGesture(minimumDistance:0,coordinateSpace:.global)
                .onChanged { value in
                    if !phone.held { phone.begin() }
                    cancelling = phone.recording && value.translation.height < -65
                }
                .onEnded { value in
                    phone.end(cancel:value.translation.height < -65)
                    cancelling = false
                })
            .sensoryFeedback(.impact(weight:.light),trigger:phone.recording)
            .sensoryFeedback(.selection,trigger:cancelling)
    }
    private func decision(_ title:String,approve:@escaping ()->Void,cancel:@escaping ()->Void) -> some View {
        HStack(spacing:12) {
            Button("取消",action:cancel).frame(minWidth:72,minHeight:50)
            Button(action:approve) {
                Text(title).font(.headline).frame(maxWidth:.infinity,minHeight:52)
                    .background(Palette.aqua,in:Capsule()).foregroundStyle(Palette.ink)
            }
        }.disabled(phone.sending || phone.stopping)
    }
}
