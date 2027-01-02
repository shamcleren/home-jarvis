import AVFoundation
import PhotosUI
import SwiftUI
import VisionKit

@MainActor @Observable private final class Phone {
    let talk = HandsFree()
    let voice = VoiceEngine()
    let persistent = PersistentClient()

    private static let deviceIDKey = "jarvis.phone.deviceID"

    private let client = Client()
    private let interruptClient = Client()
    let deviceID: String

    private var dictationID: UUID?
    private var handsFreeTurnID: UUID?
    private var handsFreeDraftText = ""
    private var handsFreeWaitingForPlaybackEnd = false
    private var turn = PhoneTurnState()
    private var activeTurnID: UUID? { turn.activeTurnID }
    private var timeout: Task<Void, Never>?
    private var commitTimeout: Task<Void, Never>?
    private var imageDeliveryTimeout: Task<Void, Never>?
    private var pendingImageDelivery: (turnID: UUID, callback: (SketchDeliveryState) -> Void)?
    private var wasConnected = false

    var pairing: Pairing?
    var pending: UUID?
    var feedback: Feedback?
    var history = Timeline()
    var status = "连接你的 Mac"
    var scene: String?

    var verifying = false
    var sending = false
    var recording: Bool { turn.recording }
    var held = false
    var stopping = false

    // Realtime & local voice persistent state
    var connectionState: PersistentClient.State = .disconnected
    var activeRoute: PersistentClient.Route = .lan
    var realtimeEnabled = false
    var localVoiceEnabled = false
    var realtimeModelName = ""
    var errorHint: String?
    var speaking = false
    var audioLevel: Float = 0
    var voiceMuted: Bool = UserDefaults.standard.bool(forKey: "jarvis.phone.voiceMuted") {
        didSet {
            UserDefaults.standard.set(voiceMuted, forKey: "jarvis.phone.voiceMuted")
            voice.setMuted(voiceMuted)
        }
    }

    init() {
        if let savedID = UserDefaults.standard.string(forKey: Self.deviceIDKey), !savedID.isEmpty {
            self.deviceID = savedID
        } else {
            let generated = UUID().uuidString
            UserDefaults.standard.set(generated, forKey: Self.deviceIDKey)
            self.deviceID = generated
        }

        voice.setMuted(voiceMuted)
        voice.setCallbacks(
            onAudioChunk: { [persistent] pcm in
                persistent.sendAudioUp(pcm)
            },
            onLevel: { [weak self] level in
                self?.audioLevel = level
            },
            onSpeakingChanged: { [weak self] isSpeaking in
                guard let self else { return }
                self.speaking = isSpeaking
                if self.talk.enabled && self.talk.externalPlayback {
                    if isSpeaking {
                        self.talk.beginExternalPlayback()
                    } else if self.handsFreeWaitingForPlaybackEnd {
                        self.handsFreeWaitingForPlaybackEnd = false
                        self.handsFreeTurnID = nil
                        self.voice.coolDown()
                        self.talk.finishExternalTurn(followUp: true)
                    }
                }
            }
        )

        // Use the connection-checked, ordered delivery path for untagged PCM.
        persistent.onAudioDown = { [weak self] pcm in
            guard let self, self.turn.acceptsPlayback else { return }
            self.voice.enqueuePlayback(pcm)
        }
        persistent.onStateChange = { [weak self] state in
            guard let self else { return }
            let previouslyConnected = self.wasConnected
            self.connectionState = state
            if state == .connected {
                self.wasConnected = true
                self.errorHint = nil
                self.sendIdentify(for: self.pairing)
                if self.status.contains("重连") || self.status.contains("断开") || self.status.contains("连接") {
                    self.status = self.connectedStatusLine()
                }
            } else if state == .disconnected {
                self.wasConnected = false
                let message = self.persistent.lastError ?? "与 Mac 断开连接，正在重连…"
                if previouslyConnected && self.recording {
                    self.cancelRecording()
                    self.errorHint = message
                    self.status = message
                } else if previouslyConnected && self.sending {
                    self.commitTimeout?.cancel()
                    self.commitTimeout = nil
                    self.failPendingImageDelivery(message)
                    self.sending = false
                    if let id = self.activeTurnID {
                        self.history.finishTurn(id: id, feedback: Feedback(message, warning: true))
                        self.turn = PhoneTurnState()
                    }
                    if self.talk.enabled && self.talk.externalPlayback {
                        self.handsFreeTurnID = nil
                        self.handsFreeWaitingForPlaybackEnd = false
                        self.voice.coolDown()
                        self.talk.stop("连接中断，免按键已关闭")
                    }
                    self.errorHint = message
                    self.status = message
                }
            }
        }
        persistent.onRouteChange = { [weak self] route in
            guard let self else { return }
            self.activeRoute = route
            if self.sending && self.connectionState != .connected {
                self.status = route == .remote ? "正在切换远程连接并发送…" : "正在连接 Mac 并发送…"
            } else if self.connectionState == .connecting {
                self.status = route == .remote ? "正在通过远程地址连接 Mac…" : "正在连接家中 Mac…"
            }
        }
        persistent.onEvent = { [weak self] event in
            self?.handleStreamEvent(event)
        }

        do {
            if let bytes = try PairingStore.load() {
                let pair = try JSONDecoder().decode(Pairing.self, from: bytes)
                let hostOK = Pairing.isLAN(pair.host) || pair.remoteHost.map(Pairing.isValidRemoteHost) == true
                guard pair.key.count == 32, pair.port > 0, hostOK else {
                    status = "原配对信息无效，请重新扫码"
                    return
                }
                pairing = pair
                status = "已恢复配对，按住流光云团说话"
                persistent.connect(to: pair)
            }
        } catch {
            status = "无法读取配对，请解锁手机后重新扫码"
        }
    }

    private func sendIdentify(for pair: Pairing?) {
        persistent.sendControl(.identify(memberName: pair?.memberName, deviceID: deviceID), queueIfConnecting: true)
    }

    private var canUseUnifiedHandsFree: Bool {
        connectionState == .connected && (realtimeEnabled || localVoiceEnabled)
    }

    private func connectedStatusLine() -> String {
        if realtimeEnabled {
            return realtimeModelName.isEmpty ? "已连接 · 实时语音" : "已连接 · \(realtimeModelName)"
        }
        if localVoiceEnabled {
            return realtimeModelName.isEmpty ? "已连接 · 本地语音" : "已连接 · 本地语音 · \(realtimeModelName)"
        }
        return "已连接 Mac，按住流光云团说话"
    }

    func onSceneActive() {
        guard pairing != nil else { return }
        persistent.resumeFromBackground()
        if !talk.enabled {
            voice.warmUp()
        }
    }

    func onSceneInactive(background: Bool) {
        if talk.enabled && (background || talk.listening || talk.waiting) {
            talk.stop()
        }
        if recording || held {
            cancelRecording()
        }
        if background {
            persistent.suspendForBackground()
            voice.coolDown()
        }
    }

    func toggleTalk() async {
        if talk.enabled {
            if talk.externalPlayback && (handsFreeTurnID != nil || sending || speaking) {
                voice.interruptPlayback()
                if connectionState == .connected {
                    persistent.sendControl(.interrupt)
                }
                sending = false
                turn.stop()
            }
            handsFreeTurnID = nil
            handsFreeDraftText = ""
            handsFreeWaitingForPlaybackEnd = false
            talk.stop()
            talk.externalPlayback = false
            voice.warmUp()
            return
        }
        guard pairing != nil, !held, !sending, !stopping, pending == nil, scene == nil else { return }
        let useUnified = canUseUnifiedHandsFree
        talk.externalPlayback = useUnified
        handsFreeTurnID = nil
        handsFreeDraftText = ""
        handsFreeWaitingForPlaybackEnd = false
        voice.coolDown()
        await talk.start { [weak self] event in
            guard let self else { return }
            if self.talk.externalPlayback {
                switch event {
                case .draft(let id, let line):
                    self.handsFreeTurnID = id
                    self.handsFreeDraftText = line
                case .commit(let id):
                    guard self.handsFreeTurnID == id else { return }
                    let text = self.handsFreeDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.handsFreeDraftText = ""
                    guard !text.isEmpty else {
                        self.handsFreeTurnID = nil
                        self.talk.finishExternalTurn(followUp: true)
                        return
                    }
                    guard self.canUseUnifiedHandsFree else {
                        self.handsFreeTurnID = nil
                        self.talk.stop("连接中断，免按键已关闭")
                        return
                    }
                    self.errorHint = nil
                    self.scene = nil
                    self.pending = nil
                    self.feedback = nil
                    self.handsFreeWaitingForPlaybackEnd = false
                    self.turn.begin(id, recording: false)
                    self.sending = true
                    self.history.beginTurn(id: id, request: text, stage: "我想想…", activity: .thinking)
                    let wantVoice = self.talk.speak && !self.voiceMuted
                    if wantVoice {
                        self.voice.warmUp()
                    }
                    self.persistent.sendControl(.textTurn(turnID: id, text: text, speakReply: wantVoice))
                    self.status = "我想想…"
                case .discard(let id):
                    if self.handsFreeTurnID == id {
                        self.handsFreeTurnID = nil
                        self.handsFreeDraftText = ""
                    }
                case .interrupt(let id):
                    if self.handsFreeTurnID == id { self.stop() }
                }
                return
            }
            switch event {
            case .draft(let id, let line):
                if !sending {
                    guard pairing != nil, !held, !stopping, pending == nil, scene == nil else { talk.stop(); return }
                    dictationID = id
                    sendLegacy(.dictation(id))
                }
                if dictationID == id { client.appendTranscript(line) }
            case .commit(let id): if dictationID == id { client.endVoice(cancel: false) }
            case .discard(let id): if dictationID == id { client.endVoice(cancel: true) }
            case .interrupt(let id): if dictationID == id { stop() }
            }
        }
    }

    func openScene(_ name: String) {
        guard !sending, scene == name, let url = SceneLink.url(for: name) else { return }
        scene = nil
        feedback = nil
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            self?.status = ok ? "已交给快捷指令，请核对米家状态" : "无法打开快捷指令"
        }
    }

    func pair(_ newPair: Pairing) {
        guard !sending, !held, !stopping, scene == nil, pending == nil else { return }
        feedback = nil
        verifying = true
        sending = true
        status = "正在验证 Mac 配对码…"
        client.send(.ping, to: newPair) { [weak self] reply in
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
                self.status = "连接成功，按住流光云团说话"
                self.persistent.connect(to: newPair)
                self.sendIdentify(for: newPair)
                self.voice.warmUp()
            } catch {
                self.status = "未能保存配对，请解锁手机并重新扫码"
            }
        }
    }

    /// Zero-latency push-to-talk start: opens pre-warmed audio gate immediately (<1 ms) even while link handshakes.
    func begin() {
        guard !held, pairing != nil, !stopping, pending == nil else { return }
        voice.interruptPlayback()
        if talk.enabled { talk.stop() }
        held = true
        feedback = nil
        scene = nil
        errorHint = nil

        guard AVAudioApplication.shared.recordPermission == .granted else {
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in
                    self.held = false
                    self.status = granted ? "已授权，请重新按住云团说话" : "请在设置中允许麦克风"
                    if granted { self.voice.warmUp() }
                }
            }
            return
        }

        // Kick off connection if disconnected, without ever cancelling an in-flight handshake.
        if connectionState == .disconnected {
            persistent.resumeFromBackground()
        }

        let turnID = UUID()
        if let oldID = activeTurnID {
            history.finishTurn(id: oldID, feedback: Feedback("已打断", warning: true))
        }
        turn.begin(turnID, recording: true)
        commitTimeout?.cancel()
        commitTimeout = nil
        sending = false
        history.beginTurn(id: turnID, request: "正在听…", stage: "我在听…", activity: .listening)
        persistent.sendControl(.startTalk(turnID: turnID), queueIfConnecting: true)
        voice.startCapture()
        if connectionState == .connected {
            status = (localVoiceEnabled && !realtimeEnabled)
                ? "本地语音收音 · 松开发送，上滑取消"
                : "实时收音 · 松开发送，上滑取消"
        } else {
            status = "正在连接 Mac，继续说话即可…"
        }

        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.recording, self.activeTurnID == turnID else { return }
            self.end(cancel: false)
            self.held = true
        }
    }

    func cancelRecording() {
        end(cancel: true)
    }

    func end(cancel: Bool) {
        if cancel { voice.interruptPlayback() }
        held = false
        timeout?.cancel()
        timeout = nil
        guard let turnID = activeTurnID, let control = turn.end(cancel: cancel) else { return }
        voice.stopCapture(flush: !cancel)
        persistent.sendControl(control, queueIfConnecting: true)
        if cancel {
            commitTimeout?.cancel()
            commitTimeout = nil
            history.finishTurn(id: turnID, feedback: Feedback("已取消", warning: true))
            status = "已取消"
        } else {
            sending = true
            history.recordToolStatus(id: turnID, label: "我想想…", activity: .thinking, completed: false)
            status = connectionState == .connected
                ? "我想想…"
                : (activeRoute == .remote ? "正在切换远程连接并发送…" : "正在连接 Mac 并发送…")
            if connectionState != .connected {
                commitTimeout?.cancel()
                commitTimeout = Task { @MainActor [weak self] in
                    // Exceeds LAN 1.5s + remote 5s + TLS handshake + path debounce budget (>= 10s).
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    guard let self, self.sending, self.activeTurnID == turnID, self.connectionState != .connected else { return }
                    self.sending = false
                    self.turn = PhoneTurnState()
                    let msg = self.persistent.lastError ?? "暂时连不上 Mac，请检查局域网、Tailscale 远程网络和 Mac 端是否运行"
                    self.history.finishTurn(id: turnID, feedback: Feedback(msg, warning: true))
                    self.status = msg
                }
            }
        }
    }

    func stop() {
        if recording { cancelRecording(); return }
        voice.interruptPlayback()
        if connectionState == .connected {
            sending = false
            stopping = false
            persistent.sendControl(.interrupt)
            if let id = activeTurnID {
                history.finishTurn(id: id, feedback: Feedback("已打断", warning: true))
            }
            turn.stop()
            status = "已打断"
            if talk.enabled && talk.externalPlayback {
                handsFreeTurnID = nil
                handsFreeWaitingForPlaybackEnd = false
                voice.coolDown()
                talk.finishExternalTurn(followUp: true)
            }
            return
        }
        guard sending, !stopping, let pairing else { return }
        stopping = true
        interruptClient.send(dictationID.map(Request.interrupt) ?? .stop, to: pairing) { [weak self] response in
            guard let self else { return }
            self.stopping = false
            if response == nil && self.sending { self.status = "停止请求未送达，请在 Mac 停止" }
        }
    }

    func sendText(_ text: String) {
        guard pairing != nil, !sending, !stopping else { return }
        errorHint = nil
        if connectionState == .connected {
            voice.interruptPlayback()
            scene = nil
            pending = nil
            feedback = nil
            let turnID = UUID()
            turn.begin(turnID, recording: false)
            sending = true
            history.beginTurn(id: turnID, request: text, stage: "我想想…", activity: .thinking)
            persistent.sendControl(.textTurn(turnID: turnID, text: text))
            status = "我想想…"
        } else {
            sendLegacy(.text(text))
        }
    }

    func sendImageQuestion(
        _ question: String,
        jpeg: Data,
        onDeliveryChange: ((SketchDeliveryState) -> Void)? = nil
    ) {
        guard pairing != nil else {
            onDeliveryChange?(.failed("尚未配对 Mac，请先扫码配对后再发送。"))
            return
        }
        guard !jpeg.isEmpty else {
            onDeliveryChange?(.failed("图片合成结果为空，请重试。"))
            return
        }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = trimmed.isEmpty ? "请帮我看看这张图里有什么关键信息。" : String(trimmed.prefix(240))
        errorHint = nil
        // Cleanly release any stopping/recording voice state so the sketch frame is NEVER silently swallowed.
        if recording { cancelRecording() }
        if stopping { stopping = false }
        voice.interruptPlayback()
        scene = nil
        pending = nil
        feedback = nil

        onDeliveryChange?(.sending)

        if connectionState == .connected {
            let turnID = UUID()
            turn.begin(turnID, recording: false)
            sending = true
            history.beginTurn(id: turnID, request: "[图片] " + prompt, stage: "正在发送涂鸦/图片到 Mac…", activity: .looking)
            if let onDeliveryChange {
                imageDeliveryTimeout?.cancel()
                pendingImageDelivery = (turnID: turnID, callback: onDeliveryChange)
                imageDeliveryTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard let self, self.pendingImageDelivery?.turnID == turnID else { return }
                    self.failPendingImageDelivery("发送超时，未收到 Mac 回执，请点重试发送。")
                }
            }
            persistent.sendControl(.imageTurn(turnID: turnID, question: prompt, jpeg: jpeg))
            status = "正在发送涂鸦/图片到 Mac…"
        } else {
            sendLegacyImageQuestion(prompt: prompt, jpeg: jpeg, onDeliveryChange: onDeliveryChange)
        }
    }

    private func acknowledgePendingImageDelivery(for turnID: UUID) {
        guard let pending = pendingImageDelivery, pending.turnID == turnID else { return }
        imageDeliveryTimeout?.cancel()
        imageDeliveryTimeout = nil
        pendingImageDelivery = nil
        pending.callback(.delivered)
    }

    private func failPendingImageDelivery(_ reason: String) {
        guard let pending = pendingImageDelivery else { return }
        imageDeliveryTimeout?.cancel()
        imageDeliveryTimeout = nil
        pendingImageDelivery = nil
        pending.callback(.failed(reason))
    }

    private func sendLegacyImageQuestion(
        prompt: String,
        jpeg: Data,
        onDeliveryChange: ((SketchDeliveryState) -> Void)?
    ) {
        guard let pairing else {
            onDeliveryChange?(.failed("尚未配对 Mac。"))
            return
        }
        scene = nil
        sending = true
        feedback = nil
        pending = nil
        history.begin("[图片] " + prompt)
        status = "正在连接 Mac 发送涂鸦…"
        client.send(.imageQuestion(question: prompt, jpeg: jpeg), to: pairing) { [weak self] update in
            self?.history.update(update)
            self?.feedback = update
            self?.status = update.answer ?? update.message
        } done: { [weak self] reply in
            guard let self else { return }
            self.sending = false
            self.feedback = reply
            if let reply {
                self.status = reply.answer ?? reply.message
                self.history.update(reply)
                self.pending = reply.pending
                self.scene = reply.phoneScene
                if reply.warning == true {
                    onDeliveryChange?(.failed(reply.answer ?? reply.message))
                } else {
                    onDeliveryChange?(.delivered)
                }
            } else {
                let err = self.client.failure ?? "未收到 Mac 答复，请检查连接后重试。"
                self.status = err
                self.history.update(Feedback(err, warning: true))
                onDeliveryChange?(.failed(err))
            }
        }
    }

    func confirmPending(_ id: UUID) {
        pending = nil
        if connectionState == .connected {
            sending = true
            persistent.sendControl(.confirm(id: id))
        } else {
            sendLegacy(.confirm(id))
        }
    }

    func cancelPending(_ id: UUID) {
        pending = nil
        if connectionState == .connected {
            sending = true
            persistent.sendControl(.cancelPending(id: id))
        } else {
            sendLegacy(.cancel(id))
        }
    }

    private func handleStreamEvent(_ event: StreamEvent) {
        switch event {
        case .pong:
            break

        case .ready(let model, let enabled, let localVoice):
            if activeTurnID == nil { turn = PhoneTurnState() }
            realtimeModelName = model
            realtimeEnabled = enabled
            localVoiceEnabled = localVoice
            errorHint = nil
            if !recording && !sending {
                if enabled {
                    status = "已连接 · \(model)"
                } else if localVoice {
                    status = "已连接 · 本地语音 · \(model)"
                } else {
                    status = "已连接 Mac（文字模式）"
                }
            }

        case .userTranscript(let turnID, let text, _):
            history.updateUserTranscript(id: turnID, text: text)

        case .assistantTranscriptDelta(let turnID, let delta):
            guard activeTurnID == nil || activeTurnID == turnID else { return }
            if history.turns.firstIndex(where: { $0.id == turnID }) == nil {
                history.beginTurn(id: turnID, request: "后台任务结果", stage: "播报中…", activity: .acting)
                turn.begin(turnID, recording: false)
            }
            turn.acknowledge(turnID)
            history.appendAssistantDelta(id: turnID, delta: delta)

        case .assistantAudioDone(let turnID):
            guard activeTurnID == turnID else { return }
            voice.markPlaybackStreamDone()

        case .toolStatus(let turnID, let label, let activity, let completed, let observing):
            guard activeTurnID == nil || activeTurnID == turnID else { return }
            turn.acknowledge(turnID)
            acknowledgePendingImageDelivery(for: turnID)
            if history.turns.firstIndex(where: { $0.id == turnID }) == nil {
                history.beginTurn(id: turnID, request: "后台任务", stage: label, activity: activity)
            }
            history.recordToolStatus(id: turnID, label: label, activity: activity, completed: completed, observing: observing)
            status = label

        case .mediaAttachment(let turnID, let attachment):
            guard activeTurnID == nil || activeTurnID == turnID else { return }
            turn.acknowledge(turnID)
            history.appendAttachment(id: turnID, attachment: attachment)

        case .turnDone(let turnID, let reply):
            guard activeTurnID == nil || activeTurnID == turnID else { return }
            if reply.warning == true {
                failPendingImageDelivery(reply.answer ?? reply.message)
            } else {
                acknowledgePendingImageDelivery(for: turnID)
            }
            if recording { voice.stopCapture(flush: false) }
            commitTimeout?.cancel()
            commitTimeout = nil
            turn = PhoneTurnState()
            sending = false
            feedback = reply
            pending = reply.pending
            if let ps = reply.phoneScene { scene = ps }
            history.finishTurn(id: turnID, feedback: reply)
            voice.markPlaybackStreamDone()
            let finalText = reply.answer ?? reply.message
            errorHint = reply.warning == true ? finalText : nil
            status = finalText
            if talk.enabled && talk.externalPlayback && handsFreeTurnID == turnID {
                if reply.pending != nil || reply.phoneScene != nil {
                    handsFreeTurnID = nil
                    handsFreeWaitingForPlaybackEnd = false
                    voice.coolDown()
                    talk.stop("操作待确认或已中断，免按键已关闭")
                } else if speaking {
                    handsFreeWaitingForPlaybackEnd = true
                } else {
                    handsFreeTurnID = nil
                    handsFreeWaitingForPlaybackEnd = false
                    voice.coolDown()
                    talk.finishExternalTurn(followUp: true)
                }
            }

        case .pending(let id, let summary):
            guard !recording else { return }
            pending = id
            status = summary

        case .phoneScene(let name):
            guard !recording else { return }
            scene = name

        case .interrupted(let turnID):
            let wasRecording = recording
            let disposition = turn.interrupt(turnID: turnID)
            guard disposition != .ignore else { return }
            voice.interruptPlayback()
            guard disposition == .finish, let turnID else { return }
            if wasRecording {
                voice.stopCapture(flush: false)
                timeout?.cancel()
                timeout = nil
                held = false
            }
            commitTimeout?.cancel()
            commitTimeout = nil
            sending = false
            errorHint = nil
            history.finishTurn(id: turnID, feedback: Feedback("已打断", warning: true))
            status = "已打断"
            if talk.enabled && talk.externalPlayback && handsFreeTurnID == turnID {
                handsFreeTurnID = nil
                handsFreeWaitingForPlaybackEnd = false
                voice.coolDown()
                talk.finishExternalTurn(followUp: true)
            }

        case .error(let message):
            guard !recording else { return }
            commitTimeout?.cancel()
            commitTimeout = nil
            failPendingImageDelivery(message)
            sending = false
            errorHint = message
            status = message
            if talk.enabled && talk.externalPlayback && handsFreeTurnID != nil {
                handsFreeTurnID = nil
                handsFreeWaitingForPlaybackEnd = false
                voice.coolDown()
                talk.stop("请求异常，免按键已关闭")
            }
        }
    }

    private func sendLegacy(_ request: Request) {
        guard let pairing, !sending, !stopping else { return }
        scene = nil
        sending = true
        feedback = nil
        pending = nil
        switch request {
        case .text(let text), .conversation(let text): history.begin(text)
        case .imageQuestion(let question, _): history.begin("[图片] " + question)
        case .live, .audio, .dictation: history.begin("语音指令")
        case .confirm: history.begin("确认这一步")
        case .cancel: history.begin("取消这一步")
        case .ping, .stop, .interrupt, .realtimeSession: break
        }
        status = "正在连接 Mac…"
        client.send(request, to: pairing) { [weak self] update in
            self?.history.update(update)
            self?.feedback = update
            self?.status = update.answer ?? update.message
        } done: { [weak self] reply in
            guard let self else { return }
            self.sending = false
            self.feedback = reply
            self.status = reply?.answer ?? reply?.message ?? self.client.failure ?? "未收到答复，请检查 Mac 状态"
            self.history.update(reply ?? Feedback(self.status, warning: true))
            self.pending = reply?.pending
            self.scene = reply?.phoneScene
            if case .dictation(let id) = request {
                self.dictationID = nil
                self.talk.replied(reply, for: id)
            }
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
                   pair.key.count == 32, pair.port != 0,
                   Pairing.isLAN(pair.host) || pair.remoteHost.map(Pairing.isValidRemoteHost) == true {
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
    @State private var orbPressed = false
    @State private var cancelling = false
    @State private var clear = false
    @State private var scanError: String?
    @State private var showCamera = false
    @State private var showPhotoPicker = false
    @State private var showBlankSketch = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var pendingImage: UIImage?
    @State private var imageQuestion = ""
    @FocusState private var writing: Bool
    @Environment(\.scenePhase) private var phase

    private var locked: Bool {
        phone.sending || phone.stopping || phone.held || phone.pending != nil || phone.scene != nil
    }
    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isHeroLayout: Bool {
        phone.history.turns.isEmpty || (phone.history.turns.count == 1 && phone.recording)
    }

    private var orbState: NebulaOrbVisualState {
        let latestTurn = phone.history.turns.last
        return NebulaOrbStateResolver.resolve(.init(
            isRecording: phone.recording,
            isCancelling: cancelling,
            isSpeaking: phone.speaking,
            isSending: phone.sending,
            isVerifying: phone.verifying,
            isHandsFreeEnabled: phone.talk.enabled,
            isHandsFreeListening: phone.talk.listening,
            activeStage: latestTurn?.stage,
            activeActivity: latestTurn?.activity,
            isConnected: phone.connectionState == .connected,
            hasPendingDecision: phone.pending != nil || phone.scene != nil,
            errorHint: phone.errorHint,
            connectionError: phone.connectionState == .disconnected ? phone.persistent.lastError : nil
        ))
    }

    private var orbStatusLine: String {
        if !phone.talk.hint.isEmpty && !phone.recording && !phone.sending && !phone.speaking {
            return phone.talk.hint
        }
        return NebulaOrbStateResolver.statusLine(
            for: orbState,
            handsFreeEnabled: phone.talk.enabled,
            isCompact: !isHeroLayout
        )
    }

    private var orbStatusColor: Color {
        switch orbState {
        case .idle:
            return Palette.subtle
        case .listening(let isCancelling):
            return isCancelling ? Color.orange : Palette.aqua
        case .working:
            return Color(red: 0.68, green: 0.86, blue: 1.0)
        case .speaking:
            return Color(red: 1.0, green: 0.84, blue: 0.48)
        case .offlineOrWarning:
            return Color.orange
        }
    }

    private func compose(_ value: String? = nil) {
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
        phone.sendText(message)
    }

    private func openCameraForQuestion() {
        if phone.talk.enabled { phone.talk.stop() }
        writing = false
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            scanError = "当前设备不支持相机拍照，可以从相册选图提问。"
            return
        }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                scanError = "请在系统设置中允许「家庭遥控」使用相机。"
                return
            }
            showCamera = true
        }
    }

    private func submitPendingImage() {
        guard let image = pendingImage, !locked else { return }
        guard let jpeg = PhoneImageCompressor.compressJPEG(image) else {
            phone.errorHint = "无法处理这张图片，请换一张再试。"
            pendingImage = nil
            return
        }
        let question = imageQuestion
        pendingImage = nil
        imageQuestion = ""
        writing = false
        keyboard = false
        phone.sendImageQuestion(question, jpeg: jpeg)
    }

    private func scanCode() {
        if phone.talk.enabled { phone.talk.stop() }
        writing = false
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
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
        VStack(spacing: 0) {
            header
            if phone.pairing == nil {
                introduction
                Button(action: scanCode) {
                    Label(phone.verifying ? "正在连接…" : "扫描 Mac 配对码", systemImage: "qrcode.viewfinder")
                        .font(.headline).frame(maxWidth: .infinity).frame(height: 60)
                        .background(Palette.aqua, in: Capsule()).foregroundStyle(Palette.ink)
                }.disabled(locked)
                Text("仅需配对一次，之后自动恢复").font(.footnote).foregroundStyle(Palette.subtle).padding(.top, 15)
            } else {
                if isHeroLayout {
                    heroCanvas
                } else {
                    RemoteThread(history: phone.history) { question, jpeg, onDelivery in
                        phone.sendImageQuestion(question, jpeg: jpeg, onDeliveryChange: onDelivery)
                    }
                }
                controls.padding(.top, isHeroLayout ? 4 : 8)
            }
        }
        .padding(.horizontal, 22).padding(.bottom, 12)
        .background {
            ZStack {
                Palette.ink
                RadialGradient(colors: [.cyan.opacity(0.105), .clear], center: UnitPoint(x: 0.5, y: 0.28),
                               startRadius: 0, endRadius: 360)
            }.ignoresSafeArea()
        }
        .tint(Palette.aqua).preferredColorScheme(.dark)
        .onChange(of: phase, initial: true) {
            if phase == .active {
                phone.onSceneActive()
            } else {
                phone.onSceneInactive(background: phase == .background)
                orbPressed = false
                cancelling = false
            }
        }
        .confirmationDialog("清空本机最近的对话记录？", isPresented: $clear, titleVisibility: .visible) {
            Button("清空记录", role: .destructive) {
                phone.history = Timeline()
                phone.feedback = nil
                phone.status = "已配对"
                RichMediaPreviewCache.clearAll()
            }
        }
        .alert("无法扫描", isPresented: Binding(get: { scanError != nil }, set: { if !$0 { scanError = nil } })) {
            Button("打开设置") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
            Button("取消", role: .cancel) {}
        } message: { Text(scanError ?? "") }
        .sheet(isPresented: $scan) {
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
        .sheet(isPresented: $showCamera) {
            CameraCaptureSheet(
                onPicked: { img in
                    showCamera = false
                    imageQuestion = ""
                    pendingImage = img
                },
                onCancel: { showCamera = false }
            )
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItem, matching: .images)
        .onChange(of: selectedPhotoItem) {
            guard let item = selectedPhotoItem else { return }
            selectedPhotoItem = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    imageQuestion = ""
                    pendingImage = img
                }
            }
        }
        .sheet(isPresented: Binding(get: { pendingImage != nil }, set: { if !$0 { pendingImage = nil } })) {
            if let img = pendingImage {
                ImageQuestionSheet(
                    image: img,
                    question: $imageQuestion,
                    onCancel: { pendingImage = nil },
                    onSend: submitPendingImage
                )
            }
        }
        .fullScreenCover(isPresented: $showBlankSketch) {
            SketchAnnotationSheet(
                baseImage: nil,
                onCancel: { showBlankSketch = false },
                onSend: { question, jpeg, onDelivery in
                    writing = false
                    keyboard = false
                    phone.sendImageQuestion(question, jpeg: jpeg) { state in
                        onDelivery(state)
                        if case .delivered = state {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                showBlankSketch = false
                            }
                        }
                    }
                }
            )
        }
    }

    private var connectionDotColor: Color {
        switch phone.connectionState {
        case .connected: Palette.aqua
        case .connecting: .yellow
        case .disconnected: .orange
        }
    }

    private var connectionLabel: String {
        switch phone.connectionState {
        case .connected:
            let routeTag = phone.activeRoute == .remote ? " · 远程" : ""
            if phone.realtimeEnabled {
                return "实时语音" + routeTag
            }
            if phone.localVoiceEnabled {
                let modelTag = phone.realtimeModelName.isEmpty ? "" : " · \(phone.realtimeModelName)"
                return "已连接 · 本地语音\(modelTag)" + routeTag
            }
            return "已连接" + routeTag
        case .connecting:
            return phone.activeRoute == .remote ? "远程连接中…" : "连接中…"
        case .disconnected:
            return "离线"
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform").foregroundStyle(Palette.aqua).font(.title2.bold())
            Text("家庭遥控").font(.title3.bold()).lineLimit(1)
            Spacer(minLength: 4)
            if phone.pairing != nil {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 5) {
                        Circle().fill(connectionDotColor).frame(width: 6, height: 6)
                        Text(connectionLabel)
                            .font(.caption)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    if let member = phone.pairing?.memberName, !member.isEmpty {
                        Text("成员 · \(member)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Palette.aqua.opacity(0.9))
                            .lineLimit(1)
                    }
                }.foregroundStyle(Palette.subtle)

                Button {
                    phone.voiceMuted.toggle()
                } label: {
                    Image(systemName: phone.voiceMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.subheadline)
                        .foregroundStyle(phone.voiceMuted ? Color.orange : Palette.aqua)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.07), in: Circle())
                }
                .accessibilityLabel(phone.voiceMuted ? "开启语音播报" : "静音语音播报")

                Menu {
                    Button(action: scanCode) { Label("重新配对 Mac", systemImage: "qrcode.viewfinder") }.disabled(locked)
                    Toggle("语音播报", isOn: Binding(get: { !phone.voiceMuted }, set: { phone.voiceMuted = !$0 }))
                    Toggle("免按键时播报回答", isOn: Binding(get: { phone.talk.speak }, set: { phone.talk.speak = $0 }))
                    Button(role: .destructive) { clear = true } label: { Label("清空对话", systemImage: "trash") }
                        .disabled(locked || phone.history.turns.isEmpty)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 40, height: 40).background(.white.opacity(0.07), in: Circle())
                }
                .accessibilityLabel("遥控设置").foregroundStyle(.white)
            }
        }.frame(minHeight: 48).padding(.top, 6)
    }

    private var introduction: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 10)
                    LivingNebulaOrbView(
                        state: phone.verifying ? .working(kind: .thinking, label: "正在验证配对…") : .idle,
                        level: 0,
                        diameter: geo.size.height < 560 ? 176 : 228,
                        isForeground: phase == .active
                    )
                    Text("连接你的 Mac").font(.largeTitle.bold()).padding(.top, 14)
                    Text("用声音控制家里的灯光、影音和应用")
                        .font(.subheadline).foregroundStyle(Palette.subtle).padding(.top, 10)
                    Spacer(minLength: 28)
                    VStack(alignment: .leading, spacing: 21) {
                        instruction("wifi", "让 iPhone 和 Mac 连接同一个局域网")
                        instruction("menubar.rectangle", "打开 Mac 菜单栏的「家庭助手」")
                        instruction("qrcode", "选择「配对 iPhone」，扫描配对码")
                    }.padding(.horizontal, 10).padding(.vertical, 10)
                    if phone.status != "连接你的 Mac" {
                        Text(phone.status).foregroundStyle(phone.verifying ? Palette.aqua : .orange).font(.callout)
                            .padding(.top, 16).multilineTextAlignment(.center)
                    }
                    Spacer(minLength: 25)
                }.frame(maxWidth: .infinity, minHeight: geo.size.height)
            }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
        }
    }

    private func instruction(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.aqua).frame(width: 26)
            Text(title).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var heroCanvas: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    Spacer(minLength: geo.size.height < 360 ? 8 : 22)
                    Text("想做点什么？")
                        .font(.title2.bold())
                        .foregroundStyle(.white.opacity(phone.recording ? 0.25 : 0.92))
                    VStack(spacing: 9) {
                        suggestion("lightbulb.fill", .orange, "客厅的灯开着吗")
                        suggestion("play.rectangle.fill", .indigo, "打开腾讯视频，播放三体")
                        suggestion("macwindow", .cyan, "把当前窗口放到左半屏")
                    }
                    .disabled(locked)
                    .opacity(phone.recording ? 0.22 : 1.0)
                    .animation(.easeInOut(duration: 0.2), value: phone.recording)
                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func suggestion(_ symbol: String, _ color: Color, _ title: String) -> some View {
        Button { compose(title) } label: {
            HStack(spacing: 13) {
                Image(systemName: symbol).foregroundStyle(color).frame(width: 25)
                Text(title).foregroundStyle(.white).font(.callout)
                Spacer()
                Image(systemName: "arrow.up.left").font(.footnote).foregroundStyle(Palette.subtle)
            }.padding(.horizontal, 16).padding(.vertical, 13).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain).accessibilityHint("填入输入框，可编辑后发送")
    }

    private var orbAccessibilityLabel: String {
        switch orbState {
        case .idle:
            return "Jarvis 流光云团，待机中"
        case .listening(let isCancelling):
            return isCancelling ? "松手取消语音输入" : "正在聆听语音"
        case .working(_, let label):
            return "Jarvis 工作中，\(label)"
        case .speaking:
            return "Jarvis 正在说话"
        case .offlineOrWarning(let label):
            return "状态提示，\(label)"
        }
    }

    private func handleOrbIdleTap() {
        if phone.connectionState == .disconnected {
            phone.persistent.resumeFromBackground()
            return
        }
        guard !locked || phone.talk.enabled else { return }
        Task { await phone.toggleTalk() }
    }

    private var unifiedOrbStage: some View {
        let orbDiameter: CGFloat = isHeroLayout ? 200 : 108
        let canInteract = phone.pairing != nil && !phone.verifying && phone.pending == nil && phone.scene == nil
        return VStack(spacing: isHeroLayout ? 10 : 6) {
            ZStack {
                LivingNebulaOrbView(
                    state: orbState,
                    level: phone.audioLevel,
                    diameter: orbDiameter,
                    isPressed: orbPressed,
                    isForeground: phase == .active
                )
            }
            .frame(width: orbDiameter, height: orbDiameter)
            .contentShape(Circle())
            .overlay {
                OrbTouchSurface(
                    isBusy: orbState.isBusy,
                    enabled: canInteract,
                    onVisualPressChange: { pressed in
                        orbPressed = pressed
                    },
                    onCancelZoneChange: { inCancelZone in
                        cancelling = phone.recording && inCancelZone
                    },
                    onBeginHoldVoice: {
                        keyboard = false
                        writing = false
                        phone.begin()
                    },
                    onEndHoldVoice: { cancel in
                        cancelling = false
                        phone.end(cancel: cancel)
                    },
                    onTapInterrupt: {
                        phone.stop()
                    },
                    onTapIdle: {
                        handleOrbIdleTap()
                    }
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(orbAccessibilityLabel)
            .accessibilityHint(
                phone.recording
                    ? "双击发送语音，或使用取消录音操作"
                    : (orbState.isBusy ? "双击立即打断停止" : "按住说话，或双击切换免按键对话")
            )
            .accessibilityAction {
                if phone.recording || phone.held {
                    phone.end(cancel: false)
                } else if orbState.isBusy {
                    phone.stop()
                } else {
                    phone.begin()
                }
            }
            .accessibilityAction(named: "取消录音") {
                phone.cancelRecording()
            }

            Text(orbStatusLine)
                .font(isHeroLayout ? .subheadline.weight(.medium) : .caption.weight(.medium))
                .foregroundStyle(orbStatusColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .animation(.easeInOut(duration: 0.2), value: orbStatusLine)
        }
    }

    private var floatingCapsuleToolbar: some View {
        HStack(spacing: 14) {
            Button { compose() } label: {
                capsuleIcon("keyboard", active: !draft.isEmpty)
            }
            .accessibilityLabel("输入文字")
            .disabled(locked)

            Menu {
                Button { openCameraForQuestion() } label: { Label("拍照提问", systemImage: "camera") }
                Button { showPhotoPicker = true } label: { Label("从相册选图", systemImage: "photo") }
            } label: {
                capsuleIcon("camera.fill")
            }
            .accessibilityLabel("拍照或选图提问")
            .disabled(locked)

            Button {
                if phone.talk.enabled { phone.talk.stop() }
                writing = false
                showBlankSketch = true
            } label: {
                capsuleIcon("scribble.variable")
            }
            .accessibilityLabel("打开涂鸦画板")
            .disabled(phone.pairing == nil || phone.recording)

            Button { Task { await phone.toggleTalk() } } label: {
                capsuleIcon(phone.talk.enabled ? "waveform.circle.fill" : "waveform", active: phone.talk.enabled)
            }
            .accessibilityLabel(phone.talk.enabled ? "关闭免按键" : "开启免按键")
            .disabled(!phone.talk.enabled && locked)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            Capsule(style: .continuous)
                .fill(Palette.panel.opacity(0.88))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(.white.opacity(0.09), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
    }

    private func capsuleIcon(_ name: String, active: Bool = false) -> some View {
        Image(systemName: name)
            .font(.callout.weight(.medium))
            .frame(width: 40, height: 40)
            .foregroundStyle(active ? Palette.ink : Color.white.opacity(0.92))
            .background(active ? Palette.aqua : Color.white.opacity(0.06), in: Circle())
    }

    @ViewBuilder private var controls: some View {
        VStack(spacing: 12) {
            if let name = phone.scene, !phone.sending {
                unifiedOrbStage
                decision("运行「" + name + "」", approve: { phone.openScene(name) }, cancel: {
                    phone.scene = nil; phone.feedback = nil; phone.status = "已取消"
                })
            } else if let id = phone.pending {
                unifiedOrbStage
                decision("确认执行", approve: { phone.confirmPending(id) }, cancel: { phone.cancelPending(id) })
            } else if keyboard && !phone.sending && !phone.speaking && !phone.recording {
                textBar
            } else {
                unifiedOrbStage
                floatingCapsuleToolbar
                    .opacity(phone.recording ? 0.35 : 1.0)
                    .animation(.easeInOut(duration: 0.2), value: phone.recording)
            }
        }.multilineTextAlignment(.center)
    }

    private var textBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button { keyboard = false; writing = false } label: { icon("sparkles") }.accessibilityLabel("返回流光云团")
            TextField("输入指令", text: $draft, axis: .vertical)
                .lineLimit(1...4).focused($writing).multilineTextAlignment(.leading)
                .padding(.vertical, 13).padding(.leading, 16)
                .onSubmit(sendText).submitLabel(.send)
                .overlay(alignment: .topTrailing) {
                    if draft.count > 220 { Text("\(draft.count)/240").font(.caption2).foregroundStyle(.orange).offset(y: -17) }
                }
                .padding(.trailing, 10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 23))
            Button(action: sendText) { icon("arrow.up", active: !text.isEmpty && text.count <= 240) }
                .disabled(locked || text.isEmpty || text.count > 240).accessibilityLabel("发送")
        }.onAppear { writing = true }
    }

    private func icon(_ name: String, active: Bool = false) -> some View {
        Image(systemName: name).font(.callout.weight(.medium)).frame(width: 44, height: 44)
            .foregroundStyle(active ? Palette.ink : Color.white)
            .background(active ? Palette.aqua : Palette.panel, in: Circle())
    }

    private func decision(_ title: String, approve: @escaping () -> Void, cancel: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button("取消", action: cancel).frame(minWidth: 72, minHeight: 50)
            Button(action: approve) {
                Text(title).font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                    .background(Palette.aqua, in: Capsule()).foregroundStyle(Palette.ink)
            }
        }.disabled(phone.sending || phone.stopping)
    }
}
