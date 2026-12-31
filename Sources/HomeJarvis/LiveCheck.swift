import AppKit
import JarvisCore
import JarvisLink

/// Opt-in tests run as a second signed process. Pairing bytes never leave memory.
@MainActor enum LiveCheck {
    static func pair(_ report: @escaping (String) -> Void) async {
        if CommandLine.arguments.contains("--player-state") {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.tenvideo").first else { return }
            func attr(_ node:AXUIElement,_ key:String) -> CFTypeRef? {
                var raw:CFTypeRef?
                _ = AXUIElementCopyAttributeValue(node,key as CFString,&raw)
                return raw
            }
            let owner = AXUIElementCreateApplication(app.processIdentifier)
            let windows = attr(owner,kAXWindowsAttribute) as? [AXUIElement] ?? []
            report("player active=\(app.isActive) windows=\(windows.count)")
            for w in windows {
                var can:DarwinBoolean = false
                let code = AXUIElementIsAttributeSettable(w,"AXFullScreen" as CFString,&can)
                let main = attr(w,"AXMain") as? Bool ?? false
                let full = attr(w,"AXFullScreen") as? Bool
                var nodes = [w], i = 0
                var count = [String:Int]()
                while i < nodes.count && i < 160 {
                    let node = nodes[i]; i += 1
                    let role = attr(node,"AXRole") as? String ?? "-"
                    count[role,default:0] += 1
                    for key in ["AXTitle","AXDescription","AXHelp"] {
                        if let label = attr(node,key) as? String, ["全屏","退出全屏","进入全屏","播放","暂停"].contains(label) {
                            report("player \(role) \(key) \(label)")
                        }
                    }
                    nodes += attr(node,"AXChildren") as? [AXUIElement] ?? []
                }
                report("player main=\(main) full=\(String(describing:full)) writable=\(code.rawValue)/\(can.boolValue) \(count)")
            }
            return
        }
        if CommandLine.arguments.contains("--catalog-check") {
            do {
                guard let hub = HomeSettings.load() else { report("no hub"); return }
                let catalog = try await hub.catalog()
                let manual = HomeSettings.bindings()
                let bindings = catalog.merged(with:manual)
                report("devices=\(catalog.devices.count) entities=\(catalog.entityCount) bindings=\(bindings.count)")
                for device in catalog.devices {
                    report(device.area + " " + device.name + " " + device.model + " " + String(device.entities.count) + " " + device.controls.map(\.name).joined(separator:"、"))
                }
                for item in bindings where !item.isScene {
                    do { report(try await hub.check(item)) }
                    catch { report(item.name + " " + error.localizedDescription) }
                }
            } catch { report("sync " + error.localizedDescription) }
            return
        }
        if CommandLine.arguments.contains("--home-check") {
            do {
                try await HomeHub.probe(HomeSettings.address)
                report("home-assistant reachable=true")
                if let hub = HomeSettings.load() {
                    for device in HomeSettings.bindings() where device.phoneName == nil {
                        report("home " + (try await hub.check(device)))
                    }
                }
            } catch { report("home-assistant " + error.localizedDescription) }
            return
        }
        if CommandLine.arguments.contains("--realtime-probe") {
            let rt = BrainSettings.realtimeSelection(.standard)
            guard let key = BrainSettings.loadOpenAIKey(), !key.isEmpty else {
                report("realtime-probe no-openai-key")
                return
            }
            do {
                let elapsed = try await RealtimeSession.probe(model: rt.model, voice: rt.voice, apiKey: key)
                let comps = elapsed.components
                let ms = comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000
                report("realtime-probe ok model=\(rt.model.rawValue) voice=\(rt.voice.rawValue) ms=\(ms)")
            } catch {
                report("realtime-probe failed " + error.localizedDescription)
            }
            return
        }
        if CommandLine.arguments.contains("--household-plan") {
            guard let (model,visual) = BrainSettings.selection(.standard),
                  let key = BrainSettings.load(model) else { report("unavailable"); return }
            let planner = BrainSettings.brain(model:model,visual:visual,key:key)
            // Fixtures only. No HA endpoint, client, desktop or device action.
            guard let fixtures = try? HomeBinding.parse("客厅灯=light.demo\n床头开关=switch.demo\n观影模式=scene.movie") else { return }
            let examples:[(String,[ToolCall],Bool)] = [
                ("帮忙把客厅的灯打开", [.init(.homeOn,text:"客厅灯")],true),
                ("打开房间的灯", [.init(.homeOn,text:"床头开关")],true),
                ("把卧室的灯关掉", [.init(.homeOff,text:"床头开关")],true),
                ("先别关客厅灯", [],false),
                ("卧室灯开着吗", [.init(.homeStatus,text:"床头开关")],false),
                ("客厅的灯调到百分之三十", [.init(.homeBrightness,value:30,text:"客厅灯")],false),
                ("切到观影模式", [.init(.homeScene,text:"观影模式")],false)
            ]
            for (text,expected,immediate) in examples {
                let start = ContinuousClock.now
                do {
                    let targets = try HomeTargets(text,bindings:fixtures,rooms:[.bedroom:"switch.demo"])
                    let proposed = try await planner.plan(targets.current,context:[],state:targets.context,
                        mediaOnly:false,fixtures:targets.allowedNames)
                    let plan = try targets.resolve(proposed).checked(mediaOnly:false,desktop:true)
                    let direct = targets.allowsImmediateLighting(plan.steps)
                    report("plan-only \(model.label) \(text) matched=\(plan.steps == expected && direct == immediate) direct=\(direct) actions=\(plan.steps.map { $0.action.rawValue }) \(start.duration(to:.now))")
                } catch { report("plan-only \(text) failed") }
            }
            return
        }
        let defaults = UserDefaults.standard
        guard let host = defaults.string(forKey:"jarvis.listenHost"), Controller.addresses().contains(host),
              let key = try? PairingStore.load(), key.count == 32,
              let server = NSRunningApplication.runningApplications(withBundleIdentifier:"local.homejarvis.mac")
                .first(where:{ $0.processIdentifier != getpid() && $0.bundleURL == Bundle.main.bundleURL })
        else { report("unavailable"); return }
        let original = Pairing(host:host,port:8788,key:key)
        if CommandLine.arguments.contains("--benchmark") {
            func argValue(_ flag: String) -> String? {
                guard let idx = CommandLine.arguments.firstIndex(of: flag),
                      idx + 1 < CommandLine.arguments.count else { return nil }
                return CommandLine.arguments[idx + 1]
            }
            let pcmChat = argValue("--pcm-chat").flatMap { try? Data(contentsOf: URL(filePath: $0)) }
            let pcmHome = argValue("--pcm-home").flatMap { try? Data(contentsOf: URL(filePath: $0)) }
            let outPath = argValue("--benchmark-out")
            await JarvisBenchmark.run(pairing: original, pcmChat: pcmChat, pcmHome: pcmHome, outputPath: outPath, report: report)
            return
        }
        if CommandLine.arguments.contains("--realtime-voice-check") {
            guard let pcm = try? FileHandle.standardInput.read(upToCount: 480000), pcm.count >= 4800 else {
                report("invalid-24k-pcm")
                return
            }
            let pClient = PersistentClient()
            defer { pClient.disconnect() }
            @MainActor final class ProbeState {
                var readyEvent: (String, Bool)?
                var firstAudioAt: ContinuousClock.Instant?
                var audioBytes = 0
                var userTranscript = ""
                var assistantText = ""
                var toolLabels = [String]()
                var turnFeedback: Feedback?
                var interruptedAck = false
                var interruptSentAt: ContinuousClock.Instant?
                var interruptAckMs: Int64?
                var activePhase = 0 // 1 = voice read-only query, 2 = interrupt test
            }
            let state = ProbeState()

            pClient.onAudioDown = { data in
                state.audioBytes += data.count
                if state.activePhase == 1, state.firstAudioAt == nil {
                    state.firstAudioAt = .now
                } else if state.activePhase == 2, state.interruptSentAt == nil {
                    state.interruptSentAt = .now
                    pClient.sendControl(.interrupt)
                }
            }
            pClient.onEvent = { event in
                switch event {
                case .ready(let m, let enabled, _):
                    state.readyEvent = (m, enabled)
                case .userTranscript(_, let text, _):
                    state.userTranscript = text
                case .assistantTranscriptDelta(_, let delta):
                    state.assistantText += delta
                case .toolStatus(_, let label, _, let completed, _):
                    if completed { state.toolLabels.append(label) }
                case .turnDone(_, let fb):
                    if state.activePhase == 1 { state.turnFeedback = fb }
                case .interrupted:
                    if state.activePhase == 2, let sent = state.interruptSentAt {
                        let d = sent.duration(to: .now).components
                        state.interruptAckMs = d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
                        state.interruptedAck = true
                    }
                case .error(let msg):
                    report("realtime-error " + msg)
                default:
                    break
                }
            }

            pClient.connect(to: original)
            for _ in 0..<100 where state.readyEvent == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let ready = state.readyEvent else {
                report("realtime-voice-check connect-timeout")
                return
            }
            report("realtime-ready model=\(ready.0) enabled=\(ready.1)")
            guard ready.1 else { return }

            // Phase 1: Real 24kHz voice read-only home query (never switches any light).
            state.activePhase = 1
            let turn1 = UUID()
            let pressStart = ContinuousClock.now
            pClient.sendControl(.startTalk(turnID: turn1))
            let chunkBytes = 1920 // 40ms @ 24kHz Int16 mono
            var pressToFirstMs: Int64 = -1
            for offset in stride(from: 0, to: pcm.count, by: chunkBytes) {
                let slice = pcm.subdata(in: offset..<min(offset + chunkBytes, pcm.count))
                pClient.sendAudioUp(slice)
                if pressToFirstMs < 0 {
                    let d = pressStart.duration(to: .now).components
                    pressToFirstMs = d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
                }
                try? await Task.sleep(for: .milliseconds(35))
            }
            let commitAt = ContinuousClock.now
            pClient.sendControl(.commitTalk(turnID: turn1))

            for _ in 0..<400 where state.turnFeedback == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // Allow async input transcription to arrive if slightly after turnDone.
            if state.userTranscript.isEmpty {
                try? await Task.sleep(for: .milliseconds(400))
            }
            let firstAudioMs: Int64 = state.firstAudioAt.map {
                let d = commitAt.duration(to: $0).components
                return d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
            } ?? -1
            let totalMs: Int64 = {
                let d = commitAt.duration(to: .now).components
                return d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
            }()
            report("realtime-query press_to_first_frame_ms=\(pressToFirstMs) commit_to_first_audio_ms=\(firstAudioMs) total_ms=\(totalMs) audio_down_bytes=\(state.audioBytes)")
            report("realtime-transcript=\(state.userTranscript)")
            report("realtime-answer=\(state.turnFeedback?.answer ?? state.assistantText)")
            report("realtime-tools=\(state.toolLabels.joined(separator: " | "))")
            report("realtime-usage=\(state.turnFeedback?.usage ?? "none")")

            // Phase 2: Real interrupt test (ask a short story, interrupt immediately on first downlink audio packet).
            state.activePhase = 2
            let turn2 = UUID()
            pClient.sendControl(.textTurn(turnID: turn2, text: "用五句话介绍一下太阳系的八大行星"))
            for _ in 0..<240 where !state.interruptedAck {
                try? await Task.sleep(for: .milliseconds(50))
            }
            report("realtime-interrupt ok=\(state.interruptedAck) ack_ms=\(state.interruptAckMs ?? -1)")
            return
        }
        let client = Client()
        func send(_ request: Request, _ label: String) async -> Bool {
            let start = ContinuousClock.now
            var updates = 0
            let reply: Feedback? = await withCheckedContinuation { c in
                client.send(request,to:original) { _ in updates += 1 } done: { c.resume(returning:$0) }
            }
            guard let reply else { report(label + " offline"); return false }
            let elapsed = start.duration(to:.now)
            let actions = (reply.actions ?? []).joined(separator:" | ")
            report("\(label) \(elapsed) updates=\(updates) \(reply.provider ?? "") \(reply.transcript ?? "") \(reply.confidence ?? "") \(reply.answer ?? "") \(actions)")
            return true
        }
        if CommandLine.arguments.contains("--home-control-check") || CommandLine.arguments.contains("--room-check") {
            // Read-only prompts only. Explicit lighting commands now bypass approval.
            let queries = CommandLine.arguments.contains("--room-check")
                ? ["卧室灯现在开着吗","那小房间呢","那卧室的呢"]
                : ["客厅灯开着吗","厨房和过道的灯现在亮着吗"]
            for query in queries {
                let start = ContinuousClock.now
                let result: Feedback? = await withCheckedContinuation { done in
                    client.send(.text(query),to:original) { update in
                        if update.activity == .thinking || update.activity == .looking {
                            report("progress " + update.message)
                        }
                    } done: { done.resume(returning:$0) }
                }
                guard let result else { report("offline"); return }
                report("household \(query) \(start.duration(to:.now)) \(result.answer ?? "") pending=\(result.pending != nil)")
                if let id = result.pending {
                    guard await send(.cancel(id),"cancel") else { return }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--movie-transition-check") {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.tenvideo").first,
                  Media.isMovieWindow(app), let full = Media.fullScreen(app) else { report("no-player"); return }
            do {
                for op:MacAction in [full ? .exitFullScreen : .fullScreen, full ? .fullScreen : .exitFullScreen] {
                    guard Media.isMovieWindow(app) else { report("player-changed"); return }
                    let (message,_) = try await op.perform(target:app,foreground:app,automatic:true)
                    report("player " + message + " full=" + String(describing:Media.fullScreen(app)))
                    if op == .fullScreen {
                        let repeatOp = try await op.perform(target:app,foreground:app,automatic:true)
                        report("player repeated " + repeatOp.0)
                    }
                }
            } catch { report("player " + error.localizedDescription) }
            return
        }
        if CommandLine.arguments.contains("--movie-state-check") {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.tencent.tenvideo").first,
                  app.isActive else { report("player inactive"); return }
            report("player full=\(String(describing:Media.fullScreen(app))) movie=\(Media.isMovieWindow(app))")
            if let status = try? await Media.checkPlayback(app) { report("player " + status.message) }
            return
        }
        if CommandLine.arguments.contains("--movie-window-check") {
            _ = await send(.conversation("退出全屏"),"window")
            return
        }
        if CommandLine.arguments.contains("--realtime-check") || CommandLine.arguments.contains("--movie-check") {
            let movie = CommandLine.arguments.contains("--movie-check")
            let id = UUID(), start = ContinuousClock.now
            let interrupt = Client()
            var sent = false
            var watched = false
            let result:Feedback? = await withCheckedContinuation { done in
                client.send(.dictation(id),to:original) { update in
                    let preview = update.activity == .preview || update.activity == .searchReady
                    if movie && !preview {
                        report("stage \(start.duration(to:.now)) \(update.message)")
                    }
                    if update.observing != nil, !watched {
                        watched = true
                        report("watch \(start.duration(to:.now))")
                    }
                    if preview {
                        report("preview \(start.duration(to:.now)) \(update.message)")
                    }
                    if !movie && !sent && update.activity == .thinking {
                        sent = true
                        report("stop \(start.duration(to:.now))")
                        interrupt.send(.interrupt(id),to:original) { _ in }
                    }
                } done: { done.resume(returning:$0) }
                Task {
                    client.appendTranscript(movie ? "打开腾讯视频" : "打开计算器")
                    try? await Task.sleep(for:.milliseconds(750))
                    client.appendTranscript(movie ? "打开腾讯视频搜索三体" : "打开计算器，然后打开文本编辑")
                    try? await Task.sleep(for:.milliseconds(950))
                    client.appendTranscript(movie ? "打开腾讯视频搜索三体并播放正片" : "打开计算器，然后打开文本编辑，放到右半屏")
                    report("commit \(start.duration(to:.now))")
                    client.endVoice(cancel:false)
                }
            }
            report("result \(start.duration(to:.now)) \(result?.answer ?? result?.message ?? "offline") \(result?.actions ?? [])")
            return
        }
        if CommandLine.arguments.contains("--dialogue-check") {
            for line in ["给我的家庭影院取一个带星字的两字名字","刚才你取的名字是什么，解释一下寓意"] {
                guard await send(.conversation(line),"voice") else { return }
            }
            return
        }
        if CommandLine.arguments.contains("--conversation-check") {
            for query in ["客厅灯和厨房灯现在都开着吗","那过道的呢","先打开计算器，再打开文本编辑并把窗口放在左半屏","不对，改成右半屏","切回上一个应用","先别最小化"] {
                guard await send(.conversation(query),"voice") else { return }
            }
            return
        }
        if CommandLine.arguments.contains("--mac-check") {
            _ = await send(.text("打开计算器，然后把窗口居中"),"calculator")
            _ = await send(.text("把当前窗口最小化"),"mini")
            _ = await send(.text("还原刚才最小化的窗口"),"restore")
            _ = await send(.text("打开文本编辑，把窗口放在屏幕左半边"),"left")
            _ = await send(.text("把当前窗口移到右半边"),"right")
            _ = await send(.text("先别把当前窗口最小化"),"veto")
            return
        }
        if CommandLine.arguments.contains("--stop-check") {
            let stop = Client()
            var requested = false
            let result: Feedback? = await withCheckedContinuation { continuation in
                client.send(.text("先打开腾讯视频，然后查一下系统音量"),to:original) { update in
                    if update.activity == .thinking, !requested {
                        requested = true
                        stop.send(.stop,to:original) { _ in }
                    }
                } done: { continuation.resume(returning:$0) }
            }
            report("stop requested=\(requested) stopped=\(result?.message.contains("已停止") == true) steps=\(result?.actions?.count ?? 0)")
            _ = await send(.ping,"connected")
            return
        }
        if CommandLine.arguments.contains("--stream-check") {
            guard let pcm = try? FileHandle.standardInput.read(upToCount:384001),
                  (8000...384000).contains(pcm.count) else { report("invalid-audio"); return }
            let start = ContinuousClock.now
            var first = false, opened = false, count = 0
            let cancel = CommandLine.arguments.contains("--discard")
            let result: Feedback? = await withCheckedContinuation { continuation in
                client.send(.live,to:original) { update in
                    count += 1
                    if !first, update.transcript != nil {
                        first = true
                        report("partial \(start.duration(to:.now))")
                    }
                    if update.activity == .searchReady { report("focused \(start.duration(to:.now))") }
                    if !opened, update.activity == .preview {
                        opened = true
                        report("opened \(start.duration(to:.now))")
                    }
                } done: { continuation.resume(returning:$0) }
                Task {
                    for i in stride(from:0,to:pcm.count,by:2560) {
                        try? await Task.sleep(for:.milliseconds(80))
                        client.appendVoice(pcm.subdata(in:i..<min(i+2560,pcm.count)))
                    }
                    report("release \(start.duration(to:.now))")
                    client.endVoice(cancel:cancel)
                }
            }
            report("final \(start.duration(to:.now)) updates=\(count) steps=\(result?.actions?.count ?? 0) \(result?.answer ?? client.failure ?? "no-result")")
            return
        }
        if CommandLine.arguments.contains("--audio-only") {
            guard let pcm = try? FileHandle.standardInput.read(upToCount:384001),
                  (8000...384000).contains(pcm.count) else { report("invalid-audio"); return }
            _ = await send(.audio(pcm),"voice")
            return
        }
        if CommandLine.arguments.contains("--tencent-demo") {
            _ = await send(.text("打开腾讯视频搜索三体并播放正片"),"tencent")
            return
        }
        if CommandLine.arguments.contains("--media-check") {
            _ = await send(.text(CommandLine.arguments.contains("--resume") ? "继续播放" : "暂停一下"),"media")
            return
        }
        guard await send(.ping,"connected"),
              let audio = try? FileHandle.standardInput.read(upToCount:384001),
              (8000...384000).contains(audio.count),
              await send(.audio(audio),"audio"),
              await send(.text("帮我打凯腾讯视频"),"typo"),
              await send(.text("先别暂停"),"veto"),
              await send(.text("再切换到腾讯视频，然后帮我查一下系统音量"),"compound")
        else { return }
        report("READY_FOR_RESTART pid=\(server.processIdentifier)")
        for _ in 0..<450 {
            if server.isTerminated {
                try? await Task.sleep(for:.seconds(2))
                for _ in 0..<4 {
                    if await send(.ping,"reconnected") {
                        _ = await send(.text("帮我查一下当前的系统音量"),"after-restart")
                        return
                    }
                }
                return
            }
            try? await Task.sleep(for:.milliseconds(200))
        }
        report("restart-timeout")
    }

    private final class Preview: NSObject {
        var played = false
        @objc func play(_ sender: NSButton) { played = true }
    }

    // Exercise the selected visual provider with real AppKit controls, without sharing any desktop pixels.
    static func visual(_ report: (String) -> Void) async {
        for model: CloudModel in [BrainSettings.selection(.standard)?.1 ?? .terra] {
            guard let bytes = CloudSetup.keychain(model), let key = String(data:bytes, encoding:.utf8) else {
                report(model.rawValue + " unavailable"); continue
            }
            let brain = CloudBrain(model:model,key:key)
            let name = brain.visualModel.rawValue
            let view = NSView(frame:NSRect(x:0,y:0,width:800,height:400))
            let field = NSSearchField(frame:NSRect(x:200,y:320,width:400,height:42))
            field.placeholderString = "搜索片名"
            field.font = NSFont.systemFont(ofSize:22)
            view.addSubview(field)
            let preview = Preview()
            let button = NSButton(title:"三体 · 正片播放",target:preview,action:#selector(Preview.play(_:)))
            button.frame = NSRect(x:80,y:110,width:240,height:60)
            button.setButtonType(.toggle)
            button.bezelStyle = .regularSquare
            button.font = NSFont.systemFont(ofSize:22)
            var focused = false
            do {
                try await DesktopRoutine.drive(DesktopRoutine.tencent("三体",play:true),in:"com.tencent.tenvideo",
                                               automatic:true,search:true) { remaining, review in
                    guard !review, let step = remaining.first else { throw Problem.message("review") }
                    switch step {
                    case .click(let label):
                        let image = NSImage(size:view.bounds.size)
                        image.lockFocus()
                        NSColor.darkGray.setFill()
                        view.bounds.fill()
                        for case let item as NSControl in view.subviews {
                            NSColor.white.setFill()
                            NSBezierPath(roundedRect:item.frame,xRadius:10,yRadius:10).fill()
                            let title = item === field ? (focused ? field.stringValue : "搜索片名") : button.title
                            let label = NSAttributedString(string:title,attributes:[.font:NSFont.systemFont(ofSize:24),.foregroundColor:NSColor.black])
                            label.draw(at:.init(x:item.frame.midX-label.size().width/2,y:item.frame.midY-label.size().height/2))
                        }
                        image.unlockFocus()
                        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data:tiff),
                              let jpeg = rep.representation(using:.jpeg,properties:[:]) else { throw Problem.message("render") }
                        let start = ContinuousClock.now
                        let point = try await brain.locate(label,jpeg:jpeg)
                        let hit = CGPoint(x:point.x*800,y:(1-point.y)*400)
                        let target: NSView = focused ? button : field
                        report("\(name) \(label) \(start.duration(to:.now)) hit=\(target.frame.contains(hit))")
                        guard target.frame.contains(hit) else { throw Problem.message("miss") }
                        if focused { button.performClick(nil) } else { focused = true }
                    case .type(let text):
                        guard focused else { throw Problem.message("focus") }
                        field.stringValue = text
                    case .enter:
                        guard field.stringValue == "三体" else { throw Problem.message("query") }
                        view.addSubview(button)
                    }
                }
                report("\(name) fixture-play=\(preview.played)")
            } catch { report(name + " fixture-failed " + error.localizedDescription) }
        }
    }
}
