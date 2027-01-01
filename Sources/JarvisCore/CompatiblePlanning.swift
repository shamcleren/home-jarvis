import Foundation

public protocol TextPlanner: Sendable {
    func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]?) async throws -> Plan
}

extension CloudBrain: TextPlanner {}

extension CompatibleBrain: TextPlanner {
    /// The read-only home query tool exposed when explicit home fixtures are supplied.
    public static let statusToolName = "home_status"
    /// The restricted low-risk local media/volume tool exposed during compatible planning.
    public static let mediaToolName = "media_control"

    /// Low-risk media playback and system-audio tools permitted in compatible mode.
    public static let allowedMediaTools: Set<Tool> = [
        .play, .pause, .seek, .nextTrack, .previousTrack,
        .systemVolume, .adjustSystemVolume, .muteSystem, .unmuteSystem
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
            throw Problem.message("兼容服务测试返回了非预期动作，未通过")
        }
        let elapsed = start.duration(to: .now).components
        let ms = max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let preview = result.reply.count > 40 ? String(result.reply.prefix(40)) + "…" : result.reply
        return "对话测试通过 · \(model) · \(ms) ms · \(preview)"
    }

    /// Checks whether a single step satisfies the compatible-mode hard safety boundary.
    public static func isValidCompatibleStep(_ step: ToolCall) -> Bool {
        step.valid && (step.action == .homeStatus || allowedMediaTools.contains(step.action))
    }

    /// Enforces the compatible-mode hard safety boundary on a parsed plan:
    /// empty, all `.homeStatus` (unique, <= 6), or all low-risk media/volume actions —
    /// never home writes, never desktop actions, and never mixing home queries with media actions.
    public static func validateCompatiblePlan(_ plan: Plan) throws -> Plan {
        guard !plan.steps.isEmpty else { return plan }
        guard plan.steps.count <= maxQueryTargets else {
            throw Problem.message("兼容模型返回的操作数量超出限制，未执行")
        }
        for step in plan.steps {
            guard step.valid else {
                throw Problem.message("兼容模型动作参数无效，未执行")
            }
            if step.action.desktop {
                throw Problem.message("兼容模式禁止执行桌面控制，已拒绝")
            }
            if step.action.household && step.action != .homeStatus {
                throw Problem.message("兼容模式禁止执行家居写操作，已拒绝")
            }
            guard step.action == .homeStatus || allowedMediaTools.contains(step.action) else {
                throw Problem.message("兼容模型返回了未授权的动作，已拒绝")
            }
        }
        let hasHomeStatus = plan.steps.contains { $0.action == .homeStatus }
        let hasMedia = plan.steps.contains { allowedMediaTools.contains($0.action) }
        guard !(hasHomeStatus && hasMedia) else {
            throw Problem.message("兼容模式不允许将家居查询与媒体控制混合在同一轮调用中，未执行")
        }
        if hasHomeStatus {
            let names = plan.steps.map(\.text)
            guard Set(names).count == names.count else {
                throw Problem.message("兼容模型重复指定了同一设备，未执行")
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
            throw Problem.message("兼容模型仅支持中文对话、只读查询和低风险媒体控制，不支持快捷指令入口")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !Self.containsIllegalControlCharacter(trimmedText) else {
            throw Problem.message("输入内容无效，未发送给兼容模型")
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
            throw Problem.message("兼容服务请求失败，未获得模型回复")
        }

        try Task.checkCancellation()
        let plan = try Self.parseResponse(data, fixtures: allowedFixtures, allowTools: allowTools)
        let validated = try Self.validateCompatiblePlan(plan)
        return try validated.checked(mediaOnly: mediaOnly, desktop: false)
    }

    // MARK: - Request Construction

    private func buildRequestBody(text: String, context: [String], fixtures: [String]?, allowTools: Bool) throws -> Data {
        let systemPrompt: String
        if !allowTools {
            systemPrompt = """
            你是中文家庭助手，当前仅用于连接测试与普通中文对话，没有可用工具，不能控制设备、媒体或电脑。
            请直接用简短、清晰、单行的中文自然回答，不要声称已执行任何操作。
            """
        } else if let fixtures {
            let list = fixtures.map { "「\($0)」" }.joined(separator: "、")
            systemPrompt = """
            你是中文家庭助手，仅支持中文对话、只读查询已列家居设备状态（\(Self.statusToolName)）和低风险本地媒体/音量控制（\(Self.mediaToolName)）；严禁修改任何家居设备或控制电脑桌面。
            需要调用工具时，必须通过标准 tool_calls 工具调用接口发起，绝对不要在纯文本回复中输出工具名、参数或伪代码。
            仅在用户明确查询设备当前状态（如开着吗、亮着吗、关着吗、是否在线）时调用 \(Self.statusToolName)，仅限以下设备，最多 \(Self.maxQueryTargets) 项且不可重复：\(list)。
            用户要求控制家居设备（如打开、关闭、调暗、调亮）或切换场景时，禁止调用 \(Self.statusToolName) 或任何其他工具，只回复「兼容模式仅支持只读状态查询。」
            若用户否定触碰家居设备但同时要求控制媒体（例如不关灯但暂停电影或调音量），请忽略被否定的家居部分，只通过 tool_calls 调用 \(Self.mediaToolName) 执行媒体指令。
            若用户要求控制电脑、纯否定、取消（如算了/别动）、转述或提到列表外设备，不要调用任何工具，直接用简短中文回复或澄清。
            """
        } else {
            systemPrompt = """
            你是中文家庭助手，仅支持中文对话和低风险本地媒体/音量控制（\(Self.mediaToolName)）；没有家居设备查询、家居写操作或电脑桌面控制工具。
            需要调用工具时，必须通过标准 tool_calls 工具调用接口发起，绝对不要在纯文本回复中输出工具名、参数或伪代码。
            若用户否定触碰家居设备但同时要求控制媒体（例如不关灯但暂停电影或调音量），请忽略被否定的家居部分，只通过 tool_calls 调用 \(Self.mediaToolName) 执行媒体指令。
            若用户要求控制家居设备、运行场景、控制电脑、纯否定、取消（如算了/别动）或转述，不要调用任何工具，直接用简短中文回复或澄清。
            """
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
                        "description": "只读查询指定家庭设备的当前状态，不会修改任何设备。",
                        "parameters": statusParameters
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
                        "description": "媒体控制动作：pause=暂停播放/暂停电影，play=继续播放/播放，next=下一首/下一集，previous=上一首/上一集，seek=快进或后退（配合 value 秒数），set_volume=设置音量（0-100），adjust_volume=相对调高或调低音量，mute=静音，unmute=取消静音。"
                    ],
                    "value": [
                        "type": "integer",
                        "description": "seek 时必填（-3600 到 3600 的非零秒数，正数快进、负数后退）；set_volume 时必填（0 到 100）；adjust_volume 时必填（-100 到 100 的非零变化量）；其他动作省略或填 0。"
                    ]
                ]
            ]
            tools.append([
                "type": "function",
                "function": [
                    "name": Self.mediaToolName,
                    "description": "控制本机媒体播放与系统音量（暂停电影 pause、继续播放 play、切歌 next/previous、快进/后退 seek、音量 set_volume/adjust_volume、静音 mute/unmute）；不控制任何家居设备或桌面应用。",
                    "parameters": mediaParameters
                ]
            ])
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }

        do {
            return try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw Problem.message("无法构造兼容模型请求")
        }
    }

    // MARK: - Response Parsing & Validation

    private struct StatusArguments: Decodable {
        let names: [String]
    }

    private struct MediaArguments: Decodable {
        let action: String
        let value: Int?
    }

    private static func parseResponse(_ data: Data, fixtures: [String]?, allowTools: Bool) throws -> Plan {
        guard !data.isEmpty, data.count < maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.message("兼容模型返回内容无法识别，未执行")
        }

        if let errorValue = root["error"], !(errorValue is NSNull) {
            throw Problem.message("兼容服务返回错误，未获得有效回复")
        }

        guard let choices = root["choices"] as? [[String: Any]], choices.count == 1 else {
            throw Problem.message("兼容模型未返回唯一回复，未执行")
        }

        let choice = choices[0]
        guard let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty else {
            throw Problem.message("兼容模型回复未正常完成，未执行")
        }
        guard let message = choice["message"] as? [String: Any],
              message["role"] as? String == "assistant" else {
            throw Problem.message("兼容模型返回消息格式无效，未执行")
        }

        if let refusal = message["refusal"], !(refusal is NSNull) {
            if let text = refusal as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Problem.message("兼容模型拒绝处理本次请求，未执行")
            }
            if !(refusal is String) {
                throw Problem.message("兼容模型返回消息格式无效，未执行")
            }
        }

        if let legacyCall = message["function_call"], !(legacyCall is NSNull) {
            throw Problem.message("兼容模型返回了不受支持的旧版函数调用，未执行")
        }

        let rawToolCalls = try extractToolCalls(from: message)
        let contentReply = try extractOptionalReply(from: message)

        if let toolCalls = rawToolCalls {
            guard allowTools else {
                throw Problem.message("纯对话模式不允许调用工具，未执行")
            }
            // OpenAI returns "tool_calls"; Ollama's OpenAI-compatible endpoint may report "stop".
            guard finishReason == "tool_calls" || finishReason == "stop" else {
                throw Problem.message("兼容模型工具调用未正常完成，未执行")
            }
            guard toolCalls.count == 1 else {
                throw Problem.message("兼容模型一次仅允许发起一个受限工具调用，未执行")
            }
            let (steps, fallbackReply) = try parseToolCall(toolCalls[0], allowedFixtures: fixtures)
            let reply = contentReply ?? fallbackReply
            return Plan(reply: reply, steps: steps)
        }

        // Plain assistant text path: never parse natural language into actions.
        guard finishReason == "stop" else {
            throw Problem.message("兼容模型回复被截断或未正常完成，未执行")
        }
        guard let reply = contentReply else {
            throw Problem.message("兼容模型未返回有效中文内容，未执行")
        }
        return Plan(reply: reply, steps: [])
    }

    private static func extractToolCalls(from message: [String: Any]) throws -> [[String: Any]]? {
        guard let value = message["tool_calls"], !(value is NSNull) else {
            return nil
        }
        guard let rawArray = value as? [Any] else {
            throw Problem.message("兼容模型返回的工具调用格式无效，未执行")
        }
        if rawArray.isEmpty {
            return nil
        }
        var calls: [[String: Any]] = []
        calls.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard let dict = item as? [String: Any] else {
                throw Problem.message("兼容模型返回的工具调用格式无效，未执行")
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
            throw Problem.message("兼容模型返回的文本格式无效，未执行")
        }
        return try normalizeReply(text)
    }

    private static func parseToolCall(_ call: [String: Any], allowedFixtures: [String]?) throws -> ([ToolCall], String) {
        guard call["type"] as? String == "function",
              let function = call["function"] as? [String: Any],
              let name = function["name"] as? String else {
            throw Problem.message("兼容模型返回的工具调用格式无效，未执行")
        }
        guard let argumentsText = function["arguments"] as? String else {
            throw Problem.message("兼容模型工具参数格式无效，未执行")
        }
        switch name {
        case statusToolName:
            guard let allowedFixtures else {
                throw Problem.message("当前没有可查询的家庭设备，未执行")
            }
            let names = try parseStatusArguments(argumentsText, allowedFixtures: allowedFixtures)
            return (names.map { ToolCall(.homeStatus, text: $0) }, defaultStatusReply(for: names))
        case mediaToolName:
            let step = try parseMediaArguments(argumentsText)
            return ([step], defaultMediaReply(for: step))
        default:
            throw Problem.message("兼容模型尝试调用未授权工具，已拒绝")
        }
    }

    private static func parseStatusArguments(_ argumentsText: String, allowedFixtures: [String]) throws -> [String] {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              Set(rawObject.keys) == ["names"],
              let decoded = try? JSONDecoder().decode(StatusArguments.self, from: argumentsData) else {
            throw Problem.message("兼容模型查询参数无效，未执行")
        }
        let names = decoded.names
        guard (1...maxQueryTargets).contains(names.count) else {
            throw Problem.message("兼容模型查询设备数量超出限制，未执行")
        }
        guard Set(names).count == names.count else {
            throw Problem.message("兼容模型重复指定了同一设备，未执行")
        }
        let allowed = Set(allowedFixtures)
        guard names.allSatisfy({ allowed.contains($0) }) else {
            throw Problem.message("兼容模型请求的设备超出允许范围，已拒绝")
        }
        return names
    }

    private static func parseMediaArguments(_ argumentsText: String) throws -> ToolCall {
        let argumentsData = Data(argumentsText.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              rawObject["action"] is String,
              Set(rawObject.keys).isSubset(of: ["action", "value"]),
              let decoded = try? JSONDecoder().decode(MediaArguments.self, from: argumentsData) else {
            throw Problem.message("兼容模型媒体控制参数无效，未执行")
        }

        let step: ToolCall
        switch decoded.action {
        case "pause":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.pause)
        case "play":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.play)
        case "next":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.nextTrack)
        case "previous":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.previousTrack)
        case "mute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.muteSystem)
        case "unmute":
            guard (decoded.value ?? 0) == 0 else {
                throw Problem.message("兼容模型媒体控制参数无效，未执行")
            }
            step = ToolCall(.unmuteSystem)
        case "seek":
            guard let seconds = decoded.value, (-3600...3600).contains(seconds), seconds != 0 else {
                throw Problem.message("兼容模型快进/后退秒数无效，未执行")
            }
            step = ToolCall(.seek, value: seconds)
        case "set_volume":
            guard let level = decoded.value, (0...100).contains(level) else {
                throw Problem.message("兼容模型音量参数无效，未执行")
            }
            step = ToolCall(.systemVolume, value: level)
        case "adjust_volume":
            guard let delta = decoded.value, (-100...100).contains(delta), delta != 0 else {
                throw Problem.message("兼容模型音量调整参数无效，未执行")
            }
            step = ToolCall(.adjustSystemVolume, value: delta)
        default:
            throw Problem.message("兼容模型请求了未授权的媒体动作，已拒绝")
        }
        guard step.valid, allowedMediaTools.contains(step.action) else {
            throw Problem.message("兼容模型媒体控制参数无效，未执行")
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
                throw Problem.message("可查询设备列表无效，未发起请求")
            }
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func normalizeReply(_ raw: String) throws -> String? {
        guard !containsIllegalControlCharacter(raw) else {
            throw Problem.message("兼容模型回复包含非法控制字符，未执行")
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
