import Foundation

public protocol TextPlanner: Sendable {
    func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]?) async throws -> Plan
}

extension CloudBrain: TextPlanner {}

extension CompatibleBrain: TextPlanner {
    /// The read-only home query tool exposed when explicit home fixtures are supplied.
    public static let statusToolName = "home_status"
    /// The whitelisted home control tool exposed when explicit home fixtures are supplied.
    public static let homeControlToolName = "home_control"
    /// The restricted low-risk local media/volume tool exposed during compatible planning.
    public static let mediaToolName = "media_control"

    /// Household tools permitted in compatible mode (still subject to unified `ExecutionPolicy`
    /// whitelist verification, risk tiering, and high-risk confirmation).
    public static let allowedHomeTools: Set<Tool> = [
        .homeStatus, .homeOn, .homeOff, .homeBrightness, .homeScene
    ]

    /// Low-risk media playback and system-audio tools permitted in compatible mode.
    public static let allowedMediaTools: Set<Tool> = [
        .play, .pause, .seek, .nextTrack, .previousTrack,
        .systemVolume, .adjustSystemVolume, .muteSystem, .unmuteSystem
    ]

    private static let homeControlActionNames = [
        "turn_on", "turn_off", "set_brightness", "dim", "brighten", "activate_scene"
    ]

    private static let mediaActionNames = [
        "pause", "play", "next", "previous", "seek",
        "set_volume", "adjust_volume", "mute", "unmute"
    ]

    private static let maxResponseBytes = 262_144
    private static let maxReplyLength = 180
    private static let maxQueryTargets = 6
    private static let probePrompt = "连接测试：请用简短中文回复“已就绪”，不要执行任何操作。"

    public func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]? = nil) async throws -> Plan {
        try await planInternal(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            allowTools: true
        )
    }

    /// Verify basic Chinese chat connectivity using a synthetic request with no real context or tools.
    public func probe() async throws -> String {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let result = try await planInternal(
            Self.probePrompt,
            context: [],
            state: "",
            mediaOnly: false,
            fixtures: nil,
            allowTools: false
        )
        try Task.checkCancellation()
        guard result.steps.isEmpty else {
            throw Problem.message("连接测试返回了非预期动作，未通过")
        }
        let elapsed = start.duration(to: .now).components
        let ms = max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let preview = result.reply.count > 40 ? String(result.reply.prefix(40)) + "…" : result.reply
        return "对话测试通过 · \(model) · \(ms) ms · \(preview)"
    }

    /// Checks whether a single step satisfies the compatible-mode hard safety boundary.
    public static func isValidCompatibleStep(_ step: ToolCall) -> Bool {
        step.valid && (allowedHomeTools.contains(step.action) || allowedMediaTools.contains(step.action))
    }

    /// Enforces the compatible-mode hard safety boundary on a parsed plan:
    /// empty, all `.homeStatus` (unique, <= 6), all home writes (unique, <= 6, scenes standalone),
    /// or all low-risk media/volume actions — never desktop actions, and never mixing categories.
    public static func validateCompatiblePlan(_ plan: Plan) throws -> Plan {
        guard !plan.steps.isEmpty else { return plan }
        guard plan.steps.count <= maxQueryTargets else {
            throw Problem.message("一次最多处理 \(maxQueryTargets) 项操作，请分次说明。")
        }
        for step in plan.steps {
            guard step.valid else {
                throw Problem.message("操作参数不完整，暂时没法执行。")
            }
            if step.action.desktop {
                throw Problem.message("当前暂不支持控制电脑桌面。")
            }
            guard allowedHomeTools.contains(step.action) || allowedMediaTools.contains(step.action) else {
                throw Problem.message("这个操作暂时不支持。")
            }
        }
        let hasHomeStatus = plan.steps.contains { $0.action == .homeStatus }
        let hasHomeWrite = plan.steps.contains { $0.action.household && $0.action != .homeStatus }
        let hasMedia = plan.steps.contains { allowedMediaTools.contains($0.action) }
        let categoryCount = [hasHomeStatus, hasHomeWrite, hasMedia].filter { $0 }.count
        guard categoryCount <= 1 else {
            throw Problem.message("请把查询、家居控制和媒体操作分开说。")
        }
        if hasHomeStatus || hasHomeWrite {
            let names = plan.steps.map(\.text)
            guard Set(names).count == names.count else {
                throw Problem.message("同一台设备重复指定了多次，已取消本次操作。")
            }
            if plan.steps.contains(where: { $0.action == .homeScene }) && plan.steps.count > 1 {
                throw Problem.message("切换场景请单独说，不要和其他设备操作混在一起。")
            }
        }
        return plan
    }

    /// Identifies network/service-unreachable failures (never cancellations or model/protocol errors).
    public static func isConnectivityError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if error is POSIXError {
            return true
        }
        if let problem = error as? Problem, case .message(let text) = problem {
            if text.hasPrefix("无法连接兼容服务") { return true }
            if text.contains("HTTP 502") || text.contains("HTTP 503") || text.contains("HTTP 504") {
                return true
            }
        }
        return false
    }

    private func planInternal(
        _ text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        allowTools: Bool
    ) async throws -> Plan {
        try Task.checkCancellation()
        guard !mediaOnly else {
            throw Problem.message("快捷指令入口仅支持本机媒体控制，请直接使用语音或文字对话。")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !Self.containsIllegalControlCharacter(trimmedText) else {
            throw Problem.message("输入内容无效，未发送给模型。")
        }
        let allowedFixtures = allowTools ? try Self.normalizedFixtures(fixtures) : nil
        let body = try buildRequestBody(
            text: trimmedText,
            context: context,
            fixtures: allowedFixtures,
            allowTools: allowTools
        )

        let data: Data
        do {
            data = try await postChat(body)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch let posix as POSIXError {
            try Task.checkCancellation()
            _ = posix
            throw Problem.message("无法连接兼容服务，请检查地址、服务状态及超时设置")
        } catch {
            try Task.checkCancellation()
            throw Problem.message("模型服务请求失败，未获得回复。")
        }

        try Task.checkCancellation()
        let plan = try Self.parseResponse(data, fixtures: allowedFixtures, allowTools: allowTools)
        let validated = try Self.validateCompatiblePlan(plan)
        return try validated.checked(mediaOnly: mediaOnly, desktop: false)
    }

    // MARK: - Request Construction

    /// Byte-stable system prompt prefix shared across turns to maximize llama-server / Ollama prompt KV cache reuse.
    private static let probeSystemPrompt = """
    你是中文家庭助手，当前仅做连接测试与普通对话，无可用工具。直接用1句简短中文回答（≤25字），勿声称已执行操作。
    """

    private static let toolSystemBasePrefix = """
    你是中文家庭助手，回复自然简短口语化，尽量1句中文（≤25字）。
    调用工具必须使用标准 tool_calls，严禁在纯文本中输出工具名、参数或伪代码。
    支持本机媒体与音量控制（\(mediaToolName)），暂不支持控制电脑桌面。
    若用户否定家居操作但同时要求媒体控制（如不关灯但暂停电影或调音量），忽略被否定的家居部分，只用 tool_calls 调用 \(mediaToolName)。
    纯否定、取消（算了/别动）、转述引用（他说/她说）或控制电脑桌面时，不调用工具，直接用简短自然中文回复。
    """

    private static let homeToolsSystemSuffix = """
    已开放家居查询（\(statusToolName)）与家居控制（\(homeControlToolName)），最多\(maxQueryTargets)项不重复。
    询问设备状态（如开着吗、亮着吗、关着吗）调用 \(statusToolName)；明确要求开关灯、调亮度或切换场景时调用 \(homeControlToolName)。
    只操作清单中已绑定的设备；未在清单中的设备绝不调用工具，直接自然告知还没绑定该设备。
    """

    private func buildRequestBody(text: String, context: [String], fixtures: [String]?, allowTools: Bool) throws -> Data {
        let systemPrompt: String
        if !allowTools {
            systemPrompt = Self.probeSystemPrompt
        } else if let fixtures {
            let list = fixtures.map { "「\($0)」" }.joined(separator: "、")
            systemPrompt = Self.toolSystemBasePrefix + "\n" + Self.homeToolsSystemSuffix + "\n已绑定设备：\(list)。"
        } else {
            systemPrompt = Self.toolSystemBasePrefix
        }

        let cleanedContext = context
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.containsIllegalControlCharacter($0) }
            .suffix(4)
            .map { String($0.prefix(440)) }

        let userContent: String
        if cleanedContext.isEmpty {
            userContent = text
        } else {
            let history = cleanedContext.map { "- " + $0 }.joined(separator: "\n")
            userContent = "最近对话（已结束，仅供追问参考，不可重放）：\n\(history)\n\n当前输入：\n\(text)"
        }

        var payload: [String: Any] = [
            "model": model,
            "stream": false,
            "max_tokens": allowTools ? maxTokens : min(maxTokens, 64),
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        if allowTools {
            var tools: [[String: Any]] = []
            if let fixtures {
                let statusParameters: [String: Any] = [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["names"],
                    "properties": [
                        "names": [
                            "type": "array",
                            "minItems": 1,
                            "maxItems": Self.maxQueryTargets,
                            "items": [
                                "type": "string",
                                "enum": fixtures
                            ]
                        ]
                    ]
                ]
                tools.append([
                    "type": "function",
                    "function": [
                        "name": Self.statusToolName,
                        "description": "只读查询指定家庭设备当前状态，不修改设备。",
                        "parameters": statusParameters
                    ]
                ])

                let homeControlParameters: [String: Any] = [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["action", "target"],
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": Self.homeControlActionNames,
                            "description": "turn_on=打开，turn_off=关闭，set_brightness=设亮度(0-100)，dim=调暗，brighten=调亮，activate_scene=切换场景。"
                        ],
                        "target": [
                            "type": "string",
                            "enum": fixtures,
                            "description": "必须从已绑定设备清单中选择准确名称。"
                        ],
                        "brightness": [
                            "type": "integer",
                            "minimum": 0,
                            "maximum": 100,
                            "description": "可选，0到100；set_brightness 必填，dim/brighten 可省略。"
                        ]
                    ]
                ]
                tools.append([
                    "type": "function",
                    "function": [
                        "name": Self.homeControlToolName,
                        "description": "控制已绑定家庭设备（开关灯、调亮度或切换场景），不可控制未绑定设备或电脑桌面。",
                        "parameters": homeControlParameters
                    ]
                ])
            }
            let mediaParameters: [String: Any] = [
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": Self.mediaActionNames,
                        "description": "pause=暂停播放/暂停电影，play=继续播放/播放，next=下一首/下一集，previous=上一首/上一集，seek=快进/后退，set_volume=设音量(0-100)，adjust_volume=调音量，mute=静音，unmute=取消静音。"
                    ],
                    "value": [
                        "type": "integer",
                        "description": "seek必填(-3600..3600非0)；set_volume必填(0..100)；adjust_volume必填(-100..100非0)；其余省略或0。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.mediaToolName,
                    "description": "控制本机媒体播放与系统音量，不控制家居或桌面应用。",
                    "parameters": mediaParameters
                ]
            ])
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }

        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            throw Problem.message("无法构造模型请求。")
        }
    }

    // MARK: - Response Parsing & Validation

    private struct StatusArguments: Decodable {
        let names: [String]
    }

    private struct HomeControlArguments: Decodable {
        let action: String
        let target: String
        let brightness: Int?
    }

    private struct MediaArguments: Decodable {
        let action: String
        let value: Int?
    }

    private static func parseResponse(_ data: Data, fixtures: [String]?, allowTools: Bool) throws -> Plan {
        guard !data.isEmpty, data.count < maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.message("模型返回内容无法识别，未执行。")
        }

        if let errorValue = root["error"], !(errorValue is NSNull) {
            throw Problem.message("模型服务返回错误，未获得有效回复。")
        }

        guard let choices = root["choices"] as? [[String: Any]], choices.count == 1 else {
            throw Problem.message("模型未返回唯一回复，未执行。")
        }

        let choice = choices[0]
        guard let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty else {
            throw Problem.message("模型回复未正常完成，未执行。")
        }
        guard let message = choice["message"] as? [String: Any],
              message["role"] as? String == "assistant" else {
            throw Problem.message("模型返回消息格式无效，未执行。")
        }

        if let refusal = message["refusal"], !(refusal is NSNull) {
            if let text = refusal as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Problem.message("模型拒绝处理本次请求，未执行。")
            }
            if !(refusal is String) {
                throw Problem.message("模型返回消息格式无效，未执行。")
            }
        }

        if let legacyCall = message["function_call"], !(legacyCall is NSNull) {
            throw Problem.message("模型返回了不受支持的旧版函数调用，未执行。")
        }

        let rawToolCalls = try extractToolCalls(from: message)
        let contentReply = try extractOptionalReply(from: message)

        if let toolCalls = rawToolCalls {
            guard allowTools else {
                throw Problem.message("纯对话模式不允许调用工具，未执行。")
            }
            // OpenAI returns "tool_calls"; Ollama's OpenAI-compatible endpoint may report "stop".
            guard finishReason == "tool_calls" || finishReason == "stop" else {
                throw Problem.message("模型工具调用未正常完成，未执行。")
            }
            guard (1...maxQueryTargets).contains(toolCalls.count) else {
                throw Problem.message("一次最多处理 \(maxQueryTargets) 项操作，请分次说明。")
            }
            if toolCalls.count == 1 {
                let (steps, fallbackReply) = try parseToolCall(toolCalls[0], allowedFixtures: fixtures)
                let reply = contentReply ?? fallbackReply
                return Plan(reply: reply, steps: steps)
            }
            // Multiple tool_calls in one turn are only allowed when all calls are `home_control`
            // (e.g. batch lighting write -> routed through unified high-risk confirmation).
            var steps = [ToolCall]()
            steps.reserveCapacity(toolCalls.count)
            for call in toolCalls {
                let name = (call["function"] as? [String: Any])?["name"] as? String
                guard name == homeControlToolName else {
                    throw Problem.message("请把多项不同的操作分开说。")
                }
                let (parsed, _) = try parseToolCall(call, allowedFixtures: fixtures)
                steps.append(contentsOf: parsed)
            }
            let reply = contentReply ?? defaultHomeControlReply(for: steps)
            return Plan(reply: reply, steps: steps)
        }

        // Plain assistant text path: never parse natural language into actions.
        guard finishReason == "stop" else {
            throw Problem.message("模型回复被截断或未正常完成，未执行。")
        }
        guard let reply = contentReply else {
            throw Problem.message("模型未返回有效中文内容，未执行。")
        }
        return Plan(reply: reply, steps: [])
    }

    private static func extractToolCalls(from message: [String: Any]) throws -> [[String: Any]]? {
        guard let value = message["tool_calls"], !(value is NSNull) else {
            return nil
        }
        guard let rawArray = value as? [Any] else {
            throw Problem.message("模型返回的工具调用格式无效，未执行。")
        }
        if rawArray.isEmpty {
            return nil
        }
        var calls: [[String: Any]] = []
        calls.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard let dict = item as? [String: Any] else {
                throw Problem.message("模型返回的工具调用格式无效，未执行。")
            }
            calls.append(dict)
        }
        return calls
    }

    private static func extractOptionalReply(from message: [String: Any]) throws -> String? {
        guard let value = message["content"], !(value is NSNull) else {
            return nil
        }
        guard let text = value as? String else {
            throw Problem.message("模型返回的文本格式无效，未执行。")
        }
        return try normalizeReply(text)
    }

    private static func parseToolCall(_ call: [String: Any], allowedFixtures: [String]?) throws -> ([ToolCall], String) {
        guard call["type"] as? String == "function",
              let function = call["function"] as? [String: Any],
              let name = function["name"] as? String else {
            throw Problem.message("模型返回的工具调用格式无效，未执行。")
        }
        guard let argumentsText = function["arguments"] as? String else {
            throw Problem.message("模型工具参数格式无效，未执行。")
        }
        switch name {
        case statusToolName:
            guard let allowedFixtures else {
                throw Problem.message("当前还没有绑定可查询的家庭设备。")
            }
            let names = try parseStatusArguments(argumentsText, allowedFixtures: allowedFixtures)
            return (names.map { ToolCall(.homeStatus, text: $0) }, defaultStatusReply(for: names))
        case homeControlToolName:
            let step = try parseHomeControlArguments(argumentsText, allowedFixtures: allowedFixtures ?? [])
            return ([step], defaultHomeControlReply(for: [step]))
        case mediaToolName:
            let step = try parseMediaArguments(argumentsText)
            return ([step], defaultMediaReply(for: step))
        default:
            throw Problem.message("这个操作暂时不支持。")
        }
    }

    private static func parseStatusArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> [String] {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys) == ["names"],
              let decoded = try? JSONDecoder().decode(StatusArguments.self, from: argumentsData) else {
            throw Problem.message("查询参数不完整，未执行。")
        }
        let names = decoded.names
        guard (1...maxQueryTargets).contains(names.count) else {
            throw Problem.message("一次最多查询 \(maxQueryTargets) 台设备。")
        }
        guard Set(names).count == names.count else {
            throw Problem.message("重复指定了同一台设备，未执行。")
        }
        let allowed = Set(allowedFixtures)
        for name in names where !allowed.contains(name) {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem.message("还没绑定\(label.isEmpty ? "这台设备" : label)，暂时没法查询它。")
        }
        return names
    }

    private static func parseHomeControlArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              rawObject["target"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "target", "brightness"]),
              let decoded = try? JSONDecoder().decode(HomeControlArguments.self, from: argumentsData) else {
            throw Problem.message("家居控制参数不完整，未执行。")
        }

        // Strict code-level whitelist check before constructing any write ToolCall.
        let target = decoded.target
        guard allowedFixtures.contains(target) else {
            let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem.message("还没绑定\(clean.isEmpty ? "这台设备" : clean)，暂时没法控制它。")
        }

        let step: ToolCall
        switch decoded.action {
        case "turn_on":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("开灯参数有误，未执行。")
            }
            step = ToolCall(.homeOn, text: target)
        case "turn_off":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("关灯参数有误，未执行。")
            }
            step = ToolCall(.homeOff, text: target)
        case "set_brightness":
            guard let level = decoded.brightness, (0...100).contains(level) else {
                throw Problem.message("亮度需要在 0 到 100 之间。")
            }
            step = level == 0 ? ToolCall(.homeOff, text: target) : ToolCall(.homeBrightness, value: level, text: target)
        case "dim":
            let level = decoded.brightness ?? 30
            guard (1...100).contains(level) else {
                throw Problem.message("亮度需要在 1 到 100 之间。")
            }
            step = ToolCall(.homeBrightness, value: level, text: target)
        case "brighten":
            let level = decoded.brightness ?? 80
            guard (1...100).contains(level) else {
                throw Problem.message("亮度需要在 1 到 100 之间。")
            }
            step = ToolCall(.homeBrightness, value: level, text: target)
        case "activate_scene":
            guard (decoded.brightness ?? 0) == 0 else {
                throw Problem.message("场景参数有误，未执行。")
            }
            step = ToolCall(.homeScene, text: target)
        default:
            throw Problem.message("暂不支持这个家居动作。")
        }

        guard step.valid, allowedHomeTools.contains(step.action) else {
            throw Problem.message("家居控制参数无效，未执行。")
        }
        return step
    }

    private static func parseMediaArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "value"]),
              let decoded = try? JSONDecoder().decode(MediaArguments.self, from: argumentsData) else {
            throw Problem.message("媒体控制参数无效，未执行。")
        }

        let step: ToolCall
        switch decoded.action {
        case "pause":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.pause)
        case "play":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.play)
        case "next":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.nextTrack)
        case "previous":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.previousTrack)
        case "mute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.muteSystem)
        case "unmute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("媒体控制参数无效，未执行。")
            }
            step = ToolCall(.unmuteSystem)
        case "seek":
            guard let seconds = decoded.value, (-3600...3600).contains(seconds), seconds != 0 else {
                throw Problem.message("快进或后退秒数无效，未执行。")
            }
            step = ToolCall(.seek, value: seconds)
        case "set_volume":
            guard let level = decoded.value, (0...100).contains(level) else {
                throw Problem.message("音量需要在 0 到 100 之间。")
            }
            step = ToolCall(.systemVolume, value: level)
        case "adjust_volume":
            guard let delta = decoded.value, (-100...100).contains(delta), delta != 0 else {
                throw Problem.message("音量调整幅度无效，未执行。")
            }
            step = ToolCall(.adjustSystemVolume, value: delta)
        default:
            throw Problem.message("暂不支持这个媒体动作。")
        }
        guard step.valid, allowedMediaTools.contains(step.action) else {
            throw Problem.message("媒体控制参数无效，未执行。")
        }
        return step
    }

    private static func normalizedFixtures(_ fixtures: [String]?) throws -> [String]? {
        guard let fixtures, !fixtures.isEmpty else { return nil }
        var seen = Set<String>()
        var result = [String]()
        result.reserveCapacity(fixtures.count)
        for item in fixtures {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == item, item.count <= 200,
                  !item.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Problem.message("已绑定设备列表无效，未发起请求。")
            }
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        result.sort()
        return result.isEmpty ? nil : result
    }

    private static func normalizeReply(_ raw: String) throws -> String? {
        guard !containsIllegalControlCharacter(raw) else {
            throw Problem.message("模型回复包含非法控制字符，未执行。")
        }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxReplyLength {
            return collapsed
        }
        return String(collapsed.prefix(maxReplyLength - 1)) + "…"
    }

    private static func containsIllegalControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            guard CharacterSet.controlCharacters.contains(scalar) else { return false }
            return scalar != "\n" && scalar != "\r" && scalar != "\t"
        }
    }

    private static func defaultStatusReply(for names: [String]) -> String {
        let candidate: String
        if names.count == 1 {
            candidate = "我查一下「\(names[0])」的状态。"
        } else {
            let joined = names.map { "「\($0)」" }.joined(separator: "、")
            candidate = "我查一下\(joined)的状态。"
        }
        if candidate.count <= maxReplyLength {
            return candidate
        }
        return names.count == 1 ? "我查一下这台设备的状态。" : "我查一下这 \(names.count) 台设备的状态。"
    }

    private static func defaultHomeControlReply(for steps: [ToolCall]) -> String {
        guard let first = steps.first else { return "好的。" }
        if steps.count == 1 {
            switch first.action {
            case .homeOn: return "好的，我来打开\(first.text)。"
            case .homeOff: return "好的，我来关闭\(first.text)。"
            case .homeBrightness: return "好的，把\(first.text)亮度调到 \(first.value)%。"
            case .homeScene: return "好的，我来切换「\(first.text)」。"
            default: return "好的。"
            }
        }
        return "好的，我来处理这 \(steps.count) 台设备。"
    }

    private static func defaultMediaReply(for step: ToolCall) -> String {
        switch step.action {
        case .pause: return "好的，我帮你暂停播放。"
        case .play: return "好的，我帮你继续播放。"
        case .nextTrack: return "好的，切到下一首。"
        case .previousTrack: return "好的，切到上一首。"
        case .seek:
            return step.value > 0 ? "好的，快进 \(step.value) 秒。" : "好的，后退 \(abs(step.value)) 秒。"
        case .systemVolume: return "好的，把音量调到 \(step.value)%。"
        case .adjustSystemVolume:
            return step.value > 0 ? "好的，把音量调高 \(step.value)%。" : "好的，把音量调低 \(abs(step.value))%。"
        case .muteSystem: return "好的，已设为静音。"
        case .unmuteSystem: return "好的，已取消静音。"
        default: return "好的。"
        }
    }
}
