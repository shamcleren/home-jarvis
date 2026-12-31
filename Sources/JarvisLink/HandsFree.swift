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
    private var submit: ((String)->Void)?
    private var active: Bool { followUntil.map { $0 > .now } ?? false }
    public init() {}

    public func start(submit:@escaping (String)->Void) async {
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
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        #endif
    }

    private func listen() {
        guard enabled, let service = recognizer, !waiting, engine == nil else { return }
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
            try session.setCategory(.record,mode:.measurement)
            try session.setActive(true)
            #endif
            let node = engine.inputNode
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
        hint = active ? "正在听 · 8 秒内可直接追问" : "本机待唤醒 · 请说「贾维斯」"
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
        if active, !line.isEmpty { followingUtterance = true }
        let decision = ConversationGate.decide(line,following:followingUtterance)
        silence?.cancel()
        if case .send(let text) = decision { hint = "正在听 · " + String(text.prefix(64)) }
        if decision == .awake { hint = "我在，请说" }
        silence = Task { [weak self] in
            if !final {
                do { try await Task.sleep(for:.milliseconds(1150)) } catch { return }
            }
            guard let self, self.generation == id else { return }
            switch decision {
            case .ignore: self.cycle()
            case .sleep: self.followUntil = nil; self.cycle()
            case .stop: self.stop()
            case .awake:
                self.releaseInput()
                self.respond("我在")
            case .send(let text):
                self.releaseInput()
                self.waiting = true
                self.followUntil = nil
                self.hint = "正在处理 · 已暂停收音"
                self.submit?(text)
            }
        }
    }

    private func cycle() {
        releaseInput()
        let id = generation
        restart = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(150)) } catch { return }
            guard let self, self.generation == id else { return }
            self.listen()
        }
    }

    public func replied(_ result:Feedback?) {
        guard enabled, waiting else { return }
        waiting = false
        guard let result, result.warning != true, result.pending == nil, result.phoneScene == nil else {
            stop("操作待确认或已中断，免按键已关闭"); return
        }
        respond(result.answer)
    }

    private func respond(_ answer:String?) {
        guard speak, let answer, !answer.isEmpty else { follow(); return }
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.ambient,mode:.default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { follow(); return }
        #endif
        let sentence = AVSpeechUtterance(string:String(answer.prefix(96)))
        sentence.voice = AVSpeechSynthesisVoice(language:"zh-CN")
        hint = answer == "我在" ? "我在，请说" : "正在回答 · 已暂停收音"
        let id = generation
        speaker.speak(sentence)
        restart = Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(450))
                guard let self else { return }
                while self.speaker.isSpeaking { try await Task.sleep(for:.milliseconds(120)) }
                guard self.generation == id, self.enabled else { return }
                self.follow()
            } catch { return }
        }
    }

    private func follow() {
        followUntil = .now + .seconds(8)
        cycle()
    }
}
