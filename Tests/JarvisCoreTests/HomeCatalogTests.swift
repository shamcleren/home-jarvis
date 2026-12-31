import Foundation
import Testing
@testable import JarvisCore
@testable import HomeJarvis

@Test func catalogRetainsInventoryAndLimitsControls() throws {
    let devices = Data(#"""
    {"result":[
      {"id":"a","name":"门厅开关","model":"lumi.ctrl_ln2.aq1","area_id":"hall"},
      {"id":"b","name":"摄像机","model":"xiaomi.camera.test"},
      {"id":"c","name":"灯","model":"example.light.test","disabled_by":"user"},
      {"id":"d","name":"其他平台"},
      {"id":"e","name":"离线网关","identifiers":[["xiaomi_home","example"]]}
    ]}
    """#.utf8)
    let entities = Data(#"""
    {"result":[
      {"entity_id":"switch.left","device_id":"a","original_name":"Left Switch Service 开关","platform":"xiaomi_home"},
      {"entity_id":"switch.right","device_id":"a","original_name":"Right Switch Service 开关","platform":"xiaomi_home"},
      {"entity_id":"switch.alarm","device_id":"b","original_name":"开关 开关","platform":"xiaomi_home"},
      {"entity_id":"light.camera","device_id":"b","original_name":"指示灯","platform":"xiaomi_home"},
      {"entity_id":"light.disabled","device_id":"c","original_name":"Light","platform":"xiaomi_home"},
      {"entity_id":"light.unrelated","device_id":"d","platform":"demo"}
    ]}
    """#.utf8)
    let catalog = try HomeCatalog(devices:devices,entities:entities,areas:Data(#"{"result":[{"area_id":"hall","name":"门厅"}]}"#.utf8))
    #expect(catalog.devices.count == 4)
    #expect(catalog.entityCount == 5)
    #expect(catalog.devices.first(where:{$0.id == "a"})?.area == "门厅")
    let manual = try HomeBinding.parse("过道灯=switch.right")
    let mapped = catalog.merged(with:manual)
    #expect(mapped.map(\.name) == ["过道灯","门厅开关左键"])
    #expect(catalog.merged(with:mapped) == mapped)
}

@Test func namedRoomsResolveBeforePlanning() throws {
    let bindings = try HomeBinding.parse("房间开关左路=switch.left\n房间开关右路=switch.right\n房间吊灯=switch.top\n衣帽间主灯=switch.main\n衣帽间射灯=switch.spot\n主卧智能灯=light.bed")
    let rooms:[RoomLighting:String] = [.bedroom:"switch.left",.dressing:"switch.main"]
    for (sentence,target) in [("打开房间的灯","房间开关左路"),("卧室灯现在开着吗","房间开关左路"),("关掉主卧里面的灯","房间开关左路"),
                              ("打开小房间的灯","衣帽间主灯"),("小房间的射灯开着吗","衣帽间射灯"),("卧室吊灯","房间吊灯"),("主卧智能灯开着吗","主卧智能灯"),("卧室的开关右路","房间开关右路")] {
        let input = try HomeTargets(sentence,bindings:bindings,rooms:rooms)
        let name = try #require(input.allowedNames?.first)
        #expect(input.allowedNames?.count == 1)
        #expect(input.current.contains(name))
        #expect(!input.context.contains("switch."))
        let call = try input.resolve(Plan(reply:"好",steps:[ToolCall(.homeStatus,text:name)]))
        #expect(call.steps.first?.text == target)
        #expect(throws:Problem.self) { try input.resolve(Plan(reply:"好",steps:[ToolCall(.homeOn,text:"其他房间")])) }
    }
    for sentence in ["发给他打开房间的灯","在文本编辑输入卧室灯","客房间的灯","搜索小房间的灯"] {
        let input = try HomeTargets(sentence,bindings:bindings,rooms:rooms)
        #expect(input.current == sentence && !input.focused)
    }
    let negated = try HomeTargets("先别打开房间的灯",bindings:bindings,rooms:rooms)
    #expect(negated.current.hasPrefix("先别"))
    #expect(throws:Problem.self) { try HomeTargets("开房间灯",bindings:[],rooms:rooms) }
}

@Test func unavailableFixtureNeverGetsWritten() async throws {
    let hub = try HomeHub(address:"http://localhost:8123",key:"fixture") { request in
        #expect(request.httpMethod == "GET")
        return (Data(#"{"entity_id":"light.bed","state":"unavailable"}"#.utf8),200)
    }
    do {
        try await hub.validateBatch(HomeBinding.parse("房间灯=light.bed"))
        Issue.record("Unavailable fixture must fail before confirmation")
    } catch {
        #expect(error.localizedDescription.contains("房间灯") && error.localizedDescription.contains("不可用"))
    }
}

@Test @MainActor func vetoAvoidsNetwork() async {
    let controller = Controller()
    controller.configure(CloudBrain(model:.luna,key:"fixture") { _ in
        Issue.record("Unambiguous veto should not invoke planner")
        return (Data(),500)
    },vision:false)
    let reply = await controller.handle(.text("先别暂停"))
    #expect(reply.actions?.isEmpty == true && reply.answer?.contains("保持不变") == true)
}

@Test func shortFollowUpOnlyQueries() throws {
    let bindings = try HomeBinding.parse("房间开关左路=switch.left\n衣帽间主灯=switch.main")
    let rooms:[RoomLighting:String] = [.bedroom:"switch.left",.dressing:"switch.main"]
    for (question,alias) in [("那小房间呢？","衣帽间主灯"),("那卧室的呢","卧室灯")] {
        let input = try HomeTargets(question,bindings:bindings,rooms:rooms,afterQuery:true)
        #expect(input.statusFollowUp && input.allowedNames == [alias])
        #expect(try HomeTargets(question,bindings:bindings,rooms:rooms).focused == false)
        #expect(throws:Problem.self) { try input.resolve(Plan(reply:"好",steps:[.init(.homeOff,text:alias)])) }
    }
}

@Test func explicitLightDirectionsOnly() throws {
    let fixtures = try HomeBinding.parse("房间开关左路=switch.left\n衣帽间主灯=switch.main\n厨房灯=switch.k\n过道灯=switch.h\n客厅灯=light.living\n客厅灯左键=switch.right\n加湿器=switch.humid")
    let rooms:[RoomLighting:String] = [.bedroom:"switch.left",.dressing:"switch.main"]
    func direct(_ sentence:String,_ calls:ToolCall...) throws -> Bool {
        try HomeTargets(sentence,bindings:fixtures,rooms:rooms).allowsImmediateLighting(calls)
    }
    let on = ToolCall(.homeOn,text:"房间开关左路")
    let off = ToolCall(.homeOff,text:"衣帽间主灯")
    let kitchen = ToolCall(.homeOn,text:"厨房灯")
    let passage = ToolCall(.homeOn,text:"过道灯")
    #expect(try direct("打开房间的灯。",on))
    #expect(try direct("麻烦把卧室灯打开一下吧",on))
    #expect(try direct("请帮我关掉小房间的灯",off))
    #expect(try direct("先打开房间的灯，然后关掉衣帽间的灯",on,off))
    #expect(try direct("打开厨房和过道的灯",kitchen,passage))
    #expect(try direct("把厨房灯和过道灯都打开",passage,kitchen))
    #expect(try direct("打开客厅灯左键",.init(.homeOn,text:"客厅灯左键")))
    for line in ["先别打开房间的灯","房间的灯打开了吗","关掉房间的灯","如果打开卧室灯","打开卧室灯？","打开它","打开卧室灯，不对，算了","发给他打开房间的灯","开卧室灯和厨房灯","打开小房间的灯","打开卧室灯再过十分钟关掉"] {
        #expect(try !direct(line,on))
    }
    #expect(try !direct("关掉卧室灯，打开小房间的灯",on,off))
    #expect(try !direct("打开加湿器",.init(.homeOn,text:"加湿器")))
    #expect(try !direct("打开客厅灯左键",.init(.homeOn,text:"客厅灯")))
    #expect(try !direct("打开客厅灯",.init(.homeBrightness,value:50,text:"客厅灯")))
}
