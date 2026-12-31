import AppKit
import Testing
import Foundation
@testable import JarvisLink
@testable import HomeJarvis
@testable import JarvisCore

@Test @MainActor func provisionalActions() {
    #expect(LiveSpeech.previewApp("请打开腾讯视频，搜索三体") == "腾讯视频")
    #expect(LiveSpeech.previewApp("切换到 Infuse") == "Infuse")
    for command in ["先别打开腾讯视频","打开腾讯视频？算了","如果打开腾讯视频","发送打开腾讯视频","打开终端","打开Orca","帮我打开腾讯视频，不对，改成其他","打开腾讯视频吗"] {
        #expect(LiveSpeech.previewApp(command) == nil)
    }
    #expect(LiveSpeech.refersToScreen("帮我看看当前窗口"))
    #expect(!LiveSpeech.refersToScreen("先别暂停"))
}

@Test @MainActor func separateMetersAndDailyBoundaries() throws {
    let name = "jarvis.tests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    defer { defaults.removePersistentDomain(forName:name) }
    var date = Date()
    let meter = UsageMeter(defaults:defaults,now:{date})
    let google = Data(#"{"usageMetadata":{"promptTokenCount":1000,"thoughtsTokenCount":45,"candidatesTokenCount":55,"cachedContentTokenCount":200,"totalTokenCount":1100}}"#.utf8)
    let openAI = Data(#"{"usage":{"input_tokens":500,"input_tokens_details":{"cached_tokens":100},"output_tokens":100,"total_tokens":600}}"#.utf8)
    let g = try #require(TokenUsage.report(google,model:.helium))
    let o = try #require(TokenUsage.report(openAI,model:.astra))
    #expect(g.cached == 200 && g.output == 100)
    #expect(abs(g.dollars - 0.001965) < 0.0000001)
    #expect(abs(o.dollars - 0.00724) < 0.0000001)
    #expect(TokenUsage.report(openAI,model:.helium) == nil)
    #expect(TokenUsage.report(Data("{}".utf8),model:.astra) == nil)
    defaults.set(1100,forKey:"jarvis.limit.Gemini")
    let start = meter.snapshot()
    meter.record(.helium,image:true,elapsed:.milliseconds(151),report:g)
    meter.record(.astra,image:false,elapsed:.milliseconds(22),report:o)
    meter.record(.astra,image:false,elapsed:.milliseconds(23),report:nil)
    let receipt = try #require(meter.receipt(since:start))
    #expect(receipt.contains("Gemini 4 Helium") && receipt.contains("GPT-6.3 Astra"))
    #expect(receipt.contains("1000 入 / 100 出") && receipt.contains("部分未知"))
    #expect(meter.receipt(since:meter.snapshot()) == nil)
    #expect(meter.usage(.astra).unreported == 1)
    #expect(meter.usage(.astra).total == 600)
    #expect(meter.usage(.helium).images == 1)
    #expect(meter.usage(.helium).ms == 151)
    #expect(throws: Problem.self) { try meter.check(.neon) }
    try meter.check(.astra)
    let fresh = UsageMeter(defaults:defaults,now:{date})
    #expect(fresh.usage(.helium).total == 1100)
    date.addTimeInterval(90000)
    try fresh.check(.helium)
    #expect(fresh.usage(.helium).total == 0)
}

@Test @MainActor func liveLinkRequiresExplicitCommit() async throws {
    let remote = Remote()
    defer { remote.stop() }
    var pair:Pairing?
    let bytes = Data((0..<38000).map { UInt8($0 % 255) })
    var commits = 0
    remote.live = { stream, progress in
        var collected = Data()
        do {
            for try await chunk in stream {
                collected.append(chunk)
                progress(Feedback("正在听",inProgress:true))
            }
            commits += 1
            #expect(collected == bytes)
            return Feedback("收到")
        } catch { return Feedback("取消") }
    }
    try remote.start(host:"127.0.0.1",ready:{ pair = $0 }) { _ in Feedback("错误") }
    for _ in 0..<60 where pair == nil { try await Task.sleep(for:.milliseconds(40)) }
    let pairing = try #require(pair)
    let phone = Client()
    for (data,cancel) in [(bytes,true),(Data(count:200),false),(Data(count:384002),false),(bytes,false)] {
        var updates = 0
        let result:Feedback? = await withCheckedContinuation { continuation in
            phone.send(.live,to:pairing) { _ in updates += 1 } done: { continuation.resume(returning:$0) }
            // These frames precede TLS readiness, just as a fast press and release can.
            phone.appendVoice(data)
            phone.endVoice(cancel:cancel)
            phone.endVoice(cancel:false)
        }
        let valid = data == bytes && !cancel
        if valid { #expect(updates > 0) }
        #expect(result?.message == (valid ? "收到" : "取消"))
    }
    #expect(commits == 1)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_FIXTURES"] != nil))
@MainActor func streamingMandarinVeto() async throws {
    let folder = URL(filePath:try #require(ProcessInfo.processInfo.environment["JARVIS_FIXTURES"]))
    let bytes = try Data(contentsOf:folder.appending(path:"先别暂停.pcm"))
    let (stream, input) = Remote.Voice.makeStream()
    for i in stride(from:0,to:bytes.count,by:2560) {
        input.yield(bytes.subdata(in:i..<min(i+2560,bytes.count)))
    }
    input.finish()
    var transcripts = [String]()
    let spoken = try await Mandarin.hear(stream) { transcripts.append($0) }
    #expect(spoken.text.contains("先别暂停"))
    #expect(!transcripts.isEmpty)
}

@Test @MainActor func provisionalDesktopAndScreenReferences() {
    #expect(LiveSpeech.previewApp("帮我打开计算器") == "计算器")
    #expect(LiveSpeech.previewApp("先打开文本编辑，然后居中") == "文本编辑")
    for refused in ["别打开计算器","打开计算器，等等","打开计算器还是不打开呢","如果打开时钟","打开终端","打开微信"] {
        #expect(LiveSpeech.previewApp(refused) == nil)
    }
    #expect(LiveSpeech.refersToScreen("我现在播到第几集了"))
}

@Test func interruptRecognition() {
    for stop in ["贾维斯，停一下！","嘿，贾维斯，别说了","Jarvis, 等等"] {
        #expect(ConversationGate.interrupts(stop,speaking:true))
        #expect(ConversationGate.interrupts(stop,speaking:false))
    }
    #expect(ConversationGate.interrupts("停一下",speaking:false))
    #expect(!ConversationGate.interrupts("停一下",speaking:true))
    for line in ["我想听歌","不要停","先别停下","贾维斯别停止","贾维斯，打开电视","暂停播放"] {
        #expect(!ConversationGate.interrupts(line,speaking:false))
    }
}

@Test @MainActor func moviePreferenceRules() {
    #expect(Media.shouldExpand("打开腾讯视频看三体",enabled:true))
    #expect(!Media.shouldExpand("看三体",enabled:false))
    #expect(Media.shouldExpand("继续全屏播放",enabled:false))
    for line in ["用小窗播放","看三体，先别全屏","退出全屏","不用全屏","还是窗口模式","不要自动全屏","非全屏播放","不要给我自动切全屏"] {
        #expect(!Media.shouldExpand(line,enabled:true))
    }
}

@Test @MainActor func provisionalTextTransport() async throws {
    let remote = Remote()
    defer { remote.stop() }
    var pair:Pairing?
    var committed = [String]()
    remote.dictation = { _,stream,progress in
        var lines = [String]()
        do {
            for try await bytes in stream {
                guard let line = Remote.transcript(bytes) else { throw CancellationError() }
                lines.append(line)
                progress(Feedback("观察中",transcript:line,inProgress:true))
            }
            guard let latest = lines.last else { throw CancellationError() }
            committed.append(latest)
            return Feedback(latest)
        } catch { return Feedback("取消",warning:true) }
    }
    try remote.start(host:"127.0.0.1",ready:{pair = $0}) { _ in Feedback("意外请求",warning:true) }
    for _ in 0..<60 where pair == nil { try await Task.sleep(for:.milliseconds(40)) }
    let pairing = try #require(pair)
    let phone = Client()
    for end in ["取消","空","超长","正常"] {
        var updates = [String]()
        let result:Feedback? = await withCheckedContinuation { finish in
            phone.send(.dictation(UUID()),to:pairing) { frame in
                if let line = frame.transcript { updates.append(line) }
            } done: { finish.resume(returning:$0) }
            if end != "空" { phone.appendTranscript("打开腾讯视频") }
            if end == "超长" { phone.appendTranscript(String(repeating:"超",count:241)) }
            if end == "正常" { phone.appendTranscript("先别打开腾讯视频") }
            phone.endVoice(cancel:end == "取消")
            phone.endVoice(cancel:false)
        }
        if end == "正常" {
            #expect(updates == ["打开腾讯视频","先别打开腾讯视频"])
            #expect(result?.message == "先别打开腾讯视频")
        } else { #expect(result?.warning == true && committed.isEmpty) }
    }
    #expect(committed == ["先别打开腾讯视频"])
    #expect(Remote.transcript(Data([0])) == nil)
    #expect(Remote.transcript(Data([255])) == nil)
}

@Test @MainActor func interruptedDictationCannotStopNextTurn() async throws {
    var finished = [Tool]()
    var started = false
    let model = Controller { command,_ in
        started = true
        try await Task.sleep(for:.milliseconds(260))
        finished.append(command.action)
        return "已执行"
    }
    func run(_ id:UUID,_ line:String) async -> Feedback {
        let (stream, frames) = Remote.Voice.makeStream()
        frames.yield(Data("暂停".utf8))
        frames.yield(Data(line.utf8))
        frames.finish()
        return await model.handle(.dictation(id),input:stream)
    }
    let id = UUID()
    let task = Task { @MainActor in await run(id,"暂停") }
    for _ in 0..<100 where !started { try await Task.sleep(for:.milliseconds(5)) }
    #expect(started)
    _ = await model.handle(.interrupt(id))
    #expect(await task.value.warning == true)
    started = false
    let next = Task { @MainActor in await run(UUID(),"下一首") }
    for _ in 0..<100 where !started { try await Task.sleep(for:.milliseconds(5)) }
    let stale = await model.handle(.interrupt(id))
    #expect(stale.message == "原任务已结束")
    #expect(await next.value.warning != true)
    #expect(finished == [.nextTrack])
}

@Test @MainActor func fullScreenTitleStripIsNotTheMovie() {
    func row(_ id:CGWindowID,_ height:Int,_ pid:pid_t) -> [String:Any] {
        [kCGWindowLayer as String:0,kCGWindowOwnerPID as String:pid,
         kCGWindowNumber as String:id,kCGWindowBounds as String:CGRect(x:0,y:0,width:1920,height:height).dictionaryRepresentation]
    }
    let strip = row(5,44,10)
    #expect(Desktop.frontWindowID([strip,row(6,1080,12),row(7,1080,10)],pid:10) == 7)
    #expect(Desktop.frontWindowID([strip],pid:10) == nil)
}
