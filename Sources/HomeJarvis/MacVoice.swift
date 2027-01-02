import AVFoundation
import JarvisCore
import JarvisLink
import Observation

/// Only an explicit send finishes the stream normally. Closing the window,
/// losing input or reaching the time limit discards the utterance.
@MainActor @Observable final class MacVoice {
    private(set) var recording = false
    private(set) var preparing = false
    private(set) var hint = ""
    private var engine: AVAudioEngine?
    private var clip: AudioClip?
    private var output: Remote.Voice.Continuation?
    private var pump: Task<Void,Never>?
    private var generation = UUID()
    private weak var activeController: Controller?

    func start(_ controller:Controller) async {
        guard !recording, !preparing, !controller.busy, controller.pending == nil else { return }
        hint = ""
        preparing = true
        activeController = controller
        controller.wakeWordListener.pauseForExclusiveMic(reason: "按住说话")
        defer {
            preparing = false
            if !recording {
                controller.wakeWordListener.resumeAfterExclusiveMic(reason: "按住说话")
            }
        }
        let id = UUID()
        generation = id
        guard AVCaptureDevice.default(for:.audio) != nil else {
            hint = "未找到麦克风。可连接耳机、输入文字或配对 iPhone。"
            return
        }
        guard await Mandarin.ready else {
            hint = "请先在「首次设置」下载普通话模型。"
            return
        }
        guard generation == id else { return }
        if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
            let allowed = await AVCaptureDevice.requestAccess(for:.audio)
            hint = allowed ? "麦克风已授权，再点一次开始说话。" : "请在系统设置中允许麦克风。"
            return
        }
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            hint = "请在系统设置 → 隐私与安全性 → 麦克风中允许家庭助手。"
            return
        }
        guard !controller.busy, controller.pending == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus:0)
        guard let clip = AudioClip(format) else { hint = "麦克风不可用，请检查系统声音输入。"; return }
        clip.install(on:input,format:format)
        do { try engine.start() }
        catch {
            input.removeTap(onBus:0)
            hint = "无法启动麦克风，请检查系统声音输入。"
            return
        }
        let (stream, output) = Remote.Voice.makeStream()
        self.output = output
        self.engine = engine
        self.clip = clip
        recording = true
        preparing = false
        let deadline = ContinuousClock.now + .seconds(12)
        pump = Task { [weak self] in
            while !Task.isCancelled, self?.recording == true {
                if !engine.isRunning || ContinuousClock.now >= deadline {
                    self?.cancel()
                    self?.hint = "已超时或输入中断，录音已丢弃。"
                    return
                }
                let bytes = clip.drain()
                if !bytes.isEmpty { output.yield(bytes) }
                do { try await Task.sleep(for:.milliseconds(80)) } catch { return }
            }
        }
        _ = await controller.handle(.live,input:stream)
        if generation == id { cancel() }
    }

    func cancel() { end(send:false) }
    func send() { end(send:true) }

    private func end(send:Bool) {
        generation = UUID()
        pump?.cancel()
        pump = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus:0)
        engine = nil
        if send, let clip, clip.finish() != nil {
            let tail = clip.drain()
            if !tail.isEmpty { output?.yield(tail) }
            output?.finish()
        } else {
            if send { hint = "录音太短或无有效声音，请重试。" }
            output?.finish(throwing:CancellationError())
        }
        output = nil
        clip = nil
        recording = false
        activeController?.wakeWordListener.resumeAfterExclusiveMic(reason: "按住说话")
        activeController = nil
    }
}
