import Foundation
import Testing
@testable import JarvisCore
@testable import HomeJarvis

private actor FastPathHAMeter {
    var gets = [String]()
    var posts = [String]()
    let states: [String: String]

    init(_ states: [String: String]) {
        self.states = states
    }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        let path = request.url?.path ?? ""
        if (request.httpMethod ?? "GET").uppercased() != "GET" {
            posts.append(path)
            return (Data("[]".utf8), 200)
        }
        gets.append(path)
        guard path.hasPrefix("/api/states/") else { return (Data(), 404) }
        let entity = String(path.dropFirst("/api/states/".count))
        let state = states[entity] ?? "unavailable"
        let body = try JSONSerialization.data(withJSONObject: [
            "entity_id": entity,
            "state": state,
            "attributes": [:] as [String: Any]
        ] as [String: Any])
        return (body, 200)
    }
}

private actor FastPathCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite struct CompatibleFastPathTests {
    private func sampleBindings() throws -> [HomeBinding] {
        try HomeBinding.parse("""
        客厅灯=light.living
        厨房灯=switch.kitchen
        房间开关左路=switch.bedroom_left
        衣帽间主灯=switch.dressing_main
        观影模式=scene.movie
        关掉所有灯=iphone.关掉所有灯
        """)
    }

    private var sampleRooms: [RoomLighting: String] {
        [.bedroom: "switch.bedroom_left", .dressing: "switch.dressing_main"]
    }

    private func evaluate(_ sentence: String, afterQuery: Bool = false) throws -> CompatibleFastPath.Match? {
        let bindings = try sampleBindings()
        let readOnly = bindings.filter { !$0.isScene && $0.phoneName == nil }
        let targets = try HomeTargets(sentence, bindings: readOnly, rooms: sampleRooms, afterQuery: afterQuery)
        return CompatibleFastPath.match(sentence, targets: targets, bindings: bindings)
    }

    @Test func positiveReadOnlyHomeStatusQueriesMatchDeterministically() throws {
        #expect(try evaluate("客厅灯开着吗") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("客厅灯开着吗？") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("卧室灯关了吗") == .homeStatus([ToolCall(.homeStatus, text: "房间开关左路")]))
        #expect(try evaluate("厨房灯现在亮着吗") == .homeStatus([ToolCall(.homeStatus, text: "厨房灯")]))
        #expect(try evaluate("客厅和厨房灯开着吗") == .homeStatus([
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯")
        ]))
        #expect(try evaluate("客厅和厨房的灯开着吗？") == .homeStatus([
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯")
        ]))
        #expect(try evaluate("查一下客厅灯状态") == .homeStatus([ToolCall(.homeStatus, text: "客厅灯")]))
        #expect(try evaluate("那小房间呢？", afterQuery: true) == .homeStatus([ToolCall(.homeStatus, text: "衣帽间主灯")]))
    }

    @Test func positiveUnambiguousMediaAndVolumeCommandsMatchDeterministically() throws {
        #expect(try evaluate("暂停") == .media(ToolCall(.pause)))
        #expect(try evaluate("暂停电影") == .media(ToolCall(.pause)))
        #expect(try evaluate("暂停播放。") == .media(ToolCall(.pause)))
        #expect(try evaluate("继续播放") == .media(ToolCall(.play)))
        #expect(try evaluate("恢复播放！") == .media(ToolCall(.play)))
        #expect(try evaluate("静音") == .media(ToolCall(.muteSystem)))
        #expect(try evaluate("取消静音") == .media(ToolCall(.unmuteSystem)))
        #expect(try evaluate("调大音量") == .media(ToolCall(.adjustSystemVolume, value: 10)))
        #expect(try evaluate("调小音量") == .media(ToolCall(.adjustSystemVolume, value: -10)))
        #expect(try evaluate("上一首") == .media(ToolCall(.previousTrack)))
        #expect(try evaluate("下一首") == .media(ToolCall(.nextTrack)))
        #expect(try evaluate("快进三十秒") == .media(ToolCall(.seek, value: 30)))
    }

    @Test(arguments: [
        "打开客厅灯",
        "帮我把客厅灯关了",
        "他说客厅灯开着吗",
        "刚才说暂停电影",
        "如果客厅灯开着就关掉",
        "地下室灯开着吗",
        "客厅灯和地下室灯开着吗",
        "把客厅灯打开再暂停电影",
        "别关客厅灯，把卧室灯打开",
        "先别关，暂停电影",
        "先别暂停",
        "帮我记住客厅灯开着吗",
        "观影模式开着吗",
        "关掉所有灯开着吗",
        "客厅灯",
        "客厅灯开着吗？顺便打开卧室灯",
        "把客厅灯调暗一点",
        "暂停电影然后关客厅灯",
        "取消操作",
        "今天天气怎么样"
    ])
    func strictSafetyNegativesAlwaysRejectFastPath(_ sentence: String) throws {
        #expect(try evaluate(sentence) == nil, "安全负例「\(sentence)」必须拒绝走快路径")
    }

    @Test @MainActor func controllerCompatibleFastPathBypassesLLMWithZeroWrites() async throws {
        let ha = FastPathHAMeter([
            "light.living": "on",
            "switch.kitchen": "off",
            "switch.bedroom_left": "off"
        ])
        let llmCalls = FastPathCallCounter()
        var mediaCalls = [ToolCall]()
        var audioCalls = [ToolCall]()

        let controller = Controller(
            hub: nil,
            media: { call, _ in
                mediaCalls.append(call)
                return "已暂停播放"
            },
            audio: { call in
                audioCalls.append(call)
                return "系统音量 50% · 已静音"
            }
        )
        controller.automatic = true
        controller.bindings = try sampleBindings()
        controller.rooms = sampleRooms
        controller.hub = try HomeHub(address: "http://127.0.0.1:8123", key: "fixture") {
            try await ha.send($0)
        }
        let brain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b"
        ) { _ in
            await llmCalls.increment()
            let payload: [String: Any] = [
                "choices": [[
                    "finish_reason": "stop",
                    "message": ["role": "assistant", "content": "兼容模式仅支持只读状态查询。"]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: payload), 200)
        }
        controller.configureCompatible(brain)

        // 1. Multi-fixture read-only query bypasses LLM completely.
        let r1 = await controller.handle(.text("客厅和厨房灯开着吗"))
        #expect(r1.warning != true)
        #expect(r1.answer == "客厅灯开着呢。厨房灯现在是关着的。")
        #expect(controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 0)
        #expect(Set(await ha.gets) == Set(["/api/states/light.living", "/api/states/switch.kitchen"]))
        #expect(await ha.posts.isEmpty)

        // 2. Pure media and audio controls bypass LLM completely.
        let r2 = await controller.handle(.text("暂停电影"))
        #expect(r2.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(mediaCalls == [ToolCall(.pause)])
        #expect(await llmCalls.count == 0)

        let r3 = await controller.handle(.text("静音"))
        #expect(r3.warning != true)
        #expect(controller.lastTurnUsedFastPath)
        #expect(audioCalls == [ToolCall(.muteSystem)])
        #expect(await llmCalls.count == 0)

        // 3. Write request falls back to LLM with 0 HA writes and lastTurnUsedFastPath == false.
        let r4 = await controller.handle(.text("打开客厅灯"))
        #expect(r4.warning != true)
        #expect(!controller.lastTurnUsedFastPath)
        #expect(await llmCalls.count == 1)
        #expect(await ha.posts.isEmpty)
    }
}
