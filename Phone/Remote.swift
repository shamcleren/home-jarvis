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
        pending = nil
        feedback = nil
        guard !sending else { return }
        scene = nil
        sending = true
        status = "正在验证 Mac 配对码…"
        client.send(.ping, to:newPair) { [weak self] reply in
            guard let self else { return }
            self.sending = false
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
    @State private var phone = Phone()
    @State private var scan = false
    @State private var draft = ""
    @FocusState private var writing: Bool

    private func sendText() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 240, !phone.sending, !phone.stopping, !phone.held, phone.pending == nil else { return }
        writing = false
        draft = ""
        if phone.talk.enabled { phone.talk.stop() }
        phone.send(.text(value))
    }
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 14) {
                HStack {
                    Label("家庭遥控",systemImage:"waveform.circle.fill").font(.title2.bold())
                    Spacer()
                    if phone.pairing != nil { Text("已配对").font(.caption).foregroundStyle(.mint) }
                    if !phone.history.turns.isEmpty {
                        Button("清空") { phone.history = Timeline() }.font(.caption)
                            .disabled(phone.sending || phone.pending != nil)
                    }
                }
                if phone.pairing != nil {
                    HStack {
                        if phone.talk.enabled {
                            Button { phone.talk.speak.toggle() } label: {
                                Image(systemName: phone.talk.speak ? "speaker.wave.2.fill" : "speaker.slash")
                            }.accessibilityLabel(phone.talk.speak ? "关闭回答播报" : "开启回答播报")
                        }
                        Button(phone.talk.enabled ? "关闭免按键" : "免按键") {
                            Task { await phone.toggleTalk() }
                        }.buttonStyle(.bordered).tint(phone.talk.enabled ? .orange : .mint)
                            .disabled(!phone.talk.enabled && (phone.held || phone.sending || phone.stopping || phone.pending != nil || phone.scene != nil))
                        Text(phone.talk.hint.isEmpty ? "前台听「贾维斯」 · 仅设备端听写" : phone.talk.hint)
                            .font(.caption).lineLimit(2).frame(maxWidth:.infinity,alignment:.leading)
                    }
                }
                if phone.pairing == nil {
                    VStack(spacing:22) {
                        Image(systemName:"desktopcomputer").font(.system(size:54,weight:.light))
                            .foregroundStyle(.mint)
                        Text(phone.status).font(.title2.bold()).multilineTextAlignment(.center)
                        VStack(alignment:.leading,spacing:18) {
                            Label("让手机和 Mac 接入同一家庭网络。",systemImage:"wifi")
                            Label("在 Mac 菜单栏打开「家庭助手」，选择「配对 iPhone」。",systemImage:"waveform.circle")
                            Label("扫描配对码并允许本地网络访问。下次打开会自动恢复配对。",systemImage:"qrcode.viewfinder")
                        }.labelStyle(.titleAndIcon).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                            .padding(20).background(.quaternary,in:RoundedRectangle(cornerRadius:22))
                    }.frame(maxHeight:.infinity)
                } else if phone.history.turns.isEmpty {
                    VStack(spacing:12) {
                        Image(systemName:"waveform")
                            .font(.largeTitle).foregroundStyle(.mint)
                        Text(phone.status).multilineTextAlignment(.center)
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    ConversationList(phone.history).padding(.horizontal,-14)
                    if !phone.sending && (phone.feedback == nil || phone.recording) && phone.status != phone.history.turns.last?.answer {
                        Text(phone.status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let name = phone.scene, !phone.sending {
                    Button("确认运行快捷指令「" + name + "」") { phone.openScene(name) }.buttonStyle(.borderedProminent)
                    Button("取消") { phone.scene = nil; phone.feedback = nil; phone.status = "已取消" }
                }
                if phone.sending && !phone.recording {
                    Button { phone.stop() } label: {
                        Label(phone.stopping ? "正在停止…" : "停止当前任务",systemImage:"stop.circle.fill")
                            .frame(maxWidth:.infinity).padding(.vertical,6)
                    }.buttonStyle(.borderedProminent).tint(.red).disabled(phone.stopping)
                    if phone.status.contains("未送达") { Text(phone.status).foregroundStyle(.orange) }
                } else if let id = phone.pending {
                    Button("确认执行上方操作") { phone.send(.confirm(id)) }.buttonStyle(.borderedProminent)
                    Button("取消", role: .cancel) { phone.send(.cancel(id)) }
                }
                if phone.pairing != nil && phone.pending == nil && phone.scene == nil {
                    if !writing && (!phone.talk.enabled || phone.sending) {
                    ZStack {
                        Circle().fill(phone.recording ? Color.red : Color.mint)
                        VStack(spacing: 14) {
                            Image(systemName: phone.recording ? "waveform" : "mic.fill").font(.system(size: 38))
                            Text(phone.recording ? "松开确认" : phone.sending ? "按住改口" : "按住说话").font(.headline)
                        }.foregroundStyle(.black)
                    }.frame(width: 120, height: 120).contentShape(Circle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in phone.begin() }
                        .onEnded { event in phone.end(cancel: event.translation.height < -65) })
                    }
                    HStack {
                        TextField("也可以输入一句话", text: $draft)
                            .focused($writing).onSubmit(sendText).submitLabel(.send)
                            .textFieldStyle(.roundedBorder)
                        Button("发送", action: sendText)
                            .disabled(draft.isEmpty || draft.count > 240)
                    }.disabled(phone.sending || phone.held || phone.stopping)
                }
                Button {
                    if phone.talk.enabled { phone.talk.stop() }
                    Task {
                        guard await AVCaptureDevice.requestAccess(for: .video),
                              DataScannerViewController.isSupported, DataScannerViewController.isAvailable
                        else { phone.status = "请允许相机并使用支持实况文本的 iPhone"; return }
                        scan = true
                    }
                } label: {
                    if phone.pairing == nil {
                        Label("扫描 Mac 配对码",systemImage:"qrcode.viewfinder").font(.headline)
                            .frame(maxWidth:.infinity).padding(.vertical,15)
                            .background(Color.mint,in:Capsule()).foregroundStyle(.black)
                    } else { Text("重新扫码配对") }
                }.disabled(phone.sending || phone.held || phone.stopping)
                Text(phone.pairing == nil ? "配对后可开启免按键，说「贾维斯」唤醒。" :
                     phone.talk.enabled ? "回答后 8 秒内可追问 · 说「结束对话」退出" :
                     phone.recording ? "已实时传到 Mac · 上滑取消 · 可能提前打开播放器" : "按住即传至 Mac，松开后由所选模型理解指令。")
                    .font(.caption2).foregroundStyle(.secondary)
            }.padding(20).preferredColorScheme(.dark)
            .onChange(of: phase) {
                if phase != .active {
                    if phone.talk.enabled && (phase == .background || phone.talk.listening || phone.talk.waiting) {
                        phone.talk.stop()
                    }
                    if phone.recording || phone.held { phone.cancelRecording() }
                }
            }
            .sheet(isPresented: $scan) {
                Scanner { pair in
                    phone.pair(pair)
                    draft = ""
                    scan = false
                }
            }
        }
    }
}
