import Foundation
import Testing
@testable import JarvisCore

private typealias JSONObject = [String: Any]

private func decodeRequestBody(_ request: URLRequest) throws -> JSONObject {
    let body = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: body) as? JSONObject)
}

private func chatResponse(
    content: Any? = "你好，我在。",
    finishReason: Any? = "stop",
    role: Any? = "assistant",
    toolCalls: Any? = nil,
    functionCall: Any? = nil,
    refusal: Any? = nil,
    extraChoice: JSONObject? = nil
) throws -> Data {
    var message: JSONObject = [:]
    if let role { message["role"] = role }
    if let content { message["content"] = content }
    if let toolCalls { message["tool_calls"] = toolCalls }
    if let functionCall { message["function_call"] = functionCall }
    if let refusal { message["refusal"] = refusal }

    var choice: JSONObject = ["index": 0, "message": message]
    if let finishReason { choice["finish_reason"] = finishReason }

    var choices: [JSONObject] = [choice]
    if let extraChoice { choices.append(extraChoice) }

    return try JSONSerialization.data(withJSONObject: [
        "id": "chatcmpl-test",
        "object": "chat.completion",
        "choices": choices
    ])
}

private func functionToolCall(
    name: String = CompatibleBrain.statusToolName,
    arguments: Any,
    type: Any? = "function",
    id: String = "call_1"
) -> JSONObject {
    var call: JSONObject = [
        "id": id,
        "function": [
            "name": name,
            "arguments": arguments
        ] as JSONObject
    ]
    if let type { call["type"] = type }
    return call
}

private func makeBrain(
    address: String = "http://127.0.0.1:11434/v1",
    model: String = "qwen3:8b",
    key: String = "",
    transport: @escaping CloudBrain.Transport
) throws -> CompatibleBrain {
    let endpoint = try CompatibleEndpoint(address)
    return try CompatibleBrain(endpoint: endpoint, model: model, key: key, transport: transport)
}

private actor Signal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isSignaled: Bool { signaled }

    func fire() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

@Suite struct CompatiblePlanningTests {
    @Test func textPlannerContractWorksForBothCloudAndCompatibleBrains() async throws {
        let compatible: any TextPlanner = try makeBrain { _ in
            (try chatResponse(content: "晚上好，有什么可以帮您？"), 200)
        }
        let cloud: any TextPlanner = CloudBrain(model: .astra, key: "fixture") { _ in
            let plan = #"{"reply":"好的。","steps":[]}"#
            let body: JSONObject = [
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "name": "home_plan",
                    "arguments": plan,
                    "status": "completed"
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: body), 200)
        }

        let compatiblePlan = try await compatible.plan("晚上好", context: [], state: "", mediaOnly: false, fixtures: nil)
        #expect(compatiblePlan.reply == "晚上好，有什么可以帮您？")
        #expect(compatiblePlan.steps.isEmpty)

        let cloudPlan = try await cloud.plan("晚上好", context: [], state: "", mediaOnly: false, fixtures: nil)
        #expect(cloudPlan.reply == "好的。")
        #expect(cloudPlan.steps.isEmpty)

        // Default fixtures parameter on CompatibleBrain.plan must be nil:
        // exposes media_control, local memory, safe mac_control, and read-only library_search (never home_status).
        let directBrain = try makeBrain { request in
            let body = try decodeRequestBody(request)
            let tools = try #require(body["tools"] as? [JSONObject])
            #expect(tools.count == 6)
            let names = tools.compactMap { ($0["function"] as? JSONObject)?["name"] as? String }
            #expect(names == [
                CompatibleBrain.mediaToolName,
                CompatibleBrain.memoryToolName,
                CompatibleBrain.macControlToolName,
                CompatibleBrain.librarySearchToolName,
                CompatibleBrain.familyUtilityToolName,
                CompatibleBrain.assistantConfigToolName
            ])
            return (try chatResponse(content: "直接调用正常。"), 200)
        }
        let directPlan = try await directBrain.plan("你好", context: [], state: "", mediaOnly: false)
        #expect(directPlan.reply == "直接调用正常。")
        #expect(directPlan.steps.isEmpty)
    }

    @Test(arguments: [nil as [String]?, [] as [String]?])
    func plainChatOmitsHomeToolAndInventoryAndNeverParsesNaturalLanguageActions(fixtures: [String]?) async throws {
        let inventoryState = "全局媒体键，播放状态未知 · 家庭别名 灯「客厅吸顶灯」、开关「主卧墙开」"
        let brain = try makeBrain(model: "qwen3:8b") { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            let body = try decodeRequestBody(request)
            #expect(body["model"] as? String == "qwen3:8b")
            #expect(body["stream"] as? Bool == false)
            #expect(body["tool_choice"] as? String == "auto")

            let tools = try #require(body["tools"] as? [JSONObject])
            #expect(tools.count == 6)
            let toolNames = tools.compactMap { ($0["function"] as? JSONObject)?["name"] as? String }
            #expect(toolNames == [
                CompatibleBrain.mediaToolName,
                CompatibleBrain.memoryToolName,
                CompatibleBrain.macControlToolName,
                CompatibleBrain.librarySearchToolName,
                CompatibleBrain.familyUtilityToolName,
                CompatibleBrain.assistantConfigToolName
            ])

            let rawText = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(!rawText.contains("客厅吸顶灯"))
            #expect(!rawText.contains("主卧墙开"))
            #expect(!rawText.contains("家庭别名"))
            #expect(!rawText.contains(CompatibleBrain.statusToolName))

            let messages = try #require(body["messages"] as? [JSONObject])
            #expect(messages.count == 2)
            #expect(messages[0]["role"] as? String == "system")
            #expect(messages[1]["role"] as? String == "user")
            let userContent = try #require(messages[1]["content"] as? String)
            #expect(userContent.contains("今天天气不错"))
            #expect(userContent.contains("帮我把灯打开"))

            // Even if a model outputs action-like prose or JSON text, it must stay plain text with empty steps.
            return (try chatResponse(
                content: "第一行：{\"action\":\"homeOn\",\"text\":\"客厅吸顶灯\"}\n第二行：当前仅支持聊天。",
                toolCalls: []
            ), 200)
        }

        let plan = try await brain.plan(
            "帮我把灯打开",
            context: ["今天天气不错 → 是啊，很适合出门散步"],
            state: inventoryState,
            mediaOnly: false,
            fixtures: fixtures
        )
        #expect(plan.steps.isEmpty)
        #expect(!plan.reply.contains("\n"))
        #expect(plan.reply.contains("当前仅支持聊天"))
        _ = try plan.checked(mediaOnly: false, desktop: false)
    }

    @Test func plainChatHandlesNullOrMissingToolCallsAndLongReply() async throws {
        let longText = String(repeating: "中文回复内容", count: 40) // 240 chars > 180
        for toolCalls in [nil as Any?, NSNull() as Any?, [] as Any?] {
            let responseData = try chatResponse(content: "  \(longText)\r\n\t ", toolCalls: toolCalls)
            let brain = try makeBrain { _ in (responseData, 200) }
            let plan = try await brain.plan("给我讲讲太阳系", context: [], state: "", mediaOnly: false)
            #expect(plan.steps.isEmpty)
            #expect(plan.reply.count <= 180)
            #expect(plan.reply.hasSuffix("…"))
            _ = try plan.checked(mediaOnly: false, desktop: false)
        }
    }

    @Test func homeControlPromptExposesWhitelistedControlToolWithoutEngineeringJargon() async throws {
        let brain = try makeBrain { request in
            let body = try decodeRequestBody(request)
            let messages = try #require(body["messages"] as? [JSONObject])
            let system = try #require(messages[0]["content"] as? String)
            #expect(system.contains("开着吗、亮着吗、关着吗"))
            #expect(system.contains(CompatibleBrain.homeControlToolName))
            #expect(system.contains("已绑定设备"))
            #expect(!system.contains("兼容模式仅支持只读状态查询"))
            let call = functionToolCall(
                name: CompatibleBrain.homeControlToolName,
                arguments: #"{"action":"turn_on","target":"客厅灯"}"#
            )
            return (try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [call]), 200)
        }
        let plan = try await brain.plan("打开客厅灯", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
        #expect(plan.steps == [ToolCall(.homeOn, text: "客厅灯")])
        #expect(!plan.reply.isEmpty)
    }

    @Test(arguments: ["tool_calls", "stop"])
    func readOnlyStatusQuerySupportsOpenAIAndOllamaFinishReasons(finishReason: String) async throws {
        let brain = try makeBrain(address: "https://example.org/v1", model: "llama-3.3", key: "secret-key") { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-key")
            let body = try decodeRequestBody(request)
            #expect(body["stream"] as? Bool == false)
            #expect(body["tool_choice"] as? String == "auto")

            let tools = try #require(body["tools"] as? [JSONObject])
            #expect(tools.count == 8)
            #expect(tools[0]["type"] as? String == "function")
            let function = try #require(tools[0]["function"] as? JSONObject)
            #expect(function["name"] as? String == CompatibleBrain.statusToolName)
            let params = try #require(function["parameters"] as? JSONObject)
            #expect(params["additionalProperties"] as? Bool == false)
            #expect(params["required"] as? [String] == ["names"])
            let props = try #require(params["properties"] as? JSONObject)
            let namesProp = try #require(props["names"] as? JSONObject)
            #expect(namesProp["type"] as? String == "array")
            #expect(namesProp["maxItems"] as? Int == CompatibleBrain.maxQueryTargets)
            let items = try #require(namesProp["items"] as? JSONObject)
            #expect(items["type"] as? String == "string")
            #expect(items["enum"] == nil)

            let homeControlFn = try #require(tools[1]["function"] as? JSONObject)
            #expect(homeControlFn["name"] as? String == CompatibleBrain.homeControlToolName)
            let homeControlParams = try #require(homeControlFn["parameters"] as? JSONObject)
            #expect(homeControlParams["additionalProperties"] as? Bool == false)
            #expect(homeControlParams["required"] as? [String] == ["action"])
            let homeControlProps = try #require(homeControlParams["properties"] as? JSONObject)
            let hcActionProp = try #require(homeControlProps["action"] as? JSONObject)
            #expect(hcActionProp["enum"] as? [String] == [
                "turn_on", "turn_off", "set_brightness", "dim", "brighten", "activate_scene",
                "set_temp", "set_mode", "set_pos", "stop", "set_speed", "media_play", "media_pause", "set_vol"
            ])
            let hcTargetProp = try #require(homeControlProps["target"] as? JSONObject)
            #expect(hcTargetProp["type"] as? String == "string")
            #expect(hcTargetProp["enum"] == nil)
            let hcTargetsProp = try #require(homeControlProps["targets"] as? JSONObject)
            #expect(hcTargetsProp["type"] as? String == "array")

            let mediaFn = try #require(tools[2]["function"] as? JSONObject)
            #expect(mediaFn["name"] as? String == CompatibleBrain.mediaToolName)
            let mediaParams = try #require(mediaFn["parameters"] as? JSONObject)
            #expect(mediaParams["additionalProperties"] as? Bool == false)
            #expect(mediaParams["required"] as? [String] == ["action"])
            let mediaProps = try #require(mediaParams["properties"] as? JSONObject)
            let actionProp = try #require(mediaProps["action"] as? JSONObject)
            #expect(actionProp["enum"] as? [String] == [
                "pause", "play", "next", "previous", "seek",
                "set_volume", "adjust_volume", "mute", "unmute"
            ])

            // Unlisted fixtures from state must never leak into the request.
            let rawText = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(!rawText.contains("卧室秘密灯"))

            let contentValue: Any = finishReason == "tool_calls" ? NSNull() : ""
            let call = functionToolCall(arguments: #"{"names":["客厅灯","厨房灯"]}"#)
            return (try chatResponse(content: contentValue, finishReason: finishReason, toolCalls: [call]), 200)
        }

        let plan = try await brain.plan(
            "客厅灯和厨房灯开着吗？",
            context: [],
            state: "家庭别名 灯「卧室秘密灯」、灯「客厅灯」可开关、查询、调光",
            mediaOnly: false,
            fixtures: ["客厅灯", "客厅灯", "厨房灯"]
        )
        #expect(plan.steps == [
            ToolCall(.homeStatus, text: "客厅灯"),
            ToolCall(.homeStatus, text: "厨房灯")
        ])
        #expect(!plan.reply.isEmpty)
        #expect(plan.reply.count <= 180)
        _ = try plan.checked(mediaOnly: false, desktop: false)
    }

    @Test func readOnlyQueryPreservesAssistantTextWhenProvidedAndAllowsPlainTextClarification() async throws {
        let withTextBrain = try makeBrain { _ in
            let call = functionToolCall(arguments: #"{"names":["客厅灯"]}"#)
            return (try chatResponse(content: "好，我查一下\n客厅灯。", finishReason: "stop", toolCalls: [call]), 200)
        }
        let queried = try await withTextBrain.plan("客厅灯亮着吗", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
        #expect(queried.reply == "好，我查一下 客厅灯。")
        #expect(queried.steps == [ToolCall(.homeStatus, text: "客厅灯")])

        let clarifyBrain = try makeBrain { _ in
            (try chatResponse(content: "当前仅支持查询灯光状态，无法帮你关灯。"), 200)
        }
        let clarified = try await clarifyBrain.plan("把客厅灯关了", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
        #expect(clarified.steps.isEmpty)
        #expect(clarified.reply == "当前仅支持查询灯光状态，无法帮你关灯。")
    }

    @Test func mediaOnlyIsRejectedWithoutCallingNetwork() async throws {
        let brain = try makeBrain { _ in
            Issue.record("mediaOnly 请求不应发往兼容模型")
            return (Data(), 200)
        }
        await #expect(throws: Problem.self) {
            try await brain.plan("暂停", context: [], state: "", mediaOnly: true, fixtures: nil)
        }
        await #expect(throws: Problem.self) {
            try await brain.plan("客厅灯开着吗", context: [], state: "", mediaOnly: true, fixtures: ["客厅灯"])
        }
    }

    @Test func rejectsWriteToolsUnknownToolsMultipleCallsAndToolCallsInPlainChat() async throws {
        let fixtures = ["客厅灯", "厨房灯"]
        let badPayloads: [Data] = [
            // Write / unknown tools
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(name: "homeOn", arguments: #"{"names":["客厅灯"]}"#)
            ]),
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(name: "homeOff", arguments: #"{"text":"客厅灯"}"#)
            ]),
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(name: "home_plan", arguments: #"{"reply":"好","steps":[{"action":"homeOn","value":0,"text":"客厅灯"}]}"#)
            ]),
            try chatResponse(content: NSNull(), finishReason: "stop", toolCalls: [
                functionToolCall(name: "shell", arguments: #"{"cmd":"rm -rf"}"#)
            ]),
            // Extra unauthorized argument on status tool
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(arguments: #"{"names":["客厅灯"],"action":"homeOff"}"#)
            ]),
            try chatResponse(content: NSNull(), finishReason: "stop", toolCalls: [
                functionToolCall(arguments: #"{"names":["客厅灯"],"brightness":80}"#)
            ]),
            // Multiple tool calls
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(arguments: #"{"names":["客厅灯"]}"#, id: "call_1"),
                functionToolCall(arguments: #"{"names":["厨房灯"]}"#, id: "call_2")
            ]),
            // Legacy function_call field
            try chatResponse(content: NSNull(), finishReason: "stop", functionCall: [
                "name": CompatibleBrain.statusToolName,
                "arguments": #"{"names":["客厅灯"]}"#
            ])
        ]

        for responseData in badPayloads {
            let brain = try makeBrain { _ in (responseData, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("客厅灯开着吗", context: [], state: "", mediaOnly: false, fixtures: fixtures)
            }
        }

        // Plain chat mode must reject any tool call even if the tool name matches home_status.
        let chatToolData = try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
            functionToolCall(arguments: #"{"names":["客厅灯"]}"#)
        ])
        let chatBrain = try makeBrain { _ in (chatToolData, 200) }
        await #expect(throws: Problem.self) {
            try await chatBrain.plan("客厅灯开着吗", context: [], state: "", mediaOnly: false, fixtures: nil)
        }
    }

    @Test func rejectsOutOfScopeDuplicateEmptyOverLimitAndBadArgumentTypes() async throws {
        let thirtyThreeFixtures = (1...33).map { "灯\($0)" }
        let overLimitJSON = #"{"names":["# + thirtyThreeFixtures.map { #""\#($0)""# }.joined(separator: ",") + "]}"
        let badArguments: [Any] = [
            #"{"names":[]}"#,
            #"{"names":["卧室灯"]}"#,
            #"{"names":["灯1 "]}"#,
            #"{"names":["「灯1」"]}"#,
            #"{"names":["灯1","灯1"]}"#,
            overLimitJSON,
            #"{"names":[123]}"#,
            #"{"names":[null]}"#,
            #"{"names":"灯1"}"#,
            #"{}"#,
            #"not-json"#,
            #"{"names":["灯1"]"#,
            ["names": ["灯1"]] // JSON object instead of JSON string
        ]

        for arguments in badArguments {
            let data = try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(arguments: arguments)
            ])
            let brain = try makeBrain { _ in (data, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("查灯", context: [], state: "", mediaOnly: false, fixtures: thirtyThreeFixtures)
            }
        }

        // Invalid fixtures input must be rejected before making a network call.
        let noNetBrain = try makeBrain { _ in
            Issue.record("非法 fixtures 不应触发网络请求")
            return (Data(), 200)
        }
        for invalidFixtures in [[""], ["  "], ["客厅灯\n"], [" 客厅灯"]] {
            await #expect(throws: Problem.self) {
                try await noNetBrain.plan("查灯", context: [], state: "", mediaOnly: false, fixtures: invalidFixtures)
            }
        }
    }

    @Test func rejectsTruncatedMalformedNonUniqueAndProtocolMismatchedResponses() async throws {
        let statusCall = functionToolCall(arguments: #"{"names":["客厅灯"]}"#)
        let invalidResponses: [Data] = [
            // Truncated plain text and truncated tool call
            try chatResponse(content: "客厅灯目前可能", finishReason: "length"),
            try chatResponse(content: NSNull(), finishReason: "length", toolCalls: [statusCall]),
            // Content filter, missing, null, or unknown finish reason
            try chatResponse(content: "被过滤", finishReason: "content_filter"),
            try chatResponse(content: "未完成", finishReason: nil),
            try chatResponse(content: "未完成", finishReason: NSNull()),
            try chatResponse(content: "未知原因", finishReason: "other"),
            // Mismatched finish_reason: tool_calls without any tool_calls
            try chatResponse(content: "纯文本", finishReason: "tool_calls", toolCalls: nil),
            try chatResponse(content: "纯文本", finishReason: "tool_calls", toolCalls: []),
            // Non-unique choices / empty choices
            try chatResponse(content: "回复一", extraChoice: ["index": 1, "finish_reason": "stop", "message": ["role": "assistant", "content": "回复二"]]),
            Data(#"{"choices":[]}"#.utf8),
            Data(#"{}"#.utf8),
            // Wrong role, refusal, empty content, control characters, bad tool type
            try chatResponse(content: "伪造", role: "user"),
            try chatResponse(content: "伪造", role: "tool"),
            try chatResponse(content: "正常", refusal: "我拒绝回答"),
            try chatResponse(content: "   \n  "),
            try chatResponse(content: NSNull()),
            try chatResponse(content: "含非法字符\u{0000}内容"),
            try chatResponse(content: ["unexpected"]),
            try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(arguments: #"{"names":["客厅灯"]}"#, type: "custom")
            ]),
            // Streaming SSE payload instead of non-streaming JSON
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n".utf8),
            // Oversized response > 256 KB
            Data(repeating: UInt8(ascii: " "), count: 262_145)
        ]

        for data in invalidResponses {
            let brain = try makeBrain { _ in (data, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("客厅灯开着吗", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
            }
        }
    }

    @Test func redactsProviderErrorsAndUnexpectedTransportErrors() async throws {
        // HTTP 200 with embedded error object
        let embeddedError = Data(#"{"error":{"message":"SECRET_PROVIDER_TRACE_123"}}"#.utf8)
        let embeddedBrain = try makeBrain { _ in (embeddedError, 200) }
        do {
            _ = try await embeddedBrain.plan("你好", context: [], state: "", mediaOnly: false)
            Issue.record("包含 error 字段的响应不应成功")
        } catch {
            #expect(!error.localizedDescription.contains("SECRET_PROVIDER_TRACE_123"))
        }

        // Non-200 HTTP error with sensitive body
        let httpErrorBrain = try makeBrain { _ in (Data("SENSITIVE_TOKEN_LEAK".utf8), 500) }
        do {
            _ = try await httpErrorBrain.plan("你好", context: [], state: "", mediaOnly: false)
            Issue.record("HTTP 500 不应成功")
        } catch {
            #expect(error.localizedDescription.contains("500"))
            #expect(!error.localizedDescription.contains("SENSITIVE_TOKEN_LEAK"))
        }

        // Unexpected custom transport error with sensitive details
        struct SecretTransportError: LocalizedError {
            var errorDescription: String? { "INTERNAL_RAW_SOCKET_SECRET" }
        }
        let customErrBrain = try makeBrain { _ in throw SecretTransportError() }
        do {
            _ = try await customErrBrain.plan("你好", context: [], state: "", mediaOnly: false)
            Issue.record("底层传输异常不应成功")
        } catch {
            #expect(!error.localizedDescription.contains("INTERNAL_RAW_SOCKET_SECRET"))
        }
    }

    @Test func probeSendsSyntheticChatWithoutContextOrToolsAndReturnsShortChineseResult() async throws {
        let brain = try makeBrain(model: "qwen3:4b") { request in
            let body = try decodeRequestBody(request)
            #expect(body["model"] as? String == "qwen3:4b")
            #expect(body["stream"] as? Bool == false)
            #expect(body["tools"] == nil)
            #expect(body["tool_choice"] == nil)
            let messages = try #require(body["messages"] as? [JSONObject])
            #expect(messages.count == 2)
            let userContent = try #require(messages[1]["content"] as? String)
            #expect(!userContent.contains("最近对话"))
            return (try chatResponse(content: "已就绪"), 200)
        }

        let summary = try await brain.probe()
        #expect(summary.contains("对话测试通过"))
        #expect(summary.contains("qwen3:4b"))
        #expect(summary.contains("ms"))
        #expect(summary.contains("已就绪"))

        // Probe must fail if the backend tries to return tool calls or fails with HTTP error.
        let toolProbeBrain = try makeBrain { _ in
            let call = functionToolCall(arguments: #"{"names":["客厅灯"]}"#)
            return (try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [call]), 200)
        }
        await #expect(throws: Problem.self) {
            try await toolProbeBrain.probe()
        }
    }

    @Test func cancellationPropagatesBeforeAndDuringHTTPRequest() async throws {
        // 1. Pre-cancelled task must not touch transport.
        let preCancelledBrain = try makeBrain { _ in
            Issue.record("已取消的任务不应发起 HTTP 请求")
            return (Data(), 200)
        }
        let preTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preCancelledBrain.plan("你好", context: [], state: "", mediaOnly: false)
        }
        await #expect(throws: CancellationError.self) {
            try await preTask.value
        }

        // 2. Cancelled mid-flight during transport (transport observes cancellation).
        let midStarted = Signal()
        let midCancelled = Signal()
        let inFlightBrain = try makeBrain { _ in
            try await withTaskCancellationHandler {
                await midStarted.fire()
                await midCancelled.wait()
                try Task.checkCancellation()
                return (try chatResponse(content: "迟到的回复"), 200)
            } onCancel: {
                Task { await midCancelled.fire() }
            }
        }
        let midTask = Task {
            try await inFlightBrain.plan("你好", context: [], state: "", mediaOnly: false)
        }
        await midStarted.wait()
        midTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await midTask.value
        }

        // 3. Cancelled mid-flight when URLSession-style URLError(.cancelled) is thrown.
        let urlStarted = Signal()
        let urlCancelled = Signal()
        let threwURLError = Signal()
        let urlCancelledBrain = try makeBrain { _ in
            await withTaskCancellationHandler {
                await urlStarted.fire()
                await urlCancelled.wait()
            } onCancel: {
                Task { await urlCancelled.fire() }
            }
            await threwURLError.fire()
            throw URLError(.cancelled)
        }
        let urlTask = Task {
            try await urlCancelledBrain.probe()
        }
        await urlStarted.wait()
        urlTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await urlTask.value
        }
        #expect(await threwURLError.isSignaled)
    }

    @Test(arguments: ["tool_calls", "stop"])
    func mediaControlSupportsAllNineSafeActionsAndCompoundNegatedHomeSentences(finishReason: String) async throws {
        let cases: [(args: String, expected: ToolCall)] = [
            (#"{"action":"pause"}"#, ToolCall(.pause)),
            (#"{"action":"pause","value":0}"#, ToolCall(.pause)),
            (#"{"action":"play"}"#, ToolCall(.play)),
            (#"{"action":"next"}"#, ToolCall(.nextTrack)),
            (#"{"action":"previous","value":0}"#, ToolCall(.previousTrack)),
            (#"{"action":"seek","value":30}"#, ToolCall(.seek, value: 30)),
            (#"{"action":"seek","value":-10}"#, ToolCall(.seek, value: -10)),
            (#"{"action":"set_volume","value":0}"#, ToolCall(.systemVolume, value: 0)),
            (#"{"action":"set_volume","value":65}"#, ToolCall(.systemVolume, value: 65)),
            (#"{"action":"set_volume","value":100}"#, ToolCall(.systemVolume, value: 100)),
            (#"{"action":"adjust_volume","value":10}"#, ToolCall(.adjustSystemVolume, value: 10)),
            (#"{"action":"adjust_volume","value":-15}"#, ToolCall(.adjustSystemVolume, value: -15)),
            (#"{"action":"mute"}"#, ToolCall(.muteSystem)),
            (#"{"action":"unmute","value":0}"#, ToolCall(.unmuteSystem))
        ]

        for entry in cases {
            let brain = try makeBrain { _ in
                let call = functionToolCall(name: CompatibleBrain.mediaToolName, arguments: entry.args)
                return (try chatResponse(content: NSNull(), finishReason: finishReason, toolCalls: [call]), 200)
            }
            let plan = try await brain.plan("先别关，暂停电影", context: [], state: "", mediaOnly: false, fixtures: nil)
            #expect(plan.steps == [entry.expected])
            #expect(!plan.reply.isEmpty)
            #expect(plan.reply.count <= 180)
            _ = try CompatibleBrain.validateCompatiblePlan(plan)
            _ = try plan.checked(mediaOnly: false, desktop: false)
        }

        // Compound sentence mentioning a negated home fixture exposes both tools and validates cleanly for pause-only.
        let compoundBrain = try makeBrain { request in
            let body = try decodeRequestBody(request)
            let messages = try #require(body["messages"] as? [JSONObject])
            let system = try #require(messages[0]["content"] as? String)
            #expect(system.contains(CompatibleBrain.statusToolName))
            #expect(system.contains(CompatibleBrain.mediaToolName))
            #expect(system.contains("tool_calls"))
            // Prompt must never contain pseudo-code call examples that small local models parrot in plain text.
            #expect(!system.contains("media_control("))
            #expect(!system.contains("home_status("))
            #expect(!system.contains(#"action 为 "pause""#))
            #expect(!system.contains("action: "))
            // Tool schema must expose explicit bilingual action guidance.
            let tools = try #require(body["tools"] as? [JSONObject])
            let mediaFn = try #require(tools.compactMap { $0["function"] as? JSONObject }.first {
                ($0["name"] as? String) == CompatibleBrain.mediaToolName
            })
            let mediaParams = try #require(mediaFn["parameters"] as? JSONObject)
            let mediaProps = try #require(mediaParams["properties"] as? JSONObject)
            let actionProp = try #require(mediaProps["action"] as? JSONObject)
            let actionDesc = try #require(actionProp["description"] as? String)
            #expect(actionDesc.contains("pause=暂停播放/暂停电影"))
            #expect(actionDesc.contains("play=继续播放/播放"))

            let call = functionToolCall(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
            return (try chatResponse(content: "好的，不关客厅灯，先暂停电影。", finishReason: finishReason, toolCalls: [call]), 200)
        }
        let compoundPlan = try await compoundBrain.plan(
            "先别关客厅灯，暂停电影",
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: ["客厅灯"]
        )
        #expect(compoundPlan.steps == [ToolCall(.pause)])
        #expect(compoundPlan.reply == "好的，不关客厅灯，先暂停电影。")
        _ = try CompatibleBrain.validateCompatiblePlan(compoundPlan)
        _ = try compoundPlan.checked(mediaOnly: false, desktop: false)

        // Security invariant: plain-text pseudo-code like "media_control(action: pause)" must NEVER be parsed as an action.
        let pseudoTextBrain = try makeBrain { _ in
            (try chatResponse(content: "media_control(action: pause)", finishReason: "stop", toolCalls: nil), 200)
        }
        let pseudoPlan = try await pseudoTextBrain.plan("先别关，暂停电影", context: [], state: "", mediaOnly: false, fixtures: nil)
        #expect(pseudoPlan.steps.isEmpty)
        #expect(pseudoPlan.reply == "media_control(action: pause)")
    }

    @Test func mediaControlRejectsInvalidArgumentsExtraFieldsForbiddenToolsAndProbeToolCalls() async throws {
        let invalidMediaArgs: [Any] = [
            #"{}"#,
            #"{"action":""}"#,
            #"{"action":"home_on"}"#,
            #"{"action":"open_app"}"#,
            #"{"action":"stop"}"#,
            #"{"action":"pause","value":1}"#,
            #"{"action":"play","value":-1}"#,
            #"{"action":"next","value":2}"#,
            #"{"action":"previous","value":1}"#,
            #"{"action":"mute","value":1}"#,
            #"{"action":"unmute","value":1}"#,
            #"{"action":"pause","value":"0"}"#,
            #"{"action":"pause","value":false}"#,
            #"{"action":"pause","device":"客厅灯"}"#,
            #"{"action":"seek"}"#,
            #"{"action":"seek","value":0}"#,
            #"{"action":"seek","value":3601}"#,
            #"{"action":"seek","value":-3601}"#,
            #"{"action":"seek","value":1.5}"#,
            #"{"action":"seek","value":"30"}"#,
            #"{"action":"seek","value":true}"#,
            #"{"action":"set_volume"}"#,
            #"{"action":"set_volume","value":-1}"#,
            #"{"action":"set_volume","value":101}"#,
            #"{"action":"set_volume","value":false}"#,
            #"{"action":"adjust_volume"}"#,
            #"{"action":"adjust_volume","value":0}"#,
            #"{"action":"adjust_volume","value":101}"#,
            #"{"action":"adjust_volume","value":-101}"#,
            #"not-json"#,
            ["action": "pause"]
        ]

        for arguments in invalidMediaArgs {
            let data = try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(name: CompatibleBrain.mediaToolName, arguments: arguments)
            ])
            let brain = try makeBrain { _ in (data, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("暂停", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
            }
        }

        // Mixed home_status + media_control in one turn must be rejected.
        let mixedToolCalls = try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
            functionToolCall(name: CompatibleBrain.statusToolName, arguments: #"{"names":["客厅灯"]}"#, id: "call_1"),
            functionToolCall(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#, id: "call_2")
        ])
        let mixedBrain = try makeBrain { _ in (mixedToolCalls, 200) }
        await #expect(throws: Problem.self) {
            try await mixedBrain.plan("查客厅灯并暂停", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
        }

        // Forbidden hallucinated tools must always be rejected.
        for badTool in ["home_on", "control_home", "open_app", "home_scene", "mac_action"] {
            let data = try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [
                functionToolCall(name: badTool, arguments: #"{"target":"客厅灯"}"#)
            ])
            let brain = try makeBrain { _ in (data, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("打开客厅灯", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯"])
            }
        }

        // Probe disables all tools and rejects even media_control.
        let probeMediaBrain = try makeBrain { request in
            let body = try decodeRequestBody(request)
            #expect(body["tools"] == nil)
            #expect(body["tool_choice"] == nil)
            let call = functionToolCall(name: CompatibleBrain.mediaToolName, arguments: #"{"action":"pause"}"#)
            return (try chatResponse(content: NSNull(), finishReason: "tool_calls", toolCalls: [call]), 200)
        }
        await #expect(throws: Problem.self) {
            try await probeMediaBrain.probe()
        }
    }

    @Test func validateCompatiblePlanEnforcesHardSafetyBoundariesAndConnectivityClassification() throws {
        // Allowed plans: empty, read-only homeStatus, whitelisted home writes (evaluated by ExecutionPolicy), or low-risk media/volume.
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "好。", steps: []))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "查灯。", steps: [ToolCall(.homeStatus, text: "客厅灯")]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "开灯。", steps: [ToolCall(.homeOn, text: "客厅灯")]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "关灯。", steps: [ToolCall(.homeOff, text: "客厅灯")]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "调光。", steps: [ToolCall(.homeBrightness, value: 50, text: "客厅灯")]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "场景。", steps: [ToolCall(.homeScene, text: "观影模式")]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "暂停。", steps: [ToolCall(.pause)]))
        _ = try CompatibleBrain.validateCompatiblePlan(Plan(reply: "音量。", steps: [ToolCall(.systemVolume, value: 40)]))

        // Forbidden plans: desktop actions, systemStatus, duplicate targets, scene mixed with write, or mixed categories.
        let forbiddenPlans: [Plan] = [
            Plan(reply: "打开", steps: [ToolCall(.openApp, text: "计算器")]),
            Plan(reply: "点击", steps: [ToolCall(.click, text: "播放")]),
            Plan(reply: "系统状态", steps: [ToolCall(.systemStatus)]),
            Plan(reply: "重复查询", steps: [ToolCall(.homeStatus, text: "客厅灯"), ToolCall(.homeStatus, text: "客厅灯")]),
            Plan(reply: "重复控制", steps: [ToolCall(.homeOn, text: "客厅灯"), ToolCall(.homeOff, text: "客厅灯")]),
            Plan(reply: "场景混写", steps: [ToolCall(.homeScene, text: "观影模式"), ToolCall(.homeOn, text: "客厅灯")]),
            Plan(reply: "混合查写", steps: [ToolCall(.homeStatus, text: "客厅灯"), ToolCall(.homeOn, text: "厨房灯")]),
            Plan(reply: "混合媒体", steps: [ToolCall(.homeStatus, text: "客厅灯"), ToolCall(.pause)]),
            Plan(reply: "混合写媒体", steps: [ToolCall(.homeOn, text: "客厅灯"), ToolCall(.pause)])
        ]
        for plan in forbiddenPlans {
            #expect(throws: Problem.self) {
                _ = try CompatibleBrain.validateCompatiblePlan(plan)
            }
        }

        // Connectivity error classification distinguishes unreachable servers from cancellation and protocol errors.
        #expect(CompatibleBrain.isConnectivityError(URLError(.cannotConnectToHost)))
        #expect(CompatibleBrain.isConnectivityError(URLError(.timedOut)))
        #expect(CompatibleBrain.isConnectivityError(POSIXError(.ECONNREFUSED)))
        #expect(CompatibleBrain.isConnectivityError(Problem.message("无法连接兼容服务，请检查地址、服务状态及超时设置")))
        #expect(CompatibleBrain.isConnectivityError(Problem.message("兼容服务请求失败（HTTP 503），请检查地址、模型名和访问权限")))
        #expect(!CompatibleBrain.isConnectivityError(CancellationError()))
        #expect(!CompatibleBrain.isConnectivityError(URLError(.cancelled)))
        #expect(!CompatibleBrain.isConnectivityError(Problem.message("兼容模型尝试调用未授权工具，已拒绝")))
        #expect(!CompatibleBrain.isConnectivityError(Problem.message("兼容服务请求失败（HTTP 500），请检查地址、模型名和访问权限")))
    }

    @Test func kvCacheStableSystemPrefixDeterministicFixtureOrderAndMaxTokensSerialization() async throws {
        actor BodyCapture {
            var bodies = [Data]()
            func append(_ data: Data) { bodies.append(data) }
            func all() -> [Data] { bodies }
        }

        let capture = BodyCapture()
        let brain = try makeBrain(model: "qwen2.5:7b") { request in
            await capture.append(try #require(request.httpBody))
            return (try chatResponse(content: "好的。"), 200)
        }

        _ = try await brain.plan("第一个问题", context: [], state: "", mediaOnly: false, fixtures: ["客厅灯", "厨房灯"])
        _ = try await brain.plan("第二个完全不同的问题", context: ["上一轮 → 回复"], state: "", mediaOnly: false, fixtures: ["厨房灯", "客厅灯", "客厅灯"])
        _ = try await brain.plan("纯聊天问题", context: [], state: "", mediaOnly: false, fixtures: nil)

        let rawBodies = await capture.all()
        let bodies = try rawBodies.map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
        #expect(bodies.count == 3)

        let sys0 = try #require(((bodies[0]["messages"] as? [JSONObject])?.first)?["content"] as? String)
        let sys1 = try #require(((bodies[1]["messages"] as? [JSONObject])?.first)?["content"] as? String)
        let sys2 = try #require(((bodies[2]["messages"] as? [JSONObject])?.first)?["content"] as? String)

        // Identical fixture set in different input orders produces byte-identical system message and sorted enum.
        #expect(sys0 == sys1)
        #expect(sys0.hasPrefix(sys2))
        #expect(sys2.contains("≤25字"))

        // Default max_tokens is serialized on every request.
        for body in bodies {
            #expect(body["max_tokens"] as? Int == CompatibleBrain.defaultMaxTokens)
        }

        // Custom maxTokens is respected and serialized cleanly.
        let customCapture = BodyCapture()
        let customBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen2.5:7b",
            maxTokens: 128
        ) { request in
            await customCapture.append(try #require(request.httpBody))
            return (try chatResponse(content: "已就绪"), 200)
        }
        _ = try await customBrain.plan("你好", context: [], state: "", mediaOnly: false)
        _ = try await customBrain.probe()
        let customRaw = await customCapture.all()
        let customBodies = try customRaw.map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
        #expect(customBodies.count == 2)
        #expect(customBodies[0]["max_tokens"] as? Int == 128)
        #expect(customBodies[1]["max_tokens"] as? Int == 64)
    }

    @Test func reasoningEffortSuppressionAppliesToLoopbackAndReasoningFamiliesAcrossAllPaths() async throws {
        actor RequestLog {
            var bodies = [Data]()
            func record(_ request: URLRequest) throws {
                bodies.append(try #require(request.httpBody))
            }
            func all() -> [Data] { bodies }
        }

        // 1. Loopback endpoints always include "reasoning_effort": "none" for plan, planStreaming, probe, and askVision.
        for modelName in ["gemma4:12b", "qwen3:8b", "qwen2.5:7b-instruct", "qwen3-vl:4b-instruct"] {
            let log = RequestLog()
            let endpoint = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
            let brain = try CompatibleBrain(
                endpoint: endpoint,
                model: modelName,
                transport: { request in
                    try await log.record(request)
                    return (try chatResponse(content: "已收到"), 200)
                },
                streamTransport: { request in
                    try await log.record(request)
                    let sse = Data("data: {\"choices\":[{\"delta\":{\"content\":\"流式回复\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)
                    let stream = AsyncThrowingStream<Data, Error> { continuation in
                        continuation.yield(sse)
                        continuation.finish()
                    }
                    return (stream, 200, "text/event-stream")
                }
            )
            #expect(brain.shouldSuppressReasoningEffort)
            _ = try await brain.plan("你好", context: [], state: "", mediaOnly: false)
            _ = try await brain.planStreaming("你好", context: [], state: "", mediaOnly: false)
            _ = try await brain.probe()
            _ = try await brain.askVision(question: "这是什么？", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]))

            let recorded = try await log.all().map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
            #expect(recorded.count == 4)
            for req in recorded {
                #expect(req["reasoning_effort"] as? String == "none", "Model \(modelName) on loopback must set reasoning_effort=none")
            }
        }

        // 2. Remote HTTPS reasoning-family models (case-insensitive prefix) also include "reasoning_effort": "none".
        for remoteReasoningModel in ["Gemma4:12b", "qwen3:32b", "DeepSeek-R1:8b", "qwq:32b", "ollama/gemma4:12b"] {
            let log = RequestLog()
            let remoteBrain = try makeBrain(address: "https://example.org/v1", model: remoteReasoningModel) { request in
                try await log.record(request)
                return (try chatResponse(content: "收到"), 200)
            }
            #expect(remoteBrain.shouldSuppressReasoningEffort)
            _ = try await remoteBrain.plan("你好", context: [], state: "", mediaOnly: false)
            let recorded = try await log.all().map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
            #expect(recorded.count == 1)
            #expect(recorded[0]["reasoning_effort"] as? String == "none")
        }

        // 3. Remote HTTPS non-reasoning model omits "reasoning_effort".
        let remotePlainLog = RequestLog()
        let remotePlainBrain = try makeBrain(address: "https://example.org/v1", model: "llama-3.3") { request in
            try await remotePlainLog.record(request)
            return (try chatResponse(content: "收到"), 200)
        }
        #expect(!remotePlainBrain.shouldSuppressReasoningEffort)
        _ = try await remotePlainBrain.plan("你好", context: [], state: "", mediaOnly: false)
        let plainRecorded = try await remotePlainLog.all().map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
        #expect(plainRecorded.count == 1)
        #expect(plainRecorded[0]["reasoning_effort"] == nil)
    }

    @Test func reasoningEffortHttp400AutoStripsAndRetriesOnceForNonStreamingAndStreaming() async throws {
        actor AttemptTracker {
            var bodies = [Data]()
            func append(_ request: URLRequest) throws -> Int {
                bodies.append(try #require(request.httpBody))
                return bodies.count
            }
            func all() -> [Data] { bodies }
        }

        // 1. Non-streaming plan: first request gets HTTP 400 mentioning reasoning_effort -> auto retries without it and succeeds.
        let nonStreamTracker = AttemptTracker()
        let nonStreamBrain = try makeBrain(address: "http://127.0.0.1:11434/v1", model: "gemma4:12b") { request in
            let attempt = try await nonStreamTracker.append(request)
            if attempt == 1 {
                let err = Data(#"{"error":{"message":"Unknown field: reasoning_effort"}}"#.utf8)
                return (err, 400)
            }
            return (try chatResponse(content: "降级重试成功。"), 200)
        }
        let nonStreamPlan = try await nonStreamBrain.plan("你好", context: [], state: "", mediaOnly: false)
        #expect(nonStreamPlan.reply == "降级重试成功。")
        let nonStreamBodies = try await nonStreamTracker.all().map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
        #expect(nonStreamBodies.count == 2)
        #expect(nonStreamBodies[0]["reasoning_effort"] as? String == "none")
        #expect(nonStreamBodies[1]["reasoning_effort"] == nil)

        // 2. Streaming SSE planStreaming: first request gets HTTP 400 unknown parameter -> retries without reasoning_effort and streams cleanly.
        let streamTracker = AttemptTracker()
        let streamBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "qwen3:8b",
            streamTransport: { request in
                let attempt = try await streamTracker.append(request)
                if attempt == 1 {
                    let errStream = AsyncThrowingStream<Data, Error> { continuation in
                        continuation.yield(Data(#"{"error":{"message":"Unrecognized request argument supplied: reasoning_effort"}}"#.utf8))
                        continuation.finish()
                    }
                    return (errStream, 400, "application/json")
                }
                let okStream = AsyncThrowingStream<Data, Error> { continuation in
                    let line = Data("data: {\"choices\":[{\"delta\":{\"content\":\"流式重试成功。\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)
                    continuation.yield(line)
                    continuation.finish()
                }
                return (okStream, 200, "text/event-stream")
            }
        )
        let streamPlan = try await streamBrain.planStreaming("你好", context: [], state: "", mediaOnly: false)
        #expect(streamPlan.reply == "流式重试成功。")
        let streamBodies = try await streamTracker.all().map { try #require(JSONSerialization.jsonObject(with: $0) as? JSONObject) }
        #expect(streamBodies.count == 2)
        #expect(streamBodies[0]["reasoning_effort"] as? String == "none")
        #expect(streamBodies[1]["reasoning_effort"] == nil)

        // 3. Unrelated HTTP 400 (e.g. model not found) must NOT retry and must redact raw error details.
        let unrelatedTracker = AttemptTracker()
        let unrelatedBrain = try makeBrain(address: "http://127.0.0.1:11434/v1", model: "gemma4:12b") { request in
            _ = try await unrelatedTracker.append(request)
            return (Data(#"{"error":{"message":"model gemma4:12b not found SECRET_INTERNAL"}}"#.utf8), 400)
        }
        do {
            _ = try await unrelatedBrain.plan("你好", context: [], state: "", mediaOnly: false)
            Issue.record("无关 HTTP 400 不应成功")
        } catch {
            #expect(error.localizedDescription.contains("400"))
            #expect(!error.localizedDescription.contains("SECRET_INTERNAL"))
        }
        #expect(await unrelatedTracker.all().count == 1)
    }

    @Test func reasoningOnlyEmptyContentNeverSucceedsSilentlyInNonStreamingStreamingOrVision() async throws {
        // 1. Non-streaming response where thinking burned max_tokens: content == "" and reasoning != "".
        for finishReason in ["length", "stop"] {
            let payload: JSONObject = [
                "choices": [[
                    "index": 0,
                    "finish_reason": finishReason,
                    "message": [
                        "role": "assistant",
                        "content": "",
                        "reasoning": "Thinking Process: let me think for 200 tokens..."
                    ] as JSONObject
                ]]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let brain = try makeBrain(model: "gemma4:12b") { _ in (data, 200) }
            await #expect(throws: Problem.self) {
                try await brain.plan("你好", context: [], state: "", mediaOnly: false)
            }
        }

        // 2. Streaming SSE response emitting only delta.reasoning with empty content must fail cleanly without leaking reasoning.
        actor DeltaRecorder {
            var chunks = [String]()
            func append(_ s: String) { chunks.append(s) }
            func all() -> [String] { chunks }
        }
        let deltas = DeltaRecorder()
        let sseBrain = try CompatibleBrain(
            endpoint: CompatibleEndpoint("http://127.0.0.1:11434/v1"),
            model: "gemma4:12b",
            streamTransport: { _ in
                let c1 = Data("data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning\":\"Internal chain of thought\"},\"finish_reason\":null}]}\n\n".utf8)
                let c2 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n".utf8)
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(c1)
                    continuation.yield(c2)
                    continuation.finish()
                }
                return (stream, 200, "text/event-stream")
            }
        )
        await #expect(throws: Problem.self) {
            try await sseBrain.planStreaming(
                "你好",
                context: [],
                state: "",
                mediaOnly: false,
                onContentDelta: { delta in await deltas.append(delta) }
            )
        }
        #expect(await deltas.all().isEmpty)

        // 3. Vision response with reasoning only and empty content must also fail cleanly.
        let visionReasoningOnly = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "finish_reason": "length",
                "message": [
                    "role": "assistant",
                    "content": "",
                    "reasoning": "Analyzing image..."
                ]
            ]]
        ])
        let visionBrain = try makeBrain(model: "qwen3-vl:4b-instruct") { _ in (visionReasoningOnly, 200) }
        await #expect(throws: Problem.self) {
            try await visionBrain.askVision(question: "图里有什么？", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        }
    }
}
