import Foundation

/// Keep registry metadata local. Only approved types of control can become planner aliases.
public struct HomeCatalog: Sendable {
    struct Result<T:Decodable>: Decodable { let result:[T] }
    struct DeviceRow: Decodable {
        let id:String
        let name,name_by_user,area_id,model,disabled_by:String?
        let identifiers:[[String]]?
    }
    struct EntityRow: Decodable {
        let device_id,original_name,name,disabled_by:String?
        let entity_id,platform:String
    }
    struct StateRow: Decodable {
        let entity_id: String
        struct Attrs: Decodable { let friendly_name: String? }
        let attributes: Attrs?
    }
    struct AreaRow: Decodable { let area_id,name:String }
    public struct Device: Sendable, Identifiable {
        public let id,name,area,model:String
        public let entities:[String]
        public let controls:[HomeBinding]
    }
    public let devices:[Device]
    public var entityCount:Int { devices.reduce(0) { $0 + $1.entities.count } }

    init(devices:Data,entities:Data,areas:Data,states:Data? = nil) throws {
        let decoder = JSONDecoder()
        let rows = try decoder.decode(Result<DeviceRow>.self,from:devices).result
        let members = try decoder.decode(Result<EntityRow>.self,from:entities).result
        var friendlyByEntityID = [String: String]()
        if let states, let decodedStates = try? decoder.decode([StateRow].self, from: states) {
            for row in decodedStates {
                if let fn = row.attributes?.friendly_name?.trimmingCharacters(in: .whitespacesAndNewlines), !fn.isEmpty {
                    friendlyByEntityID[row.entity_id] = fn
                }
            }
        }
        // Support all real Home Assistant integration platforms (xiaomi_home, aqara, apple_tv, homekit_controller,
        // mqtt/Zigbee2MQTT, matter, yeelight, hue, zha, tuya, esphome, sonos, etc.), skipping only synthetic demo entries.
        let excludedPlatforms: Set<String> = ["demo"]
        let validMembers = members.filter { !excludedPlatforms.contains($0.platform.lowercased()) }
        let byID = Dictionary(grouping: validMembers, by: { $0.device_id })
        let rooms = try decoder.decode(Result<AreaRow>.self,from:areas).result
        let knownDeviceIDs = Set(rows.map(\.id))

        var builtDevices: [Device] = rows.compactMap { row -> Device? in
            let entries = byID[row.id] ?? []
            let hasNonDemoIdentifier = row.identifiers?.contains(where: { pair in
                guard let first = pair.first?.lowercased() else { return false }
                return !excludedPlatforms.contains(first)
            }) == true
            guard !entries.isEmpty || hasNonDemoIdentifier else { return nil }
            let rawDeviceName = (row.name_by_user ?? row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawDeviceName.isEmpty ? "未命名" : rawDeviceName
            let area = rooms.first(where:{$0.area_id == row.area_id})?.name ?? "未分区"
            let model = row.model ?? ""
            let controls = row.disabled_by == nil ? entries.compactMap {
                Self.control(
                    $0,
                    name: rawDeviceName,
                    model: model,
                    friendlyName: friendlyByEntityID[$0.entity_id]
                )
            } : []
            let labels = entries.map { item in
                let kind = String(item.entity_id.prefix(while:{$0 != "."}))
                let label = (item.name ?? item.original_name ?? friendlyByEntityID[item.entity_id] ?? "")
                    .trimmingCharacters(in:.whitespacesAndNewlines)
                return (label.isEmpty ? kind : label + " · " + kind) + (item.disabled_by == nil ? "" : "（未启用）")
            }
            return Device(id:row.id,name:name,area:area,model:model,entities:labels.sorted(),controls:controls)
        }

        // Also capture standalone `media_player.*` entities without a matching `device_registry` row
        // (e.g. certain AirPlay / Apple TV / DLNA / group media players whose `device_id` is nil).
        var coveredEntities = Set(builtDevices.flatMap { $0.controls.map(\.entity) })
        for item in validMembers where item.entity_id.hasPrefix("media_player.") && item.disabled_by == nil {
            let hasDevice = item.device_id.map { knownDeviceIDs.contains($0) } ?? false
            guard !hasDevice || !coveredEntities.contains(item.entity_id) else { continue }
            if let binding = Self.control(
                item,
                name: "",
                model: "",
                friendlyName: friendlyByEntityID[item.entity_id]
            ), coveredEntities.insert(binding.entity).inserted {
                builtDevices.append(Device(
                    id: "entity:\(item.entity_id)",
                    name: binding.name,
                    area: "未分区",
                    model: item.platform,
                    entities: ["\(binding.name) · media_player"],
                    controls: [binding]
                ))
            }
        }
        // Finally, include any active `media_player.*` present in `/api/states` that was absent from entity_registry.
        for (entityID, friendly) in friendlyByEntityID where entityID.hasPrefix("media_player.") {
            guard !coveredEntities.contains(entityID), HomeBinding.validID(entityID) else { continue }
            let clean = Self.sanitizeAlias(friendly)
            let resolvedAlias = clean.isEmpty ? Self.fallbackSlugAlias(for: entityID) : clean
            if let binding = try? HomeBinding.parse(resolvedAlias + "=" + entityID).first,
               coveredEntities.insert(binding.entity).inserted {
                builtDevices.append(Device(
                    id: "state:\(entityID)",
                    name: binding.name,
                    area: "未分区",
                    model: "media_player",
                    entities: ["\(binding.name) · media_player"],
                    controls: [binding]
                ))
            }
        }

        self.devices = builtDevices.sorted { ($0.area + $0.name).localizedStandardCompare($1.area + $1.name) == .orderedAscending }
    }

    private static func fallbackSlugAlias(for entityID: String) -> String {
        let slug = entityID.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init) ?? entityID
        let clean = sanitizeAlias(slug.replacingOccurrences(of: "_", with: " "))
        return clean.isEmpty ? "音箱" : clean
    }

    private static func sanitizeAlias(_ raw: String) -> String {
        let filtered = raw.filter { $0.isLetter || $0.isNumber || " -_.".contains($0) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(filtered.prefix(32))
    }

    private static func control(_ item:EntityRow,name:String,model:String,friendlyName:String? = nil) -> HomeBinding? {
        let id = item.entity_id
        guard item.disabled_by == nil, HomeBinding.validID(id) else { return nil }
        let isMediaPlayer = id.hasPrefix("media_player.")
        guard isMediaPlayer || !name.isEmpty else { return nil }
        let feature = (item.name ?? item.original_name ?? "").trimmingCharacters(in:.whitespaces)
        let origFeature = (item.original_name ?? "").trimmingCharacters(in: .whitespaces)
        let lowerModel = model.lowercased()
        let lowerFeature = feature.lowercased()
        let lowerID = id.lowercased()
        let isXiaomi = item.platform.lowercased() == "xiaomi_home"

        // Never expose camera status LEDs or camera internal switches as room controls.
        let isCameraOrIndicator = lowerModel.contains("camera")
            || lowerFeature.contains("指示灯")
            || lowerFeature.contains("indicator")
            || lowerFeature.contains("status led")

        let alias: String
        if id.hasPrefix("light.") {
            guard !isCameraOrIndicator else { return nil }
            if isXiaomi {
                guard ["Light","灯","灯光","照明"].contains(origFeature),
                      model.contains(".light.") || model.contains(".ceiling.") || model.contains(".lamp.") else { return nil }
                alias = name.hasSuffix("灯") ? name : name + "智能灯"
            } else {
                alias = name.hasSuffix("灯") ? name : name + "灯"
            }
        } else if id.hasPrefix("switch.") {
            guard !isCameraOrIndicator else { return nil }
            if origFeature == "开关 开关" {
                guard !isXiaomi || model.contains(".switch.") || model.contains(".ctrl_") else { return nil }
                alias = name
            } else if origFeature == "Left Switch Service 开关" || (origFeature.hasPrefix("左键-") && origFeature.hasSuffix(" 开关")) {
                guard !isXiaomi || model.contains(".switch.") || model.contains(".ctrl_") else { return nil }
                alias = name + "左键"
            } else if origFeature == "Right Switch Service 开关" || (origFeature.hasPrefix("右键-") && origFeature.hasSuffix(" 开关")) {
                guard !isXiaomi || model.contains(".switch.") || model.contains(".ctrl_") else { return nil }
                alias = name + "右键"
            } else if !isXiaomi {
                let isWallOrPowerSwitch = lowerModel.contains("switch") || lowerModel.contains("ctrl_")
                    || lowerModel.contains("relay") || lowerModel.contains("plug")
                    || name.contains("灯") || name.contains("开关") || name.contains("插座")
                guard isWallOrPowerSwitch else { return nil }
                alias = name
            } else {
                return nil
            }
        } else if id.hasPrefix("climate.") {
            let hasClimateWord = ["空调", "暖气", "地暖", "温控", "新风"].contains(where: name.contains)
            alias = hasClimateWord ? name : name + "空调"
        } else if id.hasPrefix("cover.") {
            let hasCoverWord = ["窗帘", "卷帘", "百叶", "遮阳", "幕布", "车库门"].contains(where: name.contains)
            alias = hasCoverWord ? name : name + "窗帘"
        } else if id.hasPrefix("fan.") {
            let hasFanWord = ["风扇", "电扇", "吊扇", "净化器", "新风"].contains(where: name.contains)
            alias = hasFanWord ? name : name + "风扇"
        } else if id.hasPrefix("sensor.") {
            let suffix: String?
            if lowerID.contains("temperature") || lowerFeature.contains("温度") || lowerFeature.contains("temperature") {
                suffix = name.contains("温度") ? "" : "温度"
            } else if lowerID.contains("humidity") || lowerFeature.contains("湿度") || lowerFeature.contains("humidity") {
                suffix = name.contains("湿度") ? "" : "湿度"
            } else if lowerID.contains("pm25") || lowerID.contains("pm2_5") || lowerFeature.contains("pm2.5") || lowerFeature.contains("pm25") {
                suffix = name.uppercased().contains("PM2.5") ? "" : "PM2.5"
            } else if lowerID.contains("co2") || lowerID.contains("carbon_dioxide") || lowerFeature.contains("co2") || lowerFeature.contains("二氧化碳") {
                suffix = name.uppercased().contains("CO2") ? "" : "CO2"
            } else if lowerID.contains("aqi") || lowerFeature.contains("空气质量") || lowerFeature.contains("aqi") {
                suffix = name.contains("空气质量") ? "" : "空气质量"
            } else if lowerID.contains("battery") || lowerFeature.contains("电量") || lowerFeature.contains("battery") {
                suffix = name.contains("电量") ? "" : "电量"
            } else {
                suffix = nil
            }
            guard let resolvedSuffix = suffix else { return nil }
            alias = name + resolvedSuffix
        } else if id.hasPrefix("media_player.") {
            // Preserve human-readable names for apple_tv / HomePod / AirPlay / Sonos / XiaoAi even when
            // `entity.name` is nil (common in HA `apple_tv` integration where the name lives on device_registry
            // or state `attributes.friendly_name`).
            let candidates: [String?] = [
                item.name,
                friendlyName,
                name.isEmpty || name == "未命名" ? nil : name,
                item.original_name
            ]
            let picked = candidates
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && $0 != "未命名" }
            alias = picked ?? fallbackSlugAlias(for: id)
        } else if id.hasPrefix("lock.") {
            alias = name.contains("锁") ? name : name + "门锁"
        } else if id.hasPrefix("alarm_control_panel.") {
            alias = name.contains("安防") || name.contains("报警") ? name : name + "安防"
        } else {
            return nil
        }

        let cleanAlias = sanitizeAlias(alias)
        guard !cleanAlias.isEmpty, !cleanAlias.contains("="), !cleanAlias.contains(where: \.isNewline) else { return nil }
        return try? HomeBinding.parse(cleanAlias + "=" + id).first
    }

    /// Never replace a manually named circuit or guess between duplicate names.
    public func merged(with manual:[HomeBinding]) -> [HomeBinding] {
        let used = Set(manual.map(\.entity))
        var names = Set(manual.map(\.name))
        let proposed = devices.flatMap(\.controls)
        let groups = Dictionary(grouping:proposed,by:\.name)
        var extras = [HomeBinding]()
        for item in proposed where !used.contains(item.entity) {
            if !names.contains(item.name) && groups[item.name]?.count == 1 {
                names.insert(item.name)
                extras.append(item)
            } else if item.isMediaPlayer {
                // Disambiguate colliding media_player aliases using a short entity suffix instead of dropping speakers.
                let slug = String(item.entity.split(separator: ".", maxSplits: 1).dropFirst().first ?? "")
                let suffix = String(slug.suffix(6))
                let candidate = Self.sanitizeAlias("\(item.name)_\(suffix)")
                if !candidate.isEmpty, !names.contains(candidate),
                   let disambiguated = try? HomeBinding.parse(candidate + "=" + item.entity).first {
                    names.insert(disambiguated.name)
                    extras.append(disambiguated)
                }
            }
        }
        return manual + extras
    }
}

extension HomeHub {
    public func catalog() async throws -> HomeCatalog {
        let results = try await registry()
        let states = try? await fetchStatesRaw()
        return try HomeCatalog(devices:results.devices,entities:results.entities,areas:results.areas,states:states)
    }
}

/// These are user-selected fixture aliases. The planner still decides the
/// operation, negation, corrections and whether to ask a follow-up question.
public enum RoomLighting:String,CaseIterable,Sendable {
    case bedroom, dressing
    public var label:String {
        self == .bedroom ? "房间 / 卧室 / 主卧" : "小房间 / 衣帽间"
    }
    public var preference:String { "jarvis.home.room." + rawValue }
    var place:String {
        self == .bedroom ? #"(?<![小大客书次儿])(?:房间|卧室|主卧)"# : #"(?:小房间|衣帽间)"#
    }
    var fixture:String { place + #"(?:里面|里|那边)?的?(?:那盏|这盏|大|主)?灯"# }
}

public struct HomeTargets:Sendable {
    public let devices:[HomeBinding]
    private var displayNames = [String:String]()
    public let current:String
    public let focused:Bool
    public private(set) var statusFollowUp = false
    public init(
        _ sentence:String,
        bindings:[HomeBinding],
        rooms:[RoomLighting:String],
        afterQuery:Bool = false,
        catalog: HomeCatalog? = nil,
        roomAliases: [String: [String]] = [:]
    ) throws {
        // Never rewrite quoted text, dictation payloads or communication requests.
        let literal = ["发送","消息","输入","说","打字","写","记录","提醒","搜索","搜一下","复制","翻译","「","“","\"","给他","发给","告诉","如果","假如","例如"]
        guard !literal.contains(where:sentence.contains) else {
            devices = bindings; current = sentence; focused = false; return
        }
        var line = sentence.filter { !$0.isWhitespace }
        if afterQuery {
            let short = line.filter { !$0.isPunctuation }
            for room in RoomLighting.allCases where rooms[room]?.isEmpty == false {
                if short.range(of:"^那?" + room.place + "(?:里|里面)?的?呢$",options:.regularExpression) != nil {
                    line = String(short.dropFirst(short.hasPrefix("那") ? 1 : 0).dropLast()) + "灯开着吗"
                    statusFollowUp = true
                    break
                }
            }
        }
        var selected = Set<String>()
        for room in RoomLighting.allCases {
            guard let id = rooms[room], !id.isEmpty else { continue }
            let pattern = room.fixture
            guard line.range(of:pattern,options:.regularExpression) != nil else { continue }
            guard let target = bindings.first(where:{$0.entity == id && !$0.isScene}) else {
                throw Problem.message("正在等待「" + room.label + "」的设备同步，请在米家清单核对默认灯。")
            }
            selected.insert(id)
            line = line.replacingOccurrences(of:pattern,with:target.name,options:.regularExpression)
        }
        // A specifically named fixture takes precedence over the room default.
        for room in RoomLighting.allCases {
            guard let id = rooms[room], let target = bindings.first(where:{$0.entity == id}) else { continue }
            let names = room.label.components(separatedBy:" / ")
            guard let prefix = names.first(where:target.name.hasPrefix) else { continue }
            for item in bindings where item.name.hasPrefix(prefix) {
                let suffix = String(item.name.dropFirst(prefix.count))
                guard !suffix.isEmpty, suffix.contains("灯") || suffix.contains("开关") else { continue }
                let pattern = room.place + "的?" + NSRegularExpression.escapedPattern(for:suffix)
                guard line.range(of:pattern,options:.regularExpression) != nil else { continue }
                line = line.replacingOccurrences(of:pattern,with:item.name,options:.regularExpression)
                selected.insert(item.entity)
            }
        }
        // Narrow an explicit fixture name even outside the two room defaults.
        // Keep compound phrases such as “厨房和过道的灯” available to the full planner.
        let coordinated = ["和","跟","以及","与","还有","、","除了","除","所有","全部","全屋"].contains(where:line.contains)
        if !coordinated {
            for item in bindings where !item.isScene && item.name.hasSuffix("灯") && item.name.count > 1 {
                let stem = NSRegularExpression.escapedPattern(for:String(item.name.dropLast()))
                let pattern = stem + #"(?:里面|里)?的?灯(?!左键|右键)"#
                guard line.range(of:pattern,options:.regularExpression) != nil else { continue }
                line = line.replacingOccurrences(of:pattern,with:item.name,options:.regularExpression)
                selected.insert(item.entity)
            }
        }
        focused = !selected.isEmpty
        devices = focused ? bindings.filter { selected.contains($0.entity) || line.contains($0.name) } : bindings
        // Let the model see a light, not a keyboard "right key". Physical
        // switch names are restored before approval, validation and execution.
        if focused {
            for room in RoomLighting.allCases {
                guard let id = rooms[room], let device = devices.first(where:{$0.entity == id}) else { continue }
                let alias = room == .bedroom ? "卧室灯" : "衣帽间主灯"
                guard !bindings.contains(where:{$0.name == alias && $0.entity != id}) else { continue }
                displayNames[device.name] = alias
                line = line.replacingOccurrences(of:device.name,with:alias)
            }
        }
        current = focused ? line : sentence
    }
    public func displayName(_ device: HomeBinding) -> String {
        displayNames[device.name] ?? device.name
    }
    public var allowedNames:[String]? {
        focused ? devices.map(displayName) : nil
    }
    public var context:String {
        if let allowedNames {
            let entries = zip(devices,allowedNames).map { item,name in
                "「" + name + "」" + (item.isSwitch ? "可开关、查询" : "可开关、查询、调光")
            }
            return "照明工具支持的目标和动作 " + entries.joined(separator:"，")
        }
        let names = devices.map(\.plannerLabel)
        return " · 家庭别名 " + (names.isEmpty ? "未配置" : names.joined(separator:"、"))
    }
    public func resolve(_ plan:Plan) throws -> Plan {
        guard focused else { return plan }
        var steps = [ToolCall]()
        var seen = Set<String>()
        for step in plan.steps {
            guard step.action.household, !statusFollowUp || step.action == .homeStatus else {
                throw Problem.message("未能确认灯具，未执行。目标为" + devices.map(\.name).joined(separator:"、"))
            }
            if let device = devices.first(where: { (displayNames[$0.name] ?? $0.name) == step.text || $0.name == step.text }) {
                if seen.insert(device.entity).inserted {
                    steps.append(ToolCall(step.action, value: step.value, text: device.name, scope: step.scope))
                }
                continue
            }
            let expanded = ExecutionPolicy.resolveTargets(step.text, in: devices)
            guard !expanded.isEmpty else {
                throw Problem.message("未能确认灯具，未执行。目标为" + devices.map(\.name).joined(separator:"、"))
            }
            for device in expanded where seen.insert(device.entity).inserted {
                steps.append(ToolCall(step.action, value: step.value, text: device.name, scope: step.scope))
            }
        }
        return Plan(reply:plan.reply,steps:steps)
    }
}

extension HomeTargets {
    /// The model chooses the plan. Independently require the complete utterance
    /// to support each proposed light and direction, with no unexplained words.
    public func allowsImmediateLighting(_ steps:[ToolCall]) -> Bool {
        guard !statusFollowUp, (1...6).contains(steps.count),
              !current.contains(where:{"?？「」“”\"‘’『』".contains($0)}) else { return false }
        var text = current.filter { !$0.isWhitespace && !"，,。！!、；;.".contains($0) }
        let verbs:[Tool:String] = [
            .homeOn:"(?:打开|开启|点亮|开起来|开上|开了|开)",
            .homeOff:"(?:关闭|关掉|关上|关了|熄灭|关)"
        ]
        var names = [String]()
        for step in steps {
            guard verbs[step.action] != nil, step.valid,
                  let device = devices.first(where:{$0.name == step.text}), !device.isScene else { return false }
            let name = displayNames[device.name] ?? device.name
            // A switch may be a camera setting or appliance. Only lighting aliases
            // and the owner's explicitly selected room fixtures are eligible.
            guard !device.isSwitch || name.hasSuffix("灯") || name.hasSuffix("灯左键") || name.hasSuffix("灯右键") else { return false }
            let compact = name.filter { !$0.isWhitespace }
            guard !compact.isEmpty else { return false }
            names.append(compact)
        }
        guard Set(names).count == names.count else { return false }
        // Preserve mention order even when the planner reorders independent tools.
        let prefix = #"(?:请|麻烦|帮忙|帮我|给我|替我|把|将|先|再|然后|顺便|现在|给|也|都|一起|全部|一下|下)*"#
        let suffix = #"(?:一下|下|吧|啊|呀|啦|谢谢)*"#
        let join = #"(?:还有|以及|和|跟|与|并且|并)?"#
        var remaining = Set(names.indices)
        var shared:Tool?
        var waiting = [Tool]()
        func take(_ pattern:String) -> Bool {
            guard let match = text.range(of:"^" + pattern,options:.regularExpression), !match.isEmpty else { return false }
            text.removeSubrange(match)
            return true
        }
        while !remaining.isEmpty {
            if remaining.count != names.count { _ = take(join) }
            _ = take(prefix)
            let leading = verbs.first { take($0.value) }?.key
            _ = take(prefix)
            guard let i = remaining.sorted(by:{names[$0].count > names[$1].count}).first(where:{ index in
                let name = NSRegularExpression.escapedPattern(for:names[index])
                let pattern = name.replacingOccurrences(of:"灯",with:"(?:里|里面)?的?灯")
                if take(pattern) { return true }
                // “厨房和过道的灯” shares the final noun.
                return remaining.count > 1 && name.hasSuffix("灯") && name.count > 1 &&
                    take(String(name.dropLast()) + "(?=和|跟|与|以及)")
            }) else { return false }
            remaining.remove(i)
            let action = steps[i].action
            if let leading {
                guard waiting.isEmpty, leading == action else { return false }
                shared = leading
            } else if let shared {
                guard shared == action else { return false }
            } else {
                waiting.append(action)
                _ = take(prefix)
                if let trailing = verbs.first(where:{ take($0.value) })?.key {
                    guard waiting.allSatisfy({$0 == trailing}) else { return false }
                    waiting.removeAll()
                }
            }
            _ = take(suffix)
        }
        return text.isEmpty && waiting.isEmpty
    }
}
