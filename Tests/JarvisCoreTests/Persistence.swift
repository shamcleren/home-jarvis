import Foundation
import Testing
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

@Test func conversationalTranscription() {
    let low = Utterance(text:"先别暂停。",scores:[0.01,0.36])
    #expect(!low.clear)
    #expect(low.hasSpeech)
    #expect(Utterance(text:"往回倒半分钟", scores:[]).hasSpeech)
    #expect(!Utterance(text:" ，。？！", scores:[1]).hasSpeech)
}

@Test @MainActor func workflowAndConfirmation() async throws {
    let steps = DesktopRoutine.tencent("三体",play:true)
    var actual = [Step]()
    try await DesktopRoutine.drive(steps,in:"com.tencent.tenvideo",automatic:true,search:true) { remaining, review in
        #expect(!review)
        actual.append(remaining[0])
    }
    #expect(actual == steps && actual.count == 4)
    var prompts = [Bool]()
    try await DesktopRoutine.drive([.click("消息输入框"),.type("模拟文字"),.enter],in:"com.stablyai.orca",automatic:true,search:false) { _,review in
        prompts.append(review)
    }
    #expect(prompts == [false,false,true])
    prompts = []
    try await DesktopRoutine.drive(steps,in:"com.tencent.tenvideo",automatic:false,search:true) { _,review in
        prompts.append(review)
    }
    #expect(prompts == [true])
    for label in ["发送","确认删除","购买并播放","支付","发送到输入框"] {
        #expect(DesktopRoutine.needsReview(.click(label),in:"test",automatic:true))
    }
    #expect(DesktopRoutine.needsReview(.enter,in:"com.stablyai.orca",automatic:true,search:true))
    #expect(DesktopRoutine.needsReview(.type("test\n"),in:"test",automatic:true))
    let plan = Plan(reply:"好",steps:[.init(.openApp,text:"示例"),.init(.click,text:"搜索框"),.init(.type,text:"文字"),.init(.enter)])
    _ = try plan.checked(mediaOnly:false,desktop:true)
}

@Test @MainActor func savedSwitches() throws {
    let suite = "local.homejarvis.tests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:suite))
    defer { defaults.removePersistentDomain(forName:suite) }
    let noKeychainCompatible = CompatibleSettings.CredentialStore(
        load: { _ in Issue.record("savedSwitches must not touch compatible Keychain"); return nil },
        save: { _, _ in Issue.record("savedSwitches must not write compatible Keychain") },
        delete: { _ in Issue.record("savedSwitches must not delete compatible Keychain") }
    )
    let noKeychainSpeech = LocalSpeechSettings.CredentialStore(
        load: { _ in Issue.record("savedSwitches must not touch speech Keychain"); return nil },
        save: { _, _ in Issue.record("savedSwitches must not write speech Keychain") },
        delete: { _ in Issue.record("savedSwitches must not delete speech Keychain") }
    )
    let noKeychainCloud: (CloudModel) -> String? = { _ in
        Issue.record("savedSwitches must not touch cloud Keychain")
        return nil
    }
    let controller = Controller()
    controller.restoreBrain(
        defaults:defaults,
        compatibleStore:noKeychainCompatible,
        speechStore:noKeychainSpeech,
        cloudKeyLoader:noKeychainCloud
    )
    controller.configure(CloudBrain(model:.astra,key:"fixture"),vision:true)
    #expect(controller.desktopEnabled && controller.automatic && controller.cloudVision)
    controller.desktopEnabled = false
    #expect(controller.movieFullScreen)
    controller.movieFullScreen = false
    controller.automatic = false
    controller.setCloudVision(false)
    let next = Controller()
    next.restoreBrain(
        defaults:defaults,
        compatibleStore:noKeychainCompatible,
        speechStore:noKeychainSpeech,
        cloudKeyLoader:noKeychainCloud
    )
    #expect(!next.desktopEnabled && !next.automatic)
    #expect(!next.movieFullScreen)
    #expect(defaults.object(forKey:"jarvis.cloudVision") as? Bool == false)
}

@Test @MainActor func streamingAndRestart() async throws {
    let server = Remote()
    let client = Client()
    let key = Remote.newKey()
    defer { server.stop() }
    var first: Pairing?
    var updates = [String]()
    func bind(_ port: UInt16, _ secret: Data) async throws -> Pairing {
        first = nil
        try server.start(host:"127.0.0.1",port:port,key:secret) { first = $0 } handle: { _, progress in
            progress(Feedback("听到了",inProgress:true))
            progress(Feedback("第一步完成",inProgress:true))
            return Feedback("结束")
        }
        for _ in 0..<60 where first == nil { try await Task.sleep(for:.milliseconds(50)) }
        return try #require(first)
    }
    func send(_ pair: Pairing) async -> Feedback? {
        await withCheckedContinuation { c in
            client.send(.text("测试"),to:pair) { updates.append($0.message) } done: { c.resume(returning:$0) }
        }
    }
    let initial = try await bind(0,key)
    let firstReply = await send(initial)
    #expect(firstReply?.message == "结束")
    #expect(updates == ["听到了","第一步完成"])
    server.stop()
    try await Task.sleep(for:.milliseconds(200))
    let start = ContinuousClock.now
    let noReply = await send(initial)
    #expect(noReply == nil)
    #expect(client.failure != nil)
    #expect(start.duration(to:.now) < .seconds(7))
    _ = try await bind(initial.port,key)
    let second = await send(initial)
    #expect(second?.message == "结束")
    server.stop()
    try await Task.sleep(for:.milliseconds(200))
    let changed = try await bind(initial.port,Remote.newKey())
    let old = await send(initial)
    #expect(old == nil)
    let new = await send(changed)
    #expect(new?.message == "结束")
}

@Test func timelineRetainsTurns() {
    var history = Timeline()
    history.begin("语音")
    history.update(Feedback("理解中",transcript:"上一首",inProgress:true))
    #expect(history.turns.first?.stage == "理解中")
    history.update(Feedback("已发出",answer:"好",actions:["上一曲"]))
    history.begin("先别暂停")
    history.update(Feedback("保持不变"))
    #expect(history.turns.map(\.request) == ["上一首","先别暂停"])
    #expect(history.turns[0].actions == ["上一曲"])
    #expect(history.turns[0].answer == "好")
    #expect(history.turns[1].stage == nil)
    for n in 1...40 {
        history.begin(String(n))
        history.update(Feedback("未连接",warning:true))
    }
    #expect(history.turns.count == 30)
    #expect(history.turns.first?.request == "11")
    #expect(history.turns.last?.warning == true)
}

@Test @MainActor func stopCancelsRemainingActions() async throws {
    let controller = Controller { _,_ in
        try await Task.sleep(for:.seconds(5))
        return "不应执行"
    }
    let running = Task { await controller.handle(.text("下一首")) }
    for _ in 0..<30 where !controller.busy { try await Task.sleep(for:.milliseconds(10)) }
    #expect(controller.busy)
    _ = await controller.handle(.stop)
    let reply = await running.value
    #expect(reply.warning == true)
    #expect(!controller.busy)
    #expect(controller.history.turns.last?.stage == nil)
    #expect(controller.history.turns.last?.actions.isEmpty == true)
}
