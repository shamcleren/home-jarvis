import AVFoundation
import Speech
import SwiftUI

/// Only stable utterances pass through this gate. Never forward standby text.
struct ConversationGate {
    enum Decision: Equatable { case ignore, awake, sleep, stop, send(String) }
    static func decide(_ raw:String, following:Bool) -> Decision {
        var text = raw.trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
        let noise = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let wakes = ["你好贾维斯","嘿贾维斯","贾维斯","贾维丝","贾维思","heyjarvis","jarvis"]
        let compact = text.lowercased().unicodeScalars.filter { !noise.contains($0) }.map(String.init).joined()
        guard let wake = wakes.first(where: { compact.hasPrefix($0) }) else {
            guard following else { return .ignore }
            return command(text,compact)
        }
        var index = 0
        while !text.isEmpty, index < wake.count {
            let c = text.removeFirst()
            if !c.isWhitespace && !c.isPunctuation { index += 1 }
        }
        text = text.trimmingCharacters(in:noise)
        if text.isEmpty || ["在吗","在不在"].contains(text) { return .awake }
        return command(text,String(compact.dropFirst(wake.count)))
    }
    // During output only a local interruption may be accepted. Never forward
    // a fragment of the assistant's own speech as the user's next request.
    static func interrupts(_ raw:String, speaking:Bool) -> Bool {
        let line = raw.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        let stops = ["停","停下","停一下","停下来","别说了","先停一下","打住","等一下","等等","取消","取消操作","算了","停止","停止操作","别动","先别动"]
        if !speaking, stops.contains(line) { return true }
        return ["贾维斯","贾维思","贾维丝","jarvis"].contains { wake in
            guard let match = line.range(of:wake,options:.backwards) else { return false }
            return stops.contains(String(line[match.upperBound...]))
        }
    }
    private static func command(_ text:String,_ compact:String) -> Decision {
        if ["关闭免按键","停止监听","退出对话","结束对话"].contains(compact) { return .stop }
        if ["休息吧","谢谢","好了","取消","算了","别动","不用了"].contains(compact) { return .sleep }
        guard text.count <= 240, compact.count >= 2, compact.contains(where: { $0.isLetter || $0.isNumber }) else { return .ignore }
        return .send(text)
    }
}

/// The tap runs on Core Audio's thread. Never transfer the audio buffer to the UI.
private final class SpeechTap: @unchecked Sendable {
    let request = SFSpeechAudioBufferRecognitionRequest()
    func install(_ node:AVAudioInputNode, format:AVAudioFormat) {
        node.installTap(onBus:0,bufferSize:2048,format:format) { [self] buffer,_ in request.append(buffer) }
    }
}

@MainActor @Observable public final class HandsFree {
    public private(set) var enabled = false
    public private(set) var hint = ""
    public private(set) var waiting = false
    public var speak = true
    /// When `true`, replies are played externally via the 24 kHz `VoiceEngine` stream instead of
    /// `AVSpeechSynthesizer`; microphone capture pauses immediately on commit to prevent self-wakeup
    /// and resumes automatically once `finishExternalTurn(followUp:)` is called.
    public var externalPlayback = false
    private let speaker = AVSpeechSynthesizer()
    public var listening:Bool { engine != nil }
    private var engine: AVAudioEngine?
    private var listener: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var silence:Task<Void,Never>?
    private var rotation:Task<Void,Never>?
    private var restart:Task<Void,Never>?
    private var followUntil:ContinuousClock.Instant?
    private var generation = UUID()
    private var previous = ""
    private var followingUtterance = false
    public enum Event {
        case draft(UUID,String), commit(UUID), discard(UUID), interrupt(UUID)
    }
    private var submit: ((Event)->Void)?
    private var turn:UUID?
    private var interrupted = false
    private var playback:Task<Void,Never>?
    public private(set) var speaking = false
    private var lastDraft = ""
    private func discardDraft() {
        if let turn, !waiting { submit?(.discard(turn)); self.turn = nil; lastDraft = "" }
    }
    private var active: Bool { followUntil.map { $0 > .now } ?? false }
    public init() {}

    public func start(submit:@escaping (Event)->Void) async {
        guard !enabled else { return }
        enabled = true
        self.submit = submit
        let id = UUID()
        generation = id
        hint = "正在检查设备端识别…"
        #if os(macOS)
        guard AVCaptureDevice.default(for:.audio) != nil else {
            stop("未检测到麦克风，请在 iPhone 前台开启免按键。"); return
        }
        #endif
        let allowed = await AVCaptureDevice.requestAccess(for:.audio)
        guard id == generation else { return }
        guard allowed else { stop("请在系统设置允许麦克风"); return }
        let status = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in done.resume(returning:status.rawValue) }
        }
        guard id == generation else { return }
        guard status == SFSpeechRecognizerAuthorizationStatus.authorized.rawValue else {
            stop("请在系统设置允许语音识别"); return
        }
        guard let service = SFSpeechRecognizer(locale: Locale(identifier:"zh_CN")),
              service.supportsOnDeviceRecognition else {
            stop("设备端普通话听写不可用，请安装中文听写或改用手动输入。"); return
        }
        recognizer = service
        listen()
    }

    public func stop(_ reason:String = "") {
        guard enabled else { hint = reason; return }
        enabled = false
        discardDraft()
        turn = nil
        interrupted = false
        speaking = false
        lastDraft = ""
        playback?.cancel()
        speaker.stopSpeaking(at:.immediate)
        waiting = false
        submit = nil
        followUntil = nil
        releaseInput()
        recognizer = nil
        hint = reason
    }

    private func releaseInput() {
        generation = UUID()
        silence?.cancel(); rotation?.cancel(); restart?.cancel()
        listener?.cancel()
        listener = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus:0)
        engine = nil
        previous = ""
        followingUtterance = false
        #if os(iOS)
        if !enabled { try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation) }
        #endif
    }

    private func listen() {
        guard enabled, let service = recognizer, engine == nil else { return }
        guard service.isAvailable && service.supportsOnDeviceRecognition else {
            stop("本地识别暂不可用，免按键已关闭"); return
        }
        let id = UUID()
        generation = id
        let engine = AVAudioEngine()
        let tap = SpeechTap()
        tap.request.requiresOnDeviceRecognition = true
        tap.request.shouldReportPartialResults = true
        tap.request.contextualStrings = ["贾维斯","你好贾维斯"]
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord,mode:.voiceChat,options:[.defaultToSpeaker,.allowBluetoothHFP])
            try session.setActive(true)
            #endif
            let node = engine.inputNode
            // Use the platform echo canceller where the input route supports it.
            try? node.setVoiceProcessingEnabled(true)
            let format = node.outputFormat(forBus:0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw CocoaError(.coderInvalidValue) }
            tap.install(node,format:format)
            self.engine = engine
            try engine.start()
        } catch { stop("无法启动麦克风，免按键已关闭"); return }
        let started = ContinuousClock.now
        listener = service.recognitionTask(with:tap.request) { @Sendable [weak self] result,error in
            let line = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                if failed {
                    if started.duration(to:.now) < .seconds(2) { self.stop("设备端识别中断，请检查普通话听写和麦克风") }
                    else { self.cycle() }
                    return
                }
                self.receive(line,final:final,id:id)
            }
        }
        if waiting { hint = interrupted ? "正在停止…" : "随时说「贾维斯，停一下」打断我" }
        else if !speaking { hint = active ? "我在听，8 秒内可以直接接着说" : "本机待唤醒 · 请说「贾维斯」" }
        let limit = active ? (followUntil ?? .now) : started + .seconds(45)
        rotation = Task { [weak self] in
            do { try await Task.sleep(until:limit,clock:.continuous) } catch { return }
            guard let self, self.generation == id else { return }
            // Let an utterance already in progress finish across the follow-up deadline.
            if self.followingUtterance {
                do { try await Task.sleep(for:.seconds(12)) } catch { return }
                guard self.generation == id else { return }
            }
            self.cycle()
        }
    }

    private func receive(_ line:String,final:Bool,id:UUID) {
        guard final || line != previous else { return }
        previous = line
        if waiting || speaking {
            if !interrupted, ConversationGate.interrupts(line,speaking:speaking) {
                if speaking {
                    playback?.cancel()
                    speaker.stopSpeaking(at:.immediate)
                    speaking = false
                    follow()
                } else if let turn {
                    interrupted = true
                    hint = "正在停止…"
                    submit?(.interrupt(turn))
                }
            } else if final { cycle() }
            return
        }
        if active, !line.isEmpty { followingUtterance = true }
        let decision = ConversationGate.decide(line,following:followingUtterance)
        silence?.cancel()
        if case .send(let text) = decision {
            hint = "正在听 · " + String(text.prefix(64))
            let key = turn ?? UUID()
            turn = key
            if lastDraft != text {
                lastDraft = text
                submit?(.draft(key,text))
            }
        } else if decision == .awake { hint = "我在，请说" }
        silence = Task { [weak self] in
            if !final {
                do { try await Task.sleep(for:.milliseconds(850)) } catch { return }
            }
            guard let self, self.generation == id else { return }
            switch decision {
            case .ignore: self.cycle()
            case .sleep: self.followUntil = nil; self.cycle()
            case .stop: self.stop()
            case .awake:
                self.discardDraft()
                if self.externalPlayback {
                    self.hint = "我在，请说"
                    self.follow()
                } else {
                    self.respond("我在")
                }
            case .send:
                guard let turn = self.turn else { self.cycle(); return }
                self.waiting = true
                self.interrupted = false
                self.followUntil = nil
                if self.externalPlayback {
                    self.hint = "正在发送给 Jarvis…"
                    self.releaseInput()
                    self.submit?(.commit(turn))
                } else {
                    self.hint = "随时说「贾维斯，停一下」打断我"
                    self.submit?(.commit(turn))
                    self.cycle()
                }
            }
        }
    }

    private func cycle() {
        discardDraft()
        releaseInput()
        let id = generation
        restart = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(150)) } catch { return }
            guard let self, self.generation == id else { return }
            self.listen()
        }
    }

    public func beginExternalPlayback() {
        guard enabled, externalPlayback else { return }
        releaseInput()
        speaking = true
        hint = "正在播报 · 点击停止可打断"
    }

    public func finishExternalTurn(followUp: Bool = true, reason: String? = nil) {
        guard enabled else { return }
        turn = nil
        lastDraft = ""
        waiting = false
        interrupted = false
        speaking = false
        if let reason, !reason.isEmpty {
            stop(reason)
            return
        }
        if followUp {
            follow()
        } else {
            followUntil = nil
            cycle()
        }
    }

    public func replied(_ result:Feedback?,for key:UUID) {
        guard enabled, turn == key else { return }
        turn = nil
        lastDraft = ""
        guard waiting else { stop(result?.message ?? "连接中断，免按键已关闭"); return }
        waiting = false
        let stopped = interrupted
        interrupted = false
        guard let result, result.pending == nil, result.phoneScene == nil else {
            stop("操作待确认或已中断，免按键已关闭"); return
        }
        if stopped { follow(); return }
        guard result.warning != true else { stop("任务未完成，免按键已关闭"); return }
        respond(result.answer)
    }

    private func respond(_ answer:String?) {
        guard speak, let answer, !answer.isEmpty else { follow(); return }
        followUntil = nil
        speaking = true
        // Keep the interruption listener alive when going from planning to speech.
        if listener == nil || !previous.isEmpty { cycle() }
        let sentence = AVSpeechUtterance(string:String(answer.prefix(96)))
        sentence.voice = AVSpeechSynthesisVoice(language:"zh-CN")
        hint = answer == "我在" ? "我在，请说" : "随时说「贾维斯，停一下」打断我"
        speaker.speak(sentence)
        playback = Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(450))
                guard let self else { return }
                while self.speaker.isSpeaking { try await Task.sleep(for:.milliseconds(120)) }
                guard self.enabled, self.speaking, !Task.isCancelled else { return }
                self.speaking = false
                self.follow()
            } catch { return }
        }
    }

    private func follow() {
        followUntil = .now + .seconds(8)
        cycle()
    }
}
