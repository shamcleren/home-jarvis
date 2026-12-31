import AppKit
import JarvisCore
import JarvisLink

/// Opt-in tests run as a second signed process. Pairing bytes never leave memory.
@MainActor enum LiveCheck {
    static func pair(_ report: @escaping (String) -> Void) async {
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
        if CommandLine.arguments.contains("--household-plan") {
            guard let key = BrainSettings.load(.helium) else { report("unavailable"); return }
            let planner = BrainSettings.brain(model:.helium,visual:.helium,key:key)
            let examples:[(String,[ToolCall])] = [
                ("帮忙把客厅的灯打开", [.init(.homeOn,text:"客厅灯")]),
                ("客厅的灯调到百分之三十", [.init(.homeBrightness,value:30,text:"客厅灯")]),
                ("关一下客厅灯", [.init(.homeOff,text:"客厅灯")]),
                ("先别关客厅灯", []),
                ("我要看电影，切到观影模式", [.init(.homeScene,text:"观影模式")])
            ]
            // Fixtures only. No HA endpoint, client, desktop or device action.
            for (text,expected) in examples {
                let start = ContinuousClock.now
                do {
                    let plan = try await planner.plan(text,context:[],state:"家庭别名 灯 客厅灯、场景 观影模式",mediaOnly:false)
                        .checked(mediaOnly:false,desktop:true)
                    report("plan-only \(text) matched=\(plan.steps == expected) \(start.duration(to:.now))")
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
        if CommandLine.arguments.contains("--home-control-check") {
            // The test client has no path to approve a device write.
            for query in ["家里哪些灯开着","打开客厅灯，关掉厨房灯","先别开过道灯"] {
                let start = ContinuousClock.now
                let result: Feedback? = await withCheckedContinuation { done in
                    client.send(.text(query),to:original) { done.resume(returning:$0) }
                }
                guard let result else { report("offline"); return }
                report("household \(query) \(start.duration(to:.now)) \(result.answer ?? "") pending=\(result.pending != nil)")
                if let id = result.pending {
                    guard await send(.cancel(id),"cancel") else { return }
                }
            }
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
                    if update.message.contains("正在理解"), !requested {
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
                    if update.message.contains("已聚焦") { report("focused \(start.duration(to:.now))") }
                    if !opened, update.message.contains("边听边做") {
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

    // Exercise both visual providers with real AppKit controls, without sharing any desktop pixels.
    static func visual(_ report: (String) -> Void) async {
        for model: CloudModel in [.helium] {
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
