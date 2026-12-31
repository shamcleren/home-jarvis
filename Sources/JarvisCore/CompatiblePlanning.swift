import Foundation

public protocol TextPlanner: Sendable {
    func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]?) async throws -> Plan
}

extension CloudBrain: TextPlanner {}

extension CompatibleBrain: TextPlanner {
    /// The only read-only tool exposed when explicit home fixtures are supplied.
    public static let statusToolName = "home_status"

    private static let maxResponseBytes = 262_144
    private static let maxReplyLength = 180
    private static let maxQueryTargets = 6
    private static let probePrompt = "连接测试：请用简短中文回复“已就绪”，不要执行任何操作。"

    public func plan(_ text: String, context: [String], state: String, mediaOnly: Bool, fixtures: [String]? = nil) async throws -> Plan {
        try Task.checkCancellation()
        guard !mediaOnly else {
            throw Problem.message("兼容模型仅支持中文对话和只读查询，不支持快捷指令媒体控制")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !Self.containsIllegalControlCharacter(trimmedText) else {
            throw Problem.message("输入内容无效，未发送给兼容模型")
        }
        let allowedFixtures = try Self.normalizedFixtures(fixtures)
        let body = try buildRequestBody(text: trimmedText, context: context, fixtures: allowedFixtures)

        let data: Data
        do {
            data = try await postChat(body)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw Problem.message("兼容服务请求失败，未获得模型回复")
        }

        try Task.checkCancellation()
        let plan = try Self.parseResponse(data, fixtures: allowedFixtures)
        return try plan.checked(mediaOnly: mediaOnly, desktop: false)
    }

    /// Verify basic Chinese chat connectivity using a synthetic request with no real context or tools.
    public func probe() async throws -> String {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let result = try await plan(Self.probePrompt, context: [], state: "", mediaOnly: false, fixtures: nil)
        try Task.checkCancellation()
        guard result.steps.isEmpty else {
            throw Problem.message("兼容服务测试返回了非预期动作，未通过")
        }
        let elapsed = start.duration(to: .now).components
        let ms = max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let preview = result.reply.count > 40 ? String(result.reply.prefix(40)) + "…" : result.reply
        return "对话测试通过 · \(model) · \(ms) ms · \(preview)"
    }

    // MARK: - Request Construction

    private func buildRequestBody(text: String, context: [String], fixtures: [String]?) throws -> Data {
        let systemPrompt: String
        if let fixtures {
            let list = fixtures.map { "「\($0)」" }.joined(separator: "、")
            systemPrompt = """
            你是中文家庭助手，当前仅支持对话澄清和只读状态查询，禁止修改任何设备状态或执行控制操作。
            仅当用户明确询问设备当前开关或在线状态时，才可调用一次 \(Self.statusToolName) 工具，并传入参数 names（字符串数组，最多 \(Self.maxQueryTargets) 项，不可重复，必须严格从以下列表选择）：\(list)。
            如果用户要求开关灯、调光、运行场景、控制电脑或媒体，或者表达否定、取消、假设、歧义或目标不在列表中，请不要调用任何工具，直接用简短单行中文回答或澄清，不要声称已执行操作。
            """
        } else {
            systemPrompt = """
            你是中文家庭助手，当前仅用于普通中文对话与问答，没有任何可用工具，不能控制设备、媒体或电脑。
            请直接用简短、清晰、单行的中文自然回答；如果用户要求执行控制动作，请简短说明当前仅支持对话，不要假装已执行。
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

        if let fixtures {
            let parameters: [String: Any] = [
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
            let tool: [String: Any] = [
                "type": "function",
                "function": [
                    "name": Self.statusToolName,
                    "description": "只读查询指定家庭设备的当前状态，不会修改任何设备。",
                    "parameters": parameters
                ]
            ]
            payload["tools"] = [tool]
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

    private static func parseResponse(_ data: Data, fixtures: [String]?) throws -> Plan {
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
            guard let fixtures else {
                throw Problem.message("纯对话模式不允许调用工具，未执行")
            }
            // OpenAI returns "tool_calls"; Ollama's OpenAI-compatible endpoint may report "stop".
            guard finishReason == "tool_calls" || finishReason == "stop" else {
                throw Problem.message("兼容模型工具调用未正常完成，未执行")
            }
            guard toolCalls.count == 1 else {
                throw Problem.message("兼容模型一次仅允许发起一个只读查询，未执行")
            }
            let names = try parseStatusToolCall(toolCalls[0], allowedFixtures: fixtures)
            let steps = names.map { ToolCall(.homeStatus, text: $0) }
            let reply = contentReply ?? defaultStatusReply(for: names)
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

    private static func parseStatusToolCall(_ call: [String: Any], allowedFixtures: [String]) throws -> [String] {
        guard call["type"] as? String == "function",
              let function = call["function"] as? [String: Any],
              let name = function["name"] as? String else {
            throw Problem.message("兼容模型返回的工具调用格式无效，未执行")
        }
        guard name == statusToolName else {
            throw Problem.message("兼容模型尝试调用未授权工具，已拒绝")
        }
        guard let argumentsText = function["arguments"] as? String else {
            throw Problem.message("兼容模型查询参数格式无效，未执行")
        }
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
}
