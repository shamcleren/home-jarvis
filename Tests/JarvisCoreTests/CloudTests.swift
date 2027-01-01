import Foundation
import Testing
import JarvisLink
@testable import JarvisCore
@testable import HomeJarvis

private typealias Object = [String:Any]

private func envelope(_ arguments: String, model: CloudModel = .helium, name: String = "home_plan",
                      complete: Bool = true, count: Int = 1) throws -> Data {
    if model.isGoogle {
        let args = try JSONSerialization.jsonObject(with: Data(arguments.utf8))
        let part: Object = ["functionCall":["name":name, "args":args] as Object]
        let candidate: Object = ["finishReason":complete ? "STOP" : "MAX_TOKENS",
                                 "content":["parts":Array(repeating:part,count:count)]]
        return try JSONSerialization.data(withJSONObject:["candidates":[candidate]])
    }
    let call: Object = ["type":"function_call","name":name,"arguments":arguments,"status":"completed"]
    let items: [Object] = [["type":"reasoning","summary":[]]] + Array(repeating:call,count:count)
    let response: Object = ["status":complete ? "completed" : "incomplete", "output":items]
    return try JSONSerialization.data(withJSONObject:response)
}

private func respond(_ steps: [ToolCall], model: CloudModel = .helium) throws -> (Data, Int) {
    let bytes = try JSONEncoder().encode(Plan(reply:"让我来处理。", steps:steps))
    return (try envelope(String(decoding:bytes, as:UTF8.self),model:model), 200)
}

private func parts(_ body: Object, google: Bool) throws -> [Object] {
    let messages = try #require(body[google ? "contents" : "input"] as? [Object])
    return try #require(messages.last?[google ? "parts" : "content"] as? [Object])
}

private func payload(_ request: URLRequest) throws -> [String:Any] {
    let body = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with:body) as? [String:Any])
}

@Test(arguments: CloudModel.allCases)
func providerRequests(_ model: CloudModel) async throws {
    let brain = CloudBrain(model:model, key:"fixture") { request in
        #expect(request.url?.scheme == "https")
        let body = try payload(request)
        let tools = try #require(body["tools"] as? [Object])
        #expect(body["messages"] == nil && body["temperature"] == nil && body["top_p"] == nil)
        #expect(body["max_tokens"] == nil && body["reasoning_effort"] == nil)
        if model.isGoogle {
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/\(model.rawValue):generateContent")
            #expect(request.value(forHTTPHeaderField:"x-goog-api-key") == "fixture")
            #expect(request.value(forHTTPHeaderField:"Authorization") == nil)
            let generation = try #require(body["generationConfig"] as? Object)
            #expect(generation["temperature"] == nil && generation["topP"] == nil)
            #expect((generation["thinkingConfig"] as? Object)?["thinkingLevel"] as? String == (model == .helium ? "MINIMAL" : "LOW"))
            let function = try #require((tools.first?["functionDeclarations"] as? [Object])?.first)
            #expect(function["parametersJsonSchema"] != nil)
            let config = try #require((body["toolConfig"] as? Object)?["functionCallingConfig"] as? Object)
            #expect(config["mode"] as? String == "ANY")
            #expect(config["allowedFunctionNames"] as? [String] == ["home_plan"])
        } else {
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer fixture")
            #expect(request.value(forHTTPHeaderField:"x-goog-api-key") == nil)
            #expect(body["model"] as? String == model.rawValue)
            #expect(body["store"] as? Bool == false)
            #expect(tools.first?["strict"] as? Bool == true)
            #expect(tools.first?["name"] as? String == "home_plan")
            #expect((body["reasoning"] as? Object)?["effort"] as? String == (model == .astra ? "low" : "none"))
            #expect(body["max_output_tokens"] != nil && body["max_completion_tokens"] == nil)
        }
        return try respond([ToolCall(.seek, value:-15)],model:model)
    }
    let plan = try await brain.plan("往回一点，十五秒", context:[], state:"播放中", mediaOnly:false)
    #expect(plan.steps == [ToolCall(.seek, value:-15)])
}

@Test(arguments: [CloudModel.helium, .astra])
func malformedOrTruncatedPlans(_ model: CloudModel) async throws {
    let ok = #"{"reply":"好","steps":[]}"#
    for output in [try envelope(ok, model:model, name:"other"), try envelope(ok, model:model, complete:false),
                   try envelope(ok, model:model, count:2),
                   try envelope(#"{"reply":"好","steps":[{"action":"shell","text":"example","value":0}]}"#,model:model)] {
        let brain = CloudBrain(model:model, key:"fixture") { _ in (output,200) }
        await #expect(throws: Problem.self) { try await brain.plan("测试",context:[],state:"",mediaOnly:false) }
    }
    let errorBrain = CloudBrain(model:.astra, key:"fixture") { _ in (Data("private response".utf8),429) }
    do { _ = try await errorBrain.plan("测试", context:[], state:"",mediaOnly:true); Issue.record("unexpected success") }
    catch { #expect(error.localizedDescription.contains("429")); #expect(!error.localizedDescription.contains("private")) }
}

@Test func wholePlanValidation() {
    for steps in [[ToolCall(.seek, value:3601)], [.init(.systemVolume, value:150)],
                  [.init(.pause),.init(.enter),.init(.play)], [.init(.type,text:"test\n")],
                  Array(repeating:ToolCall(.pause),count:7)] {
        #expect(throws: Problem.self) { try Plan(reply:"好",steps:steps).checked(mediaOnly:false, desktop:true) }
    }
    #expect(throws: Problem.self) { try Plan(reply:"好",steps:[.init(.click,text:"确认")]).checked(mediaOnly:false,desktop:false) }
}

@Test(arguments: CloudModel.allCases)
func cloudWindowCoordinates(_ visual: CloudModel) async throws {
    let model: CloudModel = visual.isGoogle ? .helium : .astra
    let brain = CloudBrain(model:model,visualModel:visual,key:"fixture") { request in
        let body = try payload(request)
        let content = try parts(body,google:visual.isGoogle)
        if visual.isGoogle {
            #expect(content.last?["inlineData"] != nil)
            #expect(request.url?.path.contains(visual.rawValue) == true)
        } else {
            #expect(content.last?["type"] as? String == "input_image")
            #expect(body["model"] as? String == visual.rawValue)
        }
        return (try envelope(#"{"x":320,"y":70,"answer":"顶部搜索框"}"#, model:visual, name:"inspect_window"),200)
    }
    let point = try await brain.locate("搜索框",jpeg:Data([1]))
    #expect(point == CGPoint(x:0.32,y:0.07))
    let unsure = CloudBrain(model:.astra,key:"fixture") { _ in
        (try envelope(#"{"x":-1,"y":-1,"answer":"不确定"}"#,model:.astra,name:"inspect_window"),200)
    }
    await #expect(throws: Problem.self) { try await unsure.locate("搜索框",jpeg:Data([1])) }
}

@Test func modelRouting() {
    #expect(CloudBrain(model:.astra,key:"fixture").visualModel == .astra)
    #expect(CloudBrain(model:.helium,key:"fixture").visualModel == .helium)
    #expect(CloudBrain(model:.helium,visualModel:.astra,key:"fixture").visualModel == .astra)
    #expect(CloudBrain(model:.astra,visualModel:.neon,key:"fixture").visualModel == .neon)
    #expect(CloudModel.allCases == [.helium,.neon,.luna,.terra,.astra])
    #expect(CloudModel.neon.service == CloudModel.helium.service)
    #expect(CloudModel.neon.service != CloudModel.astra.service)
}

@Test @MainActor func shortcutCloudScope() async {
    var sent = false
    let controller = Controller { _,_ in sent = true; return "意外动作" }
    controller.desktopEnabled = true
    controller.configure(CloudBrain(model:.helium, key:"fixture") { _ in
        try respond([.init(.seek,value:15),.init(.openApp,text:"测试应用")])
    },vision:true)
    let message = await controller.shortcutCommand("调音量再打开应用")
    #expect(message.contains("仅允许全局媒体"))
    #expect(!sent)
    #expect(controller.target == nil)
    controller.configure(CloudBrain(model:.astra,key:"fixture") { _ in try respond([.init(.seek,value:10)],model:.astra) },vision:false)
    for text in ["先别暂停。","算了，别动！","不要暂停"] {
        let reply = await controller.handle(.text(text))
        #expect(reply.message.contains("保持不变"))
        #expect(reply.actions == [])
        #expect(!sent)
    }
}

@Test @MainActor func cloudMockWithMediaHistory() async throws {
    var calls = [ToolCall]()
    let controller = Controller { step,_ in
        calls.append(step)
        return step.action.rawValue + " " + String(step.value)
    }
    controller.configure(CloudBrain(model:.helium,key:"fixture") { request in
        let content = try parts(payload(request), google:true)
        let input = try #require(content.first?["text"] as? String)
        let obj = try #require(JSONSerialization.jsonObject(with:Data(input.utf8)) as? [String:Any])
        let history = try #require(obj["history"] as? [String])
        let current = try #require(obj["current"] as? String)
        if current == "再往前一点" {
            #expect(history.count == 1)
            #expect(history.first?.contains("半分钟") == true)
            return try respond([.init(.seek,value:5)])
        }
        #expect(history.isEmpty)
        if current.contains("半分钟") {
            return try respond([.init(.pause),.init(.seek,value:-30),.init(.nextTrack)])
        }
        return try respond([.init(.previousTrack)])
    },vision:false)
    let first = await controller.shortcutCommand("先暂停一下，往回倒半分钟，然后下一首")
    #expect(first.contains("seek -30"))
    #expect(calls == [.init(.pause),.init(.seek,value:-30),.init(.nextTrack)])
    _ = await controller.shortcutCommand("再往前一点")
    #expect(calls.last == .init(.seek,value:5))
    let phone = await controller.handle(.text("上一首"))
    #expect(phone.transcript == "上一首")
    #expect(phone.provider == CloudModel.helium.label)
    #expect(phone.actions == ["previousTrack 0"])
    #expect(controller.history.turns.last?.request == "上一首")
    controller.clearHistory()
    #expect(controller.history.turns.isEmpty)
    let encoded = try JSONEncoder().encode(phone)
    #expect(try JSONDecoder().decode(Feedback.self,from:encoded).answer == "让我来处理。")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_FIXTURES"] != nil))
@MainActor func pairedVoiceToCloudMock() async throws {
    let folder = URL(filePath:try #require(ProcessInfo.processInfo.environment["JARVIS_FIXTURES"]))
    var calls = [ToolCall]()
    let controller = Controller { step,_ in
        calls.append(step)
        return "请求快进 \(step.value) 秒"
    }
    controller.configure(CloudBrain(model:.astra,key:"fixture") { request in
        let content = try parts(payload(request), google:false)
        let input = try #require(content.first?["text"] as? String)
        #expect(input.contains("快进"))
        #expect(input.utf8.count < 1024)
        return try respond([.init(.seek,value:30)],model:.astra)
    },vision:false)
    controller.start("127.0.0.1")
    defer { controller.stop() }
    for _ in 0..<60 where controller.pairing == nil { try await Task.sleep(for:.milliseconds(50)) }
    let pair = try #require(controller.pairing)
    let client = Client()
    let bytes = try Data(contentsOf:folder.appending(path:"快进三十秒.pcm"))
    let feedback = await withCheckedContinuation { c in
        client.send(.audio(bytes),to:pair) { c.resume(returning:$0) }
    }
    let reply = try #require(feedback)
    #expect(reply.provider == "GPT-6.3 Astra")
    #expect(reply.transcript?.contains("快进") == true)
    #expect(reply.confidence?.contains("平均") == true)
    #expect(reply.actions?.first?.contains("30 秒") == true)
    #expect(calls == [.init(.seek,value:30)])
}

@Test @MainActor func systemAudioReadOnly() throws {
    let state = try SystemAudio.perform(.init(.systemStatus))
    print("SystemAudio", state)
    #expect(state.contains("系统音量"))
}

@Test @MainActor func testPanelVisionProbe() async throws {
    let brain = CloudBrain(model:.astra,key:"fixture") { request in
        let body = try payload(request)
        #expect(body["model"] as? String == "gpt-6.3-astra")
        return (try envelope(#"{"x":810,"y":500,"answer":"蓝色"}"#,model:.astra,name:"inspect_window"),200)
    }
    let result = try await BrainSettings.checkVision(brain)
    #expect(result.contains("通过") && result.contains("Astra"))
}

@Test @MainActor func setupFieldValidation() throws {
    let dummy = String(repeating:"x",count:24)
    let a = "GEMINI_API_KEY=\(dummy)"
    let b = "OPENAI_API_KEY=\"\(dummy)\""
    let pair = try CloudSetup.readFields(a + "\r\n" + b + "\r\n")
    #expect(pair.count == 2)
    #expect(pair["OPENAI_API_KEY"] == dummy)
    for malformed in [a, a+"\n"+a, a+"\n"+b+"\nEXTRA=value", b+"\nGEMINI_API_KEY=short"] {
        #expect(throws: CloudSetup.Failure.self) { try CloudSetup.readFields(malformed) }
    }
}

@Test func migrateRetiredSelections() throws {
    let suite = "local.homejarvis.migration." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:suite))
    defer { defaults.removePersistentDomain(forName:suite) }
    #expect(BrainSettings.selection(defaults) == nil)
    for previous in ["gemini-4-hydrogen"] {
        defaults.set(previous,forKey:BrainSettings.preference)
        defaults.set(CloudModel.astra.rawValue,forKey:BrainSettings.visualPreference)
        let result = try #require(BrainSettings.selection(defaults))
        #expect(result.0 == .helium && result.1 == .helium)
        #expect(defaults.string(forKey:BrainSettings.visualPreference) == "gemini-4-helium")
    }
    defaults.set(CloudModel.astra.rawValue,forKey:BrainSettings.visualPreference)
    #expect(BrainSettings.selection(defaults)?.1 == .astra)
    defaults.set("gpt-6-luna",forKey:BrainSettings.preference)
    defaults.removeObject(forKey:BrainSettings.visualPreference)
    #expect(BrainSettings.selection(defaults)?.0 == .luna)
    #expect(BrainSettings.selection(defaults)?.1 == .terra)
    defaults.set("gpt-6.3-astra",forKey:BrainSettings.visualPreference)
    #expect(BrainSettings.selection(defaults)?.1 == .astra)
}

@Test(arguments: CloudModel.allCases)
func credentialIsolation(_ daily: CloudModel) async throws {
    for visual in CloudModel.allCases {
        let brain = CloudBrain(model:daily,visualModel:visual,key:"day",visualKey:"eye") { request in
            let expected = daily.isGoogle == visual.isGoogle ? "day" : "eye"
            let auth = request.value(forHTTPHeaderField:"Authorization")
            let google = request.value(forHTTPHeaderField:"x-goog-api-key")
            #expect(google == (visual.isGoogle ? expected : nil))
            #expect(auth == (visual.isGoogle ? nil : "Bearer " + expected))
            return (try envelope(#"{"x":520,"y":100,"answer":"搜索"}"#,model:visual,name:"inspect_window"),200)
        }
        _ = try await brain.locate("测试",jpeg:Data([1]))
        if daily.isGoogle != visual.isGoogle {
            let absent = CloudBrain(model:daily,visualModel:visual,key:"day") { _ in
                Issue.record("Missing provider credential reached the network")
                return (Data(),500)
            }
            await #expect(throws: Problem.self) { try await absent.locate("测试",jpeg:Data([1])) }
        }
    }
}

@Test @MainActor func phoneAndFloatingBarShareContext() async throws {
    let controller = Controller { step,_ in step.action.rawValue }
    controller.configure(CloudBrain(model:.helium,key:"fixture") { request in
        let content = try parts(payload(request),google:true)
        let input = try #require(content.first?["text"] as? String)
        let obj = try #require(JSONSerialization.jsonObject(with:Data(input.utf8)) as? Object)
        let history = try #require(obj["history"] as? [String])
        if (obj["current"] as? String) == "再来一次" {
            #expect(history.count == 1)
            #expect(history.first?.contains("上一首") == true)
        }
        return try respond([.init(.previousTrack)])
    },vision:false)
    let bar = QuickPaletteModel(controller)
    _ = await controller.handle(.text("上一首"))
    #expect(bar.notice?.text.contains("上一首") == true)
    #expect(bar.notice?.text.contains("previousTrack") == true)
    bar.draftText = "再来一次"
    bar.submitDraft()
    for _ in 0..<100 where controller.history.turns.count < 2 || controller.busy {
        try await Task.sleep(for:.milliseconds(10))
    }
    #expect(controller.history.turns.count == 2)
    #expect(controller.history.turns.last?.actions == ["previousTrack"])
    #expect(bar.notice?.text.contains("再来一次") == true)
    #expect(bar.notice?.isFinal == true)
}

@Test @MainActor func shortConversationAndCancellation() async throws {
    let controller = Controller { _,_ in Issue.record("对话误触操作"); return "" }
    controller.configure(CloudBrain(model:.helium,key:"fixture") { request in
        let input = try #require(try parts(payload(request),google:true).first?["text"] as? String)
        let obj = try #require(JSONSerialization.jsonObject(with:Data(input.utf8)) as? Object)
        let history = try #require(obj["history"] as? [String])
        switch obj["current"] as? String {
        case "然后呢": #expect(history.first?.contains("开头") == true)
        case "再讲一段": #expect(history.count == 2 && history.first?.contains("然后呢") == true)
        case "新话题": #expect(history.isEmpty)
        default: break
        }
        return try respond([])
    },vision:false)
    for text in ["开头","然后呢","接着讲","再讲一段","算了","新话题"] {
        let result = await controller.handle(.conversation(text))
        #expect(result.warning != true && result.answer != nil)
    }
}

@Test @MainActor func macPreflightAndPreviousApp() async throws {
    let controller = Controller { _,_ in Issue.record("计划校验前产生副作用"); return "" }
    controller.desktopEnabled = true
    controller.automatic = true
    controller.configure(CloudBrain(model:.helium,key:"fixture") { _ in
        try respond([.init(.pause),.init(.openApp,text:"不存在的测试程序314159")])
    },vision:false)
    let missing = await controller.handle(.text("先暂停再打开测试程序"))
    #expect(missing.warning == true && missing.message.contains("未开始"))
    controller.configure(CloudBrain(model:.helium,key:"fixture") { _ in
        try respond([.init(.macAction,text:"previousApp")])
    },vision:false)
    let previous = await controller.handle(.text("切回刚才的应用"))
    #expect(previous.warning == true && previous.message.contains("上一个应用不可用"))
}

private actor SwitchHouse {
    var changes = [String]()
    var failSecond = false
    func simulateFailure() { failSecond = true }
    func send(_ request:URLRequest) throws -> (Data,Int) {
        if request.httpMethod == "POST" {
            let data = try #require(request.httpBody)
            let body = try JSONDecoder().decode([String:String].self,from:data)
            let name = try #require(body["entity_id"])
            if failSecond && name == "switch.b" { return (Data(),503) }
            changes.append(name)
            return (Data("[]".utf8),200)
        }
        let name = try #require(request.url?.lastPathComponent)
        var obj:Object = ["entity_id":name,"state":changes.contains(name) ? "on" : "off"]
        if name == "switch.both" { obj["attributes"] = ["entity_id":["switch.a","switch.b"]] }
        return (try JSONSerialization.data(withJSONObject:obj),200)
    }
}

@Test @MainActor func multipleRooms() async throws {
    let house = SwitchHouse()
    let controller = Controller()
    controller.confirmationMode = .highRiskOnly
    controller.bindings = try HomeBinding.parse("灯甲=switch.a\n灯乙=switch.b\n灯组=switch.both\n别名=switch.a")
    controller.hub = try HomeHub(address:"http://localhost:8123",key:"fixture") { try await house.send($0) }
    controller.configure(CloudBrain(model:.helium,key:"fixture") { request in
        let input = try #require(try parts(payload(request),google:true).first?["text"] as? String)
        let obj = try #require(JSONSerialization.jsonObject(with:Data(input.utf8)) as? Object)
        let current = try #require(obj["current"] as? String)
        let history = try #require(obj["history"] as? [String])
        switch current {
        case "查询": return try respond([.init(.homeStatus,text:"灯甲"),.init(.homeStatus,text:"灯乙")])
        case "那它们呢":
            #expect(history.last?.contains("灯甲、灯乙") == true)
            #expect(history.last?.contains("已关") == false)
        case "重叠": return try respond([.init(.homeOn,text:"灯组"),.init(.homeOff,text:"灯甲")])
        case "重复": return try respond([.init(.homeOn,text:"灯甲"),.init(.homeOff,text:"别名")])
        case "混合": return try respond([.init(.homeOn,text:"灯甲"),.init(.homeStatus,text:"灯乙")])
        case "缺失": return try respond([.init(.homeOn,text:"灯甲"),.init(.homeOff,text:"灯丙")])
        default: break
        }
        return try respond([.init(.homeOn,text:"灯甲"),.init(.homeOn,text:"灯乙")])
    },vision:false)
    let result = await controller.handle(.conversation("查询"))
    #expect(result.actions == ["灯甲已关","灯乙已关"])
    let preview = await controller.handle(.conversation("那它们呢"))
    let cancel = try #require(preview.pending)
    #expect(preview.answer?.contains("灯甲") == true && preview.answer?.contains("灯乙") == true)
    #expect(preview.answer?.contains("确认") == true)
    _ = await controller.handle(.cancel(cancel))
    for text in ["重叠","重复","混合","缺失"] {
        let error = await controller.handle(.text(text))
        #expect(error.warning == true && error.pending == nil)
    }
    #expect(await house.changes.isEmpty)
    let next = await controller.handle(.text("都打开"))
    let id = try #require(next.pending)
    let done = await controller.handle(.confirm(id))
    #expect(done.actions?.count == 2 && done.warning == false)
    _ = await controller.handle(.confirm(id))
    #expect(await house.changes == ["switch.a","switch.b"])
    await house.simulateFailure()
    let another = await controller.handle(.text("再试一次"))
    let partial = await controller.handle(.confirm(try #require(another.pending)))
    #expect(partial.warning == true && partial.actions?.count == 1)
    #expect(partial.answer?.contains("部分动作已完成") == true)
}

@Test func redactedProviderErrors() {
    let region = Data(#"{"error":{"message":"User location is not supported. private"}} "#.utf8)
    #expect(CloudBrain.badRequest(region).contains("地区"))
    let key = Data(#"{"error":{"details":[{"reason":"API_KEY_INVALID"}],"message":"private"}} "#.utf8)
    #expect(CloudBrain.badRequest(key).contains("密钥"))
    for body in [region,key,Data("private".utf8)] {
        #expect(!CloudBrain.badRequest(body).contains("private"))
    }
}

@Test @MainActor func progressIsConversationalAndIndependentOfModelLabels() async throws {
    let controller = Controller { _,_ in "已发出上一首媒体键" }
    controller.configure(CloudBrain(model:.helium,key:"fixture") { _ in
        try respond([.init(.previousTrack)])
    },vision:false)
    var updates = [Feedback]()
    for _ in 0..<2 {
        _ = await controller.handle(.text("上一首"),progress:{ updates.append($0) })
    }
    let thinking = updates.filter { $0.activity == .thinking }
    #expect(thinking.count == 2)
    #expect(Set(thinking.map(\.message)).count == 2)
    #expect(thinking.allSatisfy { $0.message.contains("想") && $0.provider == CloudModel.helium.label })
    #expect(!updates.contains { $0.message.contains("理解意图") || $0.message.contains("Gemini") })
    #expect(controller.history.turns.last?.activity == nil)
    #expect(controller.history.turns.last?.actions == ["已发出上一首媒体键"])
    updates.removeAll()
    _ = await controller.handle(.text("先别暂停"),progress:{ updates.append($0) })
    #expect(updates.isEmpty)
}

@Test func progressWireAndTimeline() throws {
    let old = try JSONDecoder().decode(Feedback.self,from:Data(#"{"message":"我在听…","inProgress":true}"#.utf8))
    #expect(old.activity == nil && old.observing == nil)
    var history = Timeline()
    history.begin("语音指令")
    history.update(old)
    let event = Feedback("已打开腾讯视频",transcript:"打开腾讯视频",actions:["已打开腾讯视频"],
                         inProgress:true,activity:.preview,observing:"腾讯视频")
    history.update(try JSONDecoder().decode(Feedback.self,from:JSONEncoder().encode(event)))
    let turn = try #require(history.turns.last)
    #expect(turn.request == "打开腾讯视频" && turn.stage == "我还在听…")
    #expect(turn.activity == .preview && turn.observing == "腾讯视频")
    history.update(Feedback("已停止",warning:true))
    #expect(history.turns.last?.stage == nil && history.turns.last?.observing == nil)
}
