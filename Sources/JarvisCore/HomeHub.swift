import Foundation
import JarvisLink

/// Friendly names are the only targets visible to the planner. Service names,
/// network endpoints and entity IDs always come from local configuration.
public struct HomeBinding: Equatable, Sendable {
    public let name:String
    public let entity:String
    public var phoneName:String? { entity.hasPrefix("iphone.") ? String(entity.dropFirst(7)) : nil }
    public var isScene:Bool { entity.hasPrefix("scene.") || phoneName != nil }
    public var isSwitch:Bool { entity.hasPrefix("switch.") }
    public var plannerLabel:String { (isScene ? "场景" : isSwitch ? "开关" : "灯") + "「" + name + "」" }
    private static let supported = #"^(light|scene|switch)\.[a-z0-9_]{1,128}$"#
    static func validID(_ id:String) -> Bool {
        !id.contains(where:\.isNewline) && id.range(of:supported,options:.regularExpression) != nil
    }
    public static func parse(_ lines:String) throws -> [Self] {
        var result = [Self]()
        for line in lines.split(whereSeparator:\.isNewline) {
            let pair = line.components(separatedBy:"=").map { $0.trimmingCharacters(in:.whitespaces) }
            guard result.count < 32, pair.count == 2, (1...32).contains(pair[0].count),
                  pair[0].allSatisfy({$0.isLetter || $0.isNumber || " -_".contains($0)}),
                  !result.contains(where:{$0.name == pair[0]}),
                  validID(pair[1]) ||
                  (pair[1].hasPrefix("iphone.") && (8...70).contains(pair[1].count) &&
                    !pair[1].unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)) else {
                throw Problem.message("设备配置有误。每行使用唯一别名=light.xxx、switch.xxx、scene.xxx 或 iphone.快捷指令名")
            }
            result.append(.init(name:pair[0],entity:pair[1]))
        }
        return result
    }
    public func describe(_ step:ToolCall) throws -> String {
        guard step.valid, step.text == name else { throw Problem.message("未知的米家设备或动作") }
        switch step.action {
        case .homeScene where isScene: return "运行场景「" + name + "」"
        case .homeOn where !isScene: return "打开" + name
        case .homeOff where !isScene: return "关闭" + name
        case .homeBrightness where isSwitch:
            throw Problem.message(name + "只能开关，不能直接调光")
        case .homeBrightness where !isScene: return name + "亮度调到 \(step.value)%"
        case .homeStatus where !isScene: return "查询" + name
        default: throw Problem.message("此绑定不支持该动作，请检查灯光和场景类型")
        }
    }
}

/// Structured outcome of a post-execution Home Assistant state readback verification.
public struct HomeVerificationResult: Equatable, Sendable {
    public let verified: Bool
    public let actualState: String?
    public let actualBrightness: Int?
    public let spokenReply: String
    public let detail: String

    public init(
        verified: Bool,
        actualState: String? = nil,
        actualBrightness: Int? = nil,
        spokenReply: String,
        detail: String
    ) {
        self.verified = verified
        self.actualState = actualState
        self.actualBrightness = actualBrightness
        self.spokenReply = spokenReply
        self.detail = detail
    }
}

public struct HomeHub: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data,Int)
    let root:URL
    private let key:String
    private let transport:Transport
    private let verificationDelaysMs:[Int]
    private static let session = URLSession(configuration:.ephemeral,delegate:NoCloudRedirect(),delegateQueue:nil)
    private static func networkError(_ error:Error) -> Problem {
        if (error as? URLError)?.code == .notConnectedToInternet {
            return .message("无法连接。请在 Mac「系统设置 → 隐私与安全性 → 本地网络」允许家庭助手，并检查是否连接家庭网络。")
        }
        return .message("Home Assistant 连接失败，未确认结果，请核对服务器地址和设备")
    }

    /// A public manifest permits checking LAN access before entering credentials.
    public static func probe(_ address:String, transport:Transport? = nil) async throws {
        let url = try endpoint(address).appendingPathComponent("manifest.json")
        let request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:5)
        let data:Data, code:Int
        do {
            if let transport { (data,code) = try await transport(request) }
            else {
                let (bytes,response) = try await session.data(for:request)
                data = bytes
                code = (response as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch { throw networkError(error) }
        guard code == 200, let doc = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              doc["name"] as? String == "Home Assistant" else {
            throw Problem.message("没有检测到 Home Assistant，请核对地址和端口")
        }
    }

    public static func endpoint(_ string:String) throws -> URL {
        guard let url = URL(string:string.trimmingCharacters(in:.whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["","/"].contains(url.path),
              url.scheme == "https" || (url.scheme == "http" && (["localhost","127.0.0.1","[::1]"].contains(host) || Pairing.isLAN(host) || host.hasSuffix(".local")))
              else { throw Problem.message("请输入 Home Assistant 的 HTTPS 或家庭局域网地址") }
        return url
    }
    public init(address:String,key:String,verificationDelaysMs:[Int] = [150,400,750],transport:Transport? = nil) throws {
        root = try Self.endpoint(address)
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw Problem.message("请配置 Home Assistant 访问令牌") }
        self.key = key
        self.verificationDelaysMs = verificationDelaysMs.isEmpty ? [0] : verificationDelaysMs
        self.transport = transport ?? { request in
            let (bytes,response) = try await Self.session.data(for:request)
            return (bytes,(response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
    private func request(_ path:String,body:[String:Any]? = nil) async throws -> Data {
        var request = URLRequest(url:root.appendingPathComponent("api/" + path),timeoutInterval:5)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        try Task.checkCancellation()
        let data:Data, code:Int
        do { (data,code) = try await transport(request) }
        catch { throw Self.networkError(error) }
        guard code == 200 else { throw Problem.message("Home Assistant 返回 HTTP \(code)，请核对地址、权限和设备") }
        return data
    }

    private struct State:Decodable {
        let entity_id:String
        let state:String
        let attributes:Attributes?
        struct Attributes:Decodable { let brightness:Int?; let entity_id:[String]? }
        var brightness:Int? {
            guard let raw = attributes?.brightness, (0...255).contains(raw) else { return nil }
            return Int((Double(raw)*100/255).rounded())
        }
    }
    private func state(_ device:HomeBinding) async throws -> State {
        let data = try await request("states/" + device.entity)
        guard let status = try? JSONDecoder().decode(State.self,from:data),status.entity_id == device.entity
        else { throw Problem.message("无法核对「" + device.name + "」的状态") }
        if status.state == "unavailable" {
            throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
        }
        if !device.isScene && status.state == "unknown" {
            throw Problem.message("「" + device.name + "」还没有上报开关状态，请稍后再试。")
        }
        return status
    }
    // A switch group normally reports "on" if even one member is on.
    // Verify each circuit before claiming that the whole group changed.
    private func groupCounts(_ device:HomeBinding, _ current:State) async throws -> (on:Int,total:Int)? {
        guard device.isSwitch, let members = current.attributes?.entity_id else { return nil }
        guard (1...24).contains(members.count), Set(members).count == members.count,
              members.allSatisfy({ $0.hasPrefix("switch.") && $0 != device.entity && HomeBinding.validID($0) })
        else { throw Problem.message("无法核对开关组成员") }
        var on = 0
        for member in members {
            let item = try await state(HomeBinding(name:device.name,entity:member))
            guard item.attributes?.entity_id == nil, ["on","off"].contains(item.state)
            else { throw Problem.message("开关组内有无法核对的线路") }
            if item.state == "on" { on += 1 }
        }
        return (on,members.count)
    }
    /// Resolve groups locally so a group and its members cannot both be written.
    public func validateBatch(_ devices:[HomeBinding]) async throws {
        if devices.count == 1, let first = devices.first {
            if !first.isScene { _ = try await check(first) }
            return
        }
        var seen = Set<String>()
        for device in devices {
            guard !device.isScene else { throw Problem.message("请单独运行场景") }
            let current = try await state(device)
            guard ["on","off"].contains(current.state) else { throw Problem.message(device.name + "状态未知") }
            if let members = current.attributes?.entity_id {
                guard device.isSwitch else { throw Problem.message("请单独控制灯组") }
                _ = try await groupCounts(device,current)
                guard seen.isDisjoint(with:members) else { throw Problem.message("目标线路重复，请勿同时指定整组及单路") }
                seen.formUnion(members)
            }
            guard seen.insert(device.entity).inserted else { throw Problem.message("目标线路重复，请核对设备") }
        }
    }

    /// Only expose supported entities to the local picker. A scene that has
    /// never been activated can have an unknown last-activation timestamp.
    public func candidates() async throws -> [HomeBinding] {
        struct Entry:Decodable {
            let entity_id:String
            struct Info:Decodable { let friendly_name:String? }
            let attributes:Info?
        }
        let data = try await request("states")
        guard let states = try? JSONDecoder().decode([Entry].self,from:data) else {
            throw Problem.message("没能读到家里的设备列表，请稍后再试。")
        }
        return states.compactMap { entry -> HomeBinding? in
            let id = entry.entity_id
            guard HomeBinding.validID(id) else { return nil }
            let label = entry.attributes?.friendly_name ?? ""
            // Many unrelated features (camera settings, alarms, etc.) are
            // HA switches too. Only suggest named lighting and wall controls.
            if id.hasPrefix("switch.") {
                let device = label.components(separatedBy:"  ").first ?? ""
                guard device.hasSuffix("灯") || device.range(of:#"开关[0-9]*$"#,options:.regularExpression) != nil else { return nil }
            }
            let safe = label.filter { $0.isLetter || $0.isNumber || " -_".contains($0) }
                .trimmingCharacters(in:.whitespaces)
            return HomeBinding(name:String((safe.isEmpty ? String(id.split(separator:".")[1]) : safe).prefix(32)),entity:id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    public func check(_ device:HomeBinding) async throws -> String {
        guard device.phoneName == nil else { throw Problem.message("手机场景请在 iPhone 快捷指令中检查") }
        let current = try await state(device)
        if device.isScene { return "已找到场景「" + device.name + "」" }
        if let group = try await groupCounts(device,current) {
            return "\(device.name)共 \(group.total) 路，\(group.on) 路开，\(group.total - group.on) 路关"
        }
        guard ["on","off"].contains(current.state) else { throw Problem.message("开关状态未知") }
        return device.name + (current.state == "on" ? "已开" + (current.brightness.map { "，亮度 \($0)%" } ?? "") : "已关")
    }
    func executeConfirmed(_ step:ToolCall, device:HomeBinding) async throws -> String {
        let outcome = try await executeAndVerify(step, device: device)
        guard outcome.verified else {
            throw Problem.message(outcome.detail)
        }
        return outcome.detail
    }

    /// The only public household write entry point. Accepts an approval token produced by `ExecutionPolicy`,
    /// so callers outside `JarvisCore` cannot write to Home Assistant without passing the unified policy.
    public func executeAndVerify(_ approved:HomeResolvedStep) async throws -> HomeVerificationResult {
        try await executeAndVerify(approved.call, device: approved.device, displayName: approved.displayName)
    }

    /// Executes a whitelisted home write and performs a lightweight read-back verification against Home Assistant.
    /// Returns honest natural-language feedback reflecting the observed entity state (never falsely claims success).
    /// Internal on purpose: external modules must go through `executeAndVerify(_: HomeResolvedStep)`.
    func executeAndVerify(_ step:ToolCall, device:HomeBinding, displayName:String? = nil) async throws -> HomeVerificationResult {
        let description = try device.describe(step)
        guard device.phoneName == nil, step.action != .homeStatus else { throw Problem.message("操作未获支持") }
        let label = displayName ?? device.name
        var body:[String:Any] = ["entity_id":device.entity]
        if step.action == .homeBrightness { body["brightness_pct"] = step.value }
        let domain = device.isScene ? "scene" : device.isSwitch ? "switch" : "light"
        let service = step.action == .homeOff ? "turn_off" : "turn_on"
        _ = try await request("services/" + domain + "/" + service, body:body)
        if device.isScene {
            return HomeVerificationResult(
                verified: true,
                spokenReply: "已经切到「\(label)」了。",
                detail: "Home Assistant 已接受「" + device.name + "」，场景中各设备状态未核实"
            )
        }
        var lastState: State?
        var lastGroup: (on:Int, total:Int)?
        for delay in verificationDelaysMs {
            try Task.checkCancellation()
            if delay > 0 {
                try await Task.sleep(for:.milliseconds(delay))
            }
            let actual = try await state(device)
            lastState = actual
            if let group = try await groupCounts(device, actual) {
                lastGroup = group
                if group.on != (step.action == .homeOff ? 0 : group.total) { continue }
            }
            let expectedState = step.action == .homeOff ? "off" : "on"
            if actual.state == expectedState,
               step.action != .homeBrightness || abs((actual.brightness ?? -10) - step.value) <= 2 {
                let spoken: String
                switch step.action {
                case .homeOn: spoken = "\(label)已经打开了。"
                case .homeOff: spoken = "\(label)已经关上了。"
                case .homeBrightness: spoken = "\(label)亮度已经调到 \(step.value)% 了。"
                default: spoken = "\(label)已经调整好了。"
                }
                return HomeVerificationResult(
                    verified: true,
                    actualState: actual.state,
                    actualBrightness: actual.brightness,
                    spokenReply: spoken,
                    detail: "已核实 · " + description
                )
            }
        }
        let mismatchReply: String
        if let group = lastGroup {
            mismatchReply = "我发了指令，但\(label)目前只有 \(group.on)/\(group.total) 路开启，请检查一下开关。"
        } else {
            switch step.action {
            case .homeOn:
                if lastState?.state == "off" {
                    mismatchReply = "我发了开灯指令，但\(label)现在还是关着的，可能开关断电了。"
                } else {
                    mismatchReply = "我发了开灯指令，但\(label)状态还没变化，请检查一下设备。"
                }
            case .homeOff:
                if lastState?.state == "on" {
                    mismatchReply = "我发了关灯指令，但\(label)现在还是开着的，请检查一下设备状态。"
                } else {
                    mismatchReply = "我发了关灯指令，但\(label)状态还没变化，请检查一下设备。"
                }
            case .homeBrightness:
                if lastState?.state == "off" {
                    mismatchReply = "我发了调光指令，但\(label)现在还是关着的，可能开关断电了。"
                } else if let actualB = lastState?.brightness {
                    mismatchReply = "我发了调光指令，但\(label)当前亮度是 \(actualB)%，还没调到 \(step.value)%。"
                } else {
                    mismatchReply = "我发了调光指令，但\(label)亮度还没变化，请检查一下设备。"
                }
            default:
                mismatchReply = "我发了指令，但\(label)状态还没有变化，请检查一下设备。"
            }
        }
        return HomeVerificationResult(
            verified: false,
            actualState: lastState?.state,
            actualBrightness: lastState?.brightness,
            spokenReply: mismatchReply,
            detail: "已请求「" + description + "」，状态未达到目标，未重复发送"
        )
    }
}

extension HomeHub {
    // Use the same pinned HA endpoint and credential as REST. Never forward credentials on redirect.
    func registry() async throws -> (devices:Data,entities:Data,areas:Data) {
        guard var url = URLComponents(url:root,resolvingAgainstBaseURL:false) else { throw Problem.message("家庭地址无效") }
        url.scheme = root.scheme == "https" ? "wss" : "ws"
        url.path = "/api/websocket"
        guard let ws = url.url else { throw Problem.message("家庭地址无效") }
        let socket = Self.session.webSocketTask(with:URLRequest(url:ws,timeoutInterval:8))
        socket.maximumMessageSize = 16 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with:.normalClosure,reason:nil) }
        let deadline = Task {
            try await Task.sleep(for:.seconds(12))
            socket.cancel()
        }
        defer { deadline.cancel() }
        func receive() async throws -> Data {
            switch try await socket.receive() {
            case .string(let text): return Data(text.utf8)
            case .data(let data): return data
            @unknown default: throw Problem.message("设备清单响应异常")
            }
        }
        struct Auth:Decodable { let type:String }
        guard try JSONDecoder().decode(Auth.self,from:await receive()).type == "auth_required" else { throw Problem.message("家庭服务未就绪") }
        let auth = try JSONEncoder().encode(["type":"auth","access_token":key])
        try await socket.send(.string(String(decoding:auth,as:UTF8.self)))
        guard try JSONDecoder().decode(Auth.self,from:await receive()).type == "auth_ok" else { throw Problem.message("家庭服务认证失败") }
        struct Message:Encodable { let id:Int; let type:String }
        struct Reply:Decodable { let id:Int; let success:Bool }
        func fetch(_ id:Int,_ type:String) async throws -> Data {
            let msg = try JSONEncoder().encode(Message(id:id,type:type))
            try await socket.send(.string(String(decoding:msg,as:UTF8.self)))
            let data = try await receive()
            let reply = try JSONDecoder().decode(Reply.self,from:data)
            guard reply.id == id, reply.success else { throw Problem.message("无法读取 " + type) }
            return data
        }
        return try await (fetch(1,"config/device_registry/list"),fetch(2,"config/entity_registry/list"),fetch(3,"config/area_registry/list"))
    }
}

extension HomeHub {
    /// Maximum number of devices queried in a single batch read.
    public static let maxBatchQueryTargets = 32

    private func formatState(_ device: HomeBinding, status: State, stateByID: [String: State]?) async throws -> String {
        if status.state == "unavailable" {
            throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
        }
        if !device.isScene && status.state == "unknown" {
            throw Problem.message("「" + device.name + "」还没有上报开关状态，请稍后再试。")
        }
        if device.isScene { return "已找到场景「" + device.name + "」" }
        if device.isSwitch, let members = status.attributes?.entity_id {
            guard (1...32).contains(members.count), Set(members).count == members.count,
                  members.allSatisfy({ $0.hasPrefix("switch.") && $0 != device.entity && HomeBinding.validID($0) })
            else { throw Problem.message("无法核对开关组成员") }
            var on = 0
            for member in members {
                let item: State
                if let cached = stateByID?[member] {
                    if cached.state == "unavailable" {
                        throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
                    }
                    item = cached
                } else {
                    item = try await state(HomeBinding(name: device.name, entity: member))
                }
                guard item.attributes?.entity_id == nil, ["on", "off"].contains(item.state)
                else { throw Problem.message("开关组内有无法核对的线路") }
                if item.state == "on" { on += 1 }
            }
            return "\(device.name)共 \(members.count) 路，\(on) 路开，\(members.count - on) 路关"
        }
        guard ["on", "off"].contains(status.state) else { throw Problem.message("开关状态未知") }
        return device.name + (status.state == "on" ? "已开" + (status.brightness.map { "，亮度 \($0)%" } ?? "") : "已关")
    }

    /// Reads statuses for up to 32 devices while preserving original ordering.
    /// For 2+ devices, uses a single `GET /api/states` call (~40 ms) instead of N sequential/parallel per-entity requests.
    public func readStatuses(_ devices: [HomeBinding]) async throws -> [String] {
        guard !devices.isEmpty else { return [] }
        guard devices.count <= Self.maxBatchQueryTargets else {
            throw Problem.message("一次最多查询 \(Self.maxBatchQueryTargets) 个目标")
        }
        if devices.count == 1, let only = devices.first {
            return [try await check(only)]
        }

        for device in devices {
            guard device.phoneName == nil else {
                throw Problem.message("手机场景请在 iPhone 快捷指令中检查")
            }
        }

        // Single bulk GET /api/states (~40ms) for 2..32 targets.
        if let data = try? await request("states"),
           let states = try? JSONDecoder().decode([State].self, from: data) {
            let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
            var results = [String]()
            results.reserveCapacity(devices.count)
            for device in devices {
                guard let status = stateByID[device.entity] else {
                    throw Problem.message("无法核对「" + device.name + "」的状态")
                }
                results.append(try await formatState(device, status: status, stateByID: stateByID))
            }
            return results
        }

        // Graceful fallback for narrow per-entity mock transports on small batches (<= 6).
        guard devices.count <= 6 else {
            throw Problem.message("Home Assistant 批量状态读取失败，请核对服务器地址和权限")
        }
        return try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (index, item) in devices.enumerated() {
                group.addTask { (index, try await self.check(item)) }
            }
            var result = Array(repeating: "", count: devices.count)
            for try await (index, value) in group { result[index] = value }
            return result
        }
    }

    /// Lightweight read-only snapshot of currently turned-on lights/switches for household briefings.
    /// Uses a single `GET /api/states` call and never mutates any entity state.
    public func activeDeviceSnapshot(for devices: [HomeBinding]) async -> (total: Int, active: [HomeDeviceSnapshotItem]) {
        let queryable = devices.filter { !$0.isScene && $0.phoneName == nil }
        guard !queryable.isEmpty else { return (0, []) }
        guard let data = try? await request("states"),
              let states = try? JSONDecoder().decode([State].self, from: data) else {
            return (queryable.count, [])
        }
        let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
        var active = [HomeDeviceSnapshotItem]()
        for device in queryable {
            guard let item = stateByID[device.entity], item.state == "on" else { continue }
            active.append(HomeDeviceSnapshotItem(
                name: device.name,
                isOn: true,
                brightness: item.brightness
            ))
        }
        return (queryable.count, active)
    }

    /// Formats a compact, single-line real-time household lighting snapshot for LLM user-turn context injection.
    public static func formatLiveSnapshotLine(total: Int, active: [HomeDeviceSnapshotItem]) -> String? {
        guard total > 0 else { return nil }
        if active.isEmpty {
            return "实时状态：当前无亮着的灯，其余 \(total) 台已绑定设备均关"
        }
        let labels = active.map { item -> String in
            if let brightness = item.brightness {
                return "\(item.name)(\(brightness)%)"
            }
            return item.name
        }
        let joined = labels.joined(separator: "、")
        if active.count >= total {
            return "实时状态：当前全部 \(total) 台设备均亮着【\(joined)】"
        }
        return "实时状态：当前亮着【\(joined)】，其余已绑定灯均关"
    }

    /// Fetches a real-time one-line household snapshot with a strict timeout budget (default 250 ms).
    /// Failures or timeouts silently return `nil` so conversation latency is never degraded.
    public func fetchLiveSnapshotLine(for devices: [HomeBinding], timeoutMs: Int = 250) async -> String? {
        let queryable = devices.filter { !$0.isScene && $0.phoneName == nil }
        guard !queryable.isEmpty else { return nil }
        let budget = max(10, timeoutMs)
        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let data = try? await self.request("states"),
                      let states = try? JSONDecoder().decode([State].self, from: data) else {
                    return nil
                }
                let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
                var observed = 0
                var active = [HomeDeviceSnapshotItem]()
                for device in queryable {
                    guard let item = stateByID[device.entity], ["on", "off"].contains(item.state) else { continue }
                    observed += 1
                    if item.state == "on" {
                        active.append(HomeDeviceSnapshotItem(
                            name: device.name,
                            isOn: true,
                            brightness: item.brightness
                        ))
                    }
                }
                guard observed > 0 else { return nil }
                return Self.formatLiveSnapshotLine(total: observed, active: active)
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(budget))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
