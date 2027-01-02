import Foundation
import Testing
import JarvisLink
@testable import HomeJarvis
@testable import JarvisCore

@Test func windowCommands() throws {
    let area = CGRect(x:-1201,y:20,width:1201,height:800)
    let window = CGRect(x:300,y:42,width:510,height:420)
    let left = MacAction.leftHalf.bounds(window,in:area)
    let right = MacAction.rightHalf.bounds(window,in:area)
    #expect(left.union(right) == area && left.maxX == right.minX)
    #expect(MacAction.center.bounds(window,in:area).size == window.size)
    #expect(MacAction.maximize.bounds(window,in:area) == area)
    for operation in MacAction.allCases {
        let plan = Plan(reply:"",steps:[.init(.macAction,text:operation.rawValue)])
        #expect(plan.steps.first?.valid == true)
        #expect(throws:Problem.self) { try Plan(reply:"好",steps:plan.steps).checked(mediaOnly:true,desktop:true) }
    }
    #expect(!ToolCall(.macAction,text:"cmd+q").valid)
    _ = try Plan(reply:"好",steps:[.init(.openApp,text:"计算器"),.init(.macAction,text:"center")]).checked(mediaOnly:false,desktop:true)
}

@Test func householdTargets() throws {
    let input = "客厅灯=light.living_room\n观影模式=scene.movie\n关掉所有灯=iphone.关掉所有灯"
    let items = try HomeBinding.parse(input)
    #expect(items.count == 3)
    #expect(try items[0].describe(.init(.homeBrightness,value:35,text:"客厅灯")).contains("35%"))
    #expect(throws:Problem.self) { try items[1].describe(.init(.homeOff,text:"观影模式")) }
    #expect(throws:Problem.self) { try items[0].describe(.init(.homeOff,text:"卧室灯")) }
    for line in ["客厅灯=script.front","客厅灯=light.a/../","灯=light.a\n灯=light.b","灯=light.","场景=iphone."] {
        #expect(throws:Problem.self) { try HomeBinding.parse(line) }
    }
    for address in ["http://example.org","https://owner@host","https://host/?token=demo","https://host/api"] {
        #expect(throws:Problem.self) { try HomeHub.endpoint(address) }
    }
    for value in [-5,0,101] { #expect(!ToolCall(.homeBrightness,value:value,text:"客厅灯").valid) }
    let compound = Plan(reply:"好",steps:[.init(.homeOff,text:"客厅灯"),.init(.play)])
    #expect(throws:Problem.self) { try compound.checked(mediaOnly:false,desktop:true) }
    let link = try #require(SceneLink.url(for:"场景 & name=other"))
    let itemsURL = URLComponents(url:link,resolvingAgainstBaseURL:false)?.queryItems
    #expect(itemsURL?.count == 1 && itemsURL?.first?.value == "场景 & name=other")
}

private actor FakeHA {
    var posts = [String]()
    var level = 0
    func send(_ request:URLRequest) throws -> (Data,Int) {
        let path = try #require(request.url?.path)
        #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer fixture")
        if request.httpMethod == "POST" {
            let obj = try #require(JSONSerialization.jsonObject(with:request.httpBody ?? Data()) as? [String:Any])
            #expect(obj["entity_id"] as? String == (path.contains("/scene/") ? "scene.movie" : "light.living_room"))
            posts.append(path)
            level = path.contains("turn_off") ? 0 : (obj["brightness_pct"] as? Int ?? 100)
            return (Data("[]".utf8),200)
        }
        #expect(path == "/api/states/light.living_room")
        let info:[String:Any] = ["entity_id":"light.living_room","state":level == 0 ? "off" : "on","attributes":["brightness":level*255/100]]
        return (try JSONSerialization.data(withJSONObject:info),200)
    }
}

@Test @MainActor func pairedHomeApprovalAndReadback() async throws {
    let fake = FakeHA()
    let model = Controller()
    model.confirmationMode = .highRiskOnly
    model.bindings = try HomeBinding.parse("客厅灯=light.living_room\n观影模式=scene.movie\n关掉所有灯=iphone.关掉所有灯")
    model.hub = try HomeHub(address:"http://127.0.0.1:8123",key:"fixture",transport:{ try await fake.send($0) })
    func issue(_ call:ToolCall) async throws -> Feedback {
        let encoded = try JSONEncoder().encode(Plan(reply:"请确认",steps:[call]))
        let body = try JSONSerialization.jsonObject(with:encoded)
        let part:[String:Any] = ["functionCall":["name":"home_plan","args":body]]
        let candidate:[String:Any] = ["finishReason":"STOP","content":["parts":[part]]]
        let envelope = try JSONSerialization.data(withJSONObject:["candidates":[candidate]])
        model.configure(CloudBrain(model:.helium,key:"fixture") { _ in (envelope,200) },vision:false)
        return await model.handle(.text(call.text))
    }
    let light = "客厅灯"
    let state = try await issue(.init(.homeStatus,text:light))
    #expect(state.message.contains("已关"))

    // High-risk scene activation requires explicit confirmation; cancel -> 0 HA writes, stale confirm rejected.
    let cancelledScene = try await issue(.init(.homeScene,text:"观影模式"))
    let firstID = try #require(cancelledScene.pending)
    _ = await model.handle(.cancel(firstID))
    let late = await model.handle(.confirm(firstID))
    #expect(late.warning == true)
    #expect(await fake.posts.isEmpty)

    // Standard single-device writes (on / brightness / off) execute immediately with post-execution verification.
    let singleSteps = [ToolCall(.homeOn,text:light),.init(.homeBrightness,value:30,text:light),.init(.homeOff,text:light)]
    for (index,step) in singleSteps.enumerated() {
        let done = try await issue(step)
        #expect(done.pending == nil && done.warning == false)
        #expect(done.message.contains("已核实"))
        #expect(await fake.posts.count == index + 1)
    }

    // Confirmed scene activation executes once; duplicate confirm is rejected.
    let scenePreview = try await issue(.init(.homeScene,text:"观影模式"))
    let sceneID = try #require(scenePreview.pending)
    #expect(await fake.posts.count == 3)
    let sceneApproval = await model.handle(.confirm(sceneID))
    #expect(sceneApproval.message.contains("已接受"))
    _ = await model.handle(.confirm(sceneID))
    #expect(await fake.posts.count == 4)

    let other = try await issue(.init(.homeOff,text:"卧室灯"))
    #expect(other.warning == true)
    let phone = try await issue(.init(.homeScene,text:"关掉所有灯"))
    #expect(phone.phoneScene == "关掉所有灯" && phone.pending == nil)
    #expect(await fake.posts == ["/api/services/light/turn_on","/api/services/light/turn_on","/api/services/light/turn_off","/api/services/scene/turn_on"])
}

@Test func householdDiscoveryIsReadOnly() async throws {
    let hub = try HomeHub(address:"http://127.0.0.1:8123",key:"fixture") { request in
        #expect(request.httpMethod == "GET")
        switch request.url?.path {
        case "/api/states":
            return (Data(#"[{"entity_id":"light.room","attributes":{"friendly_name":"客厅灯"}},{"entity_id":"scene.cinema","attributes":{"friendly_name":"观影模式"}},{"entity_id":"switch.room"},{"entity_id":"lock.door"}]"#.utf8),200)
        case "/api/states/scene.cinema":
            return (Data(#"{"entity_id":"scene.cinema","state":"unknown"}"#.utf8),200)
        default: return (Data(),404)
        }
    }
    let items = try await hub.candidates()
    #expect(items.count == 2)
    #expect(items.first(where:{ $0.name == "客厅灯" })?.entity == "light.room")
    let scene = try #require(items.first(where:{ $0.name == "观影模式" }))
    #expect(try await hub.check(scene).contains("已找到"))
}

@Test func homeNetworkCheck() async throws {
    let address = "http://192.168.1.10:8123"
    try await HomeHub.probe(address) { request in
        #expect(request.httpMethod == "GET" && request.url?.path == "/manifest.json")
        #expect(request.value(forHTTPHeaderField:"Authorization") == nil)
        return (Data(#"{"name":"Home Assistant"}"#.utf8),200)
    }
    do {
        try await HomeHub.probe(address) { _ in throw URLError(.notConnectedToInternet) }
        Issue.record("Missing LAN access should be reported")
    } catch { #expect(error.localizedDescription.contains("本地网络")) }
    await #expect(throws:Problem.self) {
        try await HomeHub.probe(address) { _ in (Data("{}".utf8),200) }
    }
}

@Test func wallSwitches() async throws {
    let wall = try #require(HomeBinding.parse("客厅开关一左键=switch.wall_left").first)
    #expect(wall.plannerLabel == "开关「客厅开关一左键」")
    let hub = try HomeHub(address:"http://127.0.0.1:8123",key:"fixture") { request in
        switch request.url?.path {
        case "/api/states":
            #expect(request.httpMethod == "GET")
            return (Data(#"[{"entity_id":"switch.wall_left","attributes":{"friendly_name":"客厅开关  Left Switch Service 开关"}},{"entity_id":"switch.camera","attributes":{"friendly_name":"摄像机  开关"}},{"entity_id":"switch.alert","attributes":{"friendly_name":"网关  警戒开关"}}]"#.utf8),200)
        case "/api/services/switch/turn_on":
            #expect(request.httpMethod == "POST")
            let body = try JSONDecoder().decode([String:String].self,from:request.httpBody ?? Data())
            #expect(body == ["entity_id":"switch.wall_left"])
            return (Data("[]".utf8),200)
        case "/api/states/switch.wall_left":
            #expect(request.httpMethod == "GET")
            return (Data(#"{"entity_id":"switch.wall_left","state":"on"}"#.utf8),200)
        default: Issue.record("Unexpected wall switch request"); return (Data(),404)
        }
    }
    #expect(try await hub.candidates().map(\.entity) == ["switch.wall_left"])
    #expect(try await hub.check(wall) == "客厅开关一左键已开")
    #expect(try await hub.executeConfirmed(.init(.homeOn,text:wall.name),device:wall).contains("已核实"))
    await #expect(throws:Problem.self) {
        try await hub.executeConfirmed(.init(.homeBrightness,value:30,text:wall.name),device:wall)
    }
    #expect(throws:Problem.self) { try HomeBinding.parse("灯=switch.a,lock.b") }
}

@Test func wallGroupPartialState() async throws {
    let group = try #require(HomeBinding.parse("客厅灯=switch.room").first)
    let hub = try HomeHub(address:"http://127.0.0.1:8123",key:"fixture") { req in
        if req.httpMethod == "POST" {
            #expect(req.url?.path == "/api/services/switch/turn_on")
            return (Data("[]".utf8),200)
        }
        switch req.url?.lastPathComponent {
        case "switch.room": return (Data(#"{"entity_id":"switch.room","state":"on","attributes":{"entity_id":["switch.left","switch.right"]}}"#.utf8),200)
        case "switch.left": return (Data(#"{"entity_id":"switch.left","state":"on"}"#.utf8),200)
        case "switch.right": return (Data(#"{"entity_id":"switch.right","state":"off"}"#.utf8),200)
        default: Issue.record("Unexpected member"); return (Data(),404)
        }
    }
    #expect(try await hub.check(group) == "客厅灯共 2 路，1 路开，1 路关")
    await #expect(throws:Problem.self) {
        try await hub.executeConfirmed(.init(.homeOn,text:group.name),device:group)
    }
}

@Test @MainActor func automaticLightRoundTrip() async throws {
    let hub = FakeHA()
    let controller = Controller()
    controller.bindings = try HomeBinding.parse("客厅灯=light.living_room")
    controller.hub = try HomeHub(address:"http://localhost:8123",key:"fixture") { try await hub.send($0) }
    func command(_ sentence:String,action:Tool) async throws -> Feedback {
        let plan = Plan(reply:"好的",steps:[ToolCall(action,text:"客厅灯")])
        let args = String(decoding:try JSONEncoder().encode(plan),as:UTF8.self)
        let tool = ["type":"function_call","status":"completed","name":"home_plan","arguments":args]
        let data = try JSONSerialization.data(withJSONObject:["status":"completed","output":[tool]] as [String:Any])
        controller.configure(CloudBrain(model:.luna,key:"fixture"){ _ in (data,200) },vision:false)
        return await controller.handle(.conversation(sentence))
    }
    for (sentence,action) in [("帮我把客厅的灯打开",Tool.homeOn),("关一下客厅灯",Tool.homeOff)] {
        let result = try await command(sentence,action:action)
        #expect(result.pending == nil && result.warning == false)
        #expect(result.actions?.first?.contains("已核实") == true)
        #expect(result.actions?.count == 1)
    }
    for sentence in ["别打开客厅灯","算了别开了","他说打开客厅灯","如果客厅灯开着就关掉"] {
        let result = try await command(sentence,action:.homeOn)
        #expect(result.actions?.isEmpty == true)
    }
    #expect(await hub.posts == ["/api/services/light/turn_on","/api/services/light/turn_off"])
}
