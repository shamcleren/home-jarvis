import Foundation
import Testing
import JarvisLink
@testable import HomeJarvis
@testable import JarvisCore

@Test func desktopIntents() throws {
    #expect(Intent.parse("打开腾讯视频搜索播放三体") == .search("三体", play: true))
    #expect(Intent.parse("打开腾讯视频") == .open("腾讯视频"))
    #expect(Intent.parse("打开Orca发送消息你好") == .orca("你好"))
    #expect(Intent.parse("打开 Orca 发送消息 你好 Mac") == .orca("你好 Mac"))
    #expect(Intent.parse("点击播放") == .click("播放"))
    #expect(Intent.parse("先别暂停") == nil)
    #expect(Intent.parse("不要点击发送") == nil)
    #expect(Intent.parse("输入命令\n") == nil)
    #expect(Intent.parse("按回车吧") == nil)
    #expect(Intent.parse("输入") == nil)
    #expect(Intent.parse("搜索") == nil)
    #expect(Pairing.isLAN("192.168.1.1"))
    #expect(!Pairing.isLAN("192.168.1.1.example.com"))
    #expect(!Pairing.isLAN("8.8.8.8"))
}

@Test @MainActor func gates() async {
    let controller = Controller { _,_ in throw Problem.message("未授权辅助功能") }
    let denied = await controller.handle(text: "暂停一下")
    #expect(denied.message.contains("未授权辅助功能"))
    #expect(controller.history.turns.last?.request == "暂停一下")
    #expect(controller.history.turns.last?.warning == true)
    let off = await controller.handle(text: "打开腾讯视频")
    #expect(off.message.contains("开启桌面控制"))
    let noPending = await controller.handle(.confirm(UUID()))
    #expect(noPending.message.contains("失效"))
    let silence = await controller.handle(.audio(Data()))
    #expect(silence.message.contains("音频"))
    let reject = await controller.handle(text: "先别暂停")
    #expect(reject.message.contains("保持不变"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_FIXTURES"] != nil))
@MainActor func phoneToPlayer() async throws {
    let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["JARVIS_FIXTURES"]))
    var calls = [ToolCall]()
    let controller = Controller { step,_ in
        calls.append(step)
        return "已记录 " + step.action.rawValue
    }
    let client = Client()
    controller.start("127.0.0.1")
    defer { controller.stop() }
    for _ in 0..<60 where controller.pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pairing = try #require(controller.pairing)
    for line in ["继续播放","先别暂停","暂停一下","快进三十秒","倒退十秒"] {
        let data = try Data(contentsOf: folder.appending(path: line + ".pcm"))
        let before = calls.count
        let start = ContinuousClock.now
        let reply = await withCheckedContinuation { c in
            client.send(.audio(data), to: pairing) { c.resume(returning: $0) }
        }
        let message = try #require(reply).message
        print("TLS", line, message, start.duration(to: .now))
        #expect(message.contains("Mac 收到「"))
        #expect(message.contains("最低") && message.contains("平均"))
        if let expected = Command.parse(line)?.call {
            #expect(calls.count == before + 1)
            #expect(calls.last == expected)
        } else { #expect(calls.count == before) }
    }
    #expect(calls.count == 4)
}

@Test @MainActor func interruptPairedTaskFromSecondConnection() async throws {
    var completed = false
    let controller = Controller { _,_ in
        try await Task.sleep(for:.seconds(2))
        completed = true
        return "不应执行"
    }
    let bar = QuickPaletteModel(controller)
    controller.start("127.0.0.1")
    defer { controller.stop() }
    for _ in 0..<60 where controller.pairing == nil { try await Task.sleep(for:.milliseconds(50)) }
    let pair = try #require(controller.pairing)
    let client = Client(), stop = Client()
    var requested = false
    let result: Feedback? = await withCheckedContinuation { continuation in
        client.send(.text("暂停一下"),to:pair) { update in
            if !requested {
                #expect(update.inProgress == true)
                #expect(bar.notice?.isFinal == false)
                requested = true
                stop.send(.stop,to:pair) { _ in }
            }
        } done: { continuation.resume(returning:$0) }
    }
    #expect(requested && !completed)
    #expect(result?.message.contains("已停止") == true)
    #expect(bar.notice?.text.contains("已停止") == true)
    #expect(!controller.busy)
}

@Test @MainActor func changeCourseWhileRunning() async throws {
    var completed = [Tool]()
    let controller = Controller { call,_ in
        if call.action == .pause { try await Task.sleep(for:.seconds(2)) }
        completed.append(call.action)
        return call.action.rawValue
    }
    let first = Task { await controller.handle(.text("暂停一下")) }
    for _ in 0..<100 where !controller.busy { try await Task.sleep(for:.milliseconds(5)) }
    await controller.steer("下一首")
    let result = await first.value
    #expect(result.warning == true)
    #expect(completed == [.nextTrack])
    #expect(controller.history.turns.count == 2)
    #expect(controller.history.turns.first?.warning == true)
    #expect(controller.history.turns.last?.request == "下一首")
}

@Test func palettePlacementAcrossDisplays() {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    let paletteSize = CGSize(width: 520, height: 64)
    let pillSize = CGSize(width: 108, height: 34)

    let topCenter = PalettePlacement.topCenterOrigin(size: paletteSize, in: primary)
    #expect(topCenter == CGPoint(x: 460, y: 900 - 64 - 14))

    let topRight = PalettePlacement.topRightOrigin(size: pillSize, in: primary)
    #expect(topRight == CGPoint(x: 1440 - 108 - 14, y: 900 - 34 - 14))

    let clamped = PalettePlacement.clampedOrigin(
        for: CGPoint(x: 3350, y: 1060),
        size: pillSize,
        primary: primary,
        displays: [primary, secondary]
    )
    #expect(clamped == CGPoint(x: 1440 + 1920 - 108 - 8, y: 1080 - 34 - 8))

    let disconnected = PalettePlacement.clampedOrigin(
        for: CGPoint(x: 2000, y: 200),
        size: pillSize,
        primary: primary,
        displays: [primary]
    )
    #expect(disconnected == topRight)
}
