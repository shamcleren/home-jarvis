import SwiftUI
import Security
import JarvisCore

struct HomeOperation {
    let call:ToolCall
    let device:HomeBinding
    let displayName:String
    let description:String

    init(_ step:ToolCall,bindings:[HomeBinding],displayName:String? = nil) throws {
        guard let item = bindings.first(where:{ $0.name == step.text }) else {
            throw Problem.message("还没绑定\(step.text)，暂时没法控制它。")
        }
        call = step
        device = item
        self.displayName = displayName ?? item.name
        description = try item.describe(step)
    }

    init(resolved: HomeResolvedStep) {
        self.call = resolved.call
        self.device = resolved.device
        self.displayName = resolved.displayName
        self.description = resolved.description
    }
}

struct HomeApproval {
    let id = UUID()
    let expires = ContinuousClock.now + .seconds(45)
    let items:[HomeOperation]
    let sentence:String
    let prompt:String?
    var summary:String { items.map(\.description).joined(separator:"，") }
    var confirmationPrompt:String { prompt ?? ("这会" + summary + "，确认执行吗？") }

    init(items:[HomeOperation], sentence:String, prompt:String? = nil) {
        self.items = items
        self.sentence = sentence
        self.prompt = prompt
    }
}

enum HomeSettings {
    struct InitialConnection: Decodable {
        let address:String
        let token:String
        let bindings:String
        let trustedLAN:Bool
    }
    // Explicit first-time installation only. The endpoint must already be
    // configured on this Mac. Never accept a token in an argument or log.
    static func connect(_ input:InitialConnection) async throws -> Int {
        let url = try HomeHub.endpoint(input.address)
        let entries = try HomeBinding.parse(input.bindings)
        guard !entries.isEmpty, entries.allSatisfy({ $0.phoneName == nil }),
              url.scheme == "https" || input.trustedLAN,
              address == input.address, lines.isEmpty,
              SecItemCopyMatching(query(input.address) as CFDictionary,nil) == errSecItemNotFound
        else { throw Problem.message("请在米家面板核对服务器和已有绑定") }
        let hub = try HomeHub(address:input.address,key:input.token)
        for device in entries { _ = try await hub.check(device) }
        guard address == input.address, lines.isEmpty else { throw Problem.message("服务器或绑定已改变") }
        try save(input.address,token:input.token,lines:input.bindings)
        guard load() != nil else { throw Problem.message("无法回读家庭连接") }
        return entries.count
    }
    static func rooms() -> [RoomLighting:String] {
        Dictionary(uniqueKeysWithValues:RoomLighting.allCases.map { ($0,UserDefaults.standard.string(forKey:$0.preference) ?? "") })
    }
    static var lines:String { UserDefaults.standard.string(forKey:"jarvis.home.bindings") ?? "" }
    static var address:String { UserDefaults.standard.string(forKey:"jarvis.home.address") ?? "" }
    static func bindings() -> [HomeBinding] { (try? HomeBinding.parse(lines)) ?? [] }

    // Pin a credential to the exact endpoint entered by the owner.
    private static func query(_ address:String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrAccount as String:address,
         kSecAttrService as String:"local.homejarvis.mac.homeassistant"]
    }
    static func load() -> HomeHub? {
        guard !address.isEmpty else { return nil }
        var item = query(address)
        item[kSecReturnData as String] = true
        var value:CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary,&value) == errSecSuccess,
              let data = value as? Data, let key = String(data:data,encoding:.utf8) else { return nil }
        return try? HomeHub(address:address,key:key)
    }
    static func save(_ address:String,token:String,lines:String) throws {
        if !address.isEmpty && !token.isEmpty {
            let item = query(address)
            let fields = [kSecValueData as String:Data(token.utf8)]
            var code = SecItemUpdate(item as CFDictionary,fields as CFDictionary)
            if code == errSecItemNotFound {
                var input = item
                input[kSecValueData as String] = Data(token.utf8)
                input[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                code = SecItemAdd(input as CFDictionary,nil)
            }
            guard code == errSecSuccess else { throw Problem.message("无法写入登录钥匙串") }
        }
        UserDefaults.standard.set(address,forKey:"jarvis.home.address")
        UserDefaults.standard.set(lines,forKey:"jarvis.home.bindings")
    }
}

struct HomePanel: View {
    let controller:Controller
    @Environment(\.dismiss) private var dismiss
    @State private var address = HomeSettings.address
    @State private var token = ""
    @State private var lines = HomeSettings.lines
    @State private var result = ""
    @State private var checking = false
    @State private var trusted = false
    @State private var showCatalog = false
    @State private var choices = [HomeBinding]()

    private func configure(save:Bool, discover:Bool = false) async {
        checking = true
        defer { checking = false }
        do {
            let bindings = try HomeBinding.parse(lines)
            let devices = bindings.filter { $0.phoneName == nil }
            let address = address.trimmingCharacters(in:.whitespacesAndNewlines)
            let key = token.trimmingCharacters(in:.whitespacesAndNewlines)
            var hub:HomeHub?
            if discover || !devices.isEmpty || !address.isEmpty {
                let url = try HomeHub.endpoint(address)
                if url.scheme == "http" && !trusted {
                    throw Problem.message("HTTP 会明文传输令牌，请使用 HTTPS 或确认信任此局域网")
                }
                if address == HomeSettings.address && key.isEmpty { hub = HomeSettings.load() }
                else { hub = try HomeHub(address:address,key:key) }
                guard let hub else { throw Problem.message("请粘贴该服务器的长期访问令牌") }
                result = "只读检查中…"
                if discover {
                    choices = try await hub.candidates()
                    result = choices.isEmpty ? "未找到灯光或场景，请先在 Home Assistant 中添加设备" : "找到 \(choices.count) 项，请选择要添加的设备，可修改等号左侧的别名。"
                    return
                }
                var reports = [String]()
                for device in devices { reports.append(try await hub.check(device)) }
                if reports.isEmpty {
                    let list = try await hub.catalog()
                    result = "已发现 " + String(list.devices.count) + " 台米家设备"
                } else { result = reports.joined(separator:" · ") }
            } else { result = "手机上的快捷指令需在 iPhone 上核对，Mac 不会试运行。" }
            if save {
                guard !controller.busy, controller.pending == nil else { throw Problem.message("请等当前操作结束") }
                let newAddress = devices.isEmpty && hub == nil ? "" : address
                let changed = HomeSettings.address != newAddress
                try HomeSettings.save(newAddress,token:key,lines:lines)
                if changed {
                    for room in RoomLighting.allCases { UserDefaults.standard.removeObject(forKey:room.preference) }
                    controller.rooms = [:]
                }
                controller.catalogRevision = UUID()
                controller.catalogSyncing = false
                controller.catalog = nil
                controller.catalogNotice = "尚未同步"
                controller.syncDue = .distantPast
                controller.bindings = bindings
                controller.hub = hub
                controller.scheduleCatalog()
                token = ""
                dismiss()
            }
        } catch { result = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label("米家与家庭场景",systemImage:"house").font(.title2.bold())
                Spacer()
                Button(controller.catalogSyncing ? "同步中…" : "设备清单 · " + controller.catalogNotice) { showCatalog = true }
                    .disabled(controller.hub == nil || address != HomeSettings.address)
            }.sheet(isPresented:$showCatalog) { CatalogPanel(controller:controller) }
            Text("在 Home Assistant 添加小米官方 Xiaomi Home，登录并选择家庭。填入实际实体 ID，保存时仅读取状态，不执行场景。")
            HStack {
                TextField("Home Assistant 地址，例如 https://ha.example.org",text:$address)
                    .onChange(of:address) { trusted = false; token = ""; choices = [] }
                if let url = try? HomeHub.endpoint(address) {
                    Link("打开 Home Assistant",destination:url)
                }
            }
            HStack {
                Button("测试连接") {
                    Task {
                        checking = true
                        defer { checking = false }
                        do {
                            try await HomeHub.probe(address)
                            result = "已连接 Home Assistant，尚未验证令牌。"
                        } catch { result = error.localizedDescription }
                    }
                }
                Text("只读检查服务器，不发送令牌").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("本地网络权限") {
                    if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            SecureField("长期访问令牌 · 原地址留空沿用钥匙串",text:$token)
                .onChange(of:token) { choices = [] }
            if address.hasPrefix("http://") {
                Toggle("我信任这个家庭网络，允许 HTTP 明文传输令牌",isOn:$trusted)
            }
            HStack {
                Text("别名与实体，每行一项").bold()
                Spacer()
                Button("查找灯光、开关和场景") { Task { await configure(save:false,discover:true) } }
                if !choices.isEmpty {
                    Menu("添加") {
                        ForEach(choices,id:\.entity) { item in
                            Button(item.name + " · " + item.entity) {
                                if !lines.isEmpty && !lines.hasSuffix("\n") { lines += "\n" }
                                lines += item.name + "=" + item.entity
                            }
                        }
                    }.fixedSize()
                }
            }
            Text("客厅灯=light.living_room\n客厅开关左键=switch.living_left\n观影模式=scene.movie\n关掉所有灯=iphone.关掉所有灯").font(.callout.monospaced()).textSelection(.enabled)
            TextEditor(text:$lines).font(.body.monospaced()).frame(height:100)
            Divider()
            HStack {
                Text("家居控制确认策略").bold()
                Spacer()
                Picker("", selection: Binding(
                    get: { controller.confirmationMode },
                    set: { controller.confirmationMode = $0 }
                )) {
                    ForEach(ExecutionConfirmationMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
            Toggle("仅限手工绑定设备（关闭时允许控制 Home Assistant 已同步的全部设备）", isOn: Binding(
                get: { controller.restrictToBoundTargets },
                set: { controller.restrictToBoundTargets = $0 }
            ))
            Text("云端规划只使用别名，不发送实体 ID 和访问令牌。手机快捷指令仍在 iPhone 上核对。").font(.caption).foregroundStyle(.secondary)
            if !result.isEmpty { Text(result).lineLimit(4).textSelection(.enabled) }
            HStack {
                Button("只读检查") { Task { await configure(save:false) } }
                Spacer()
                Button("取消") { dismiss() }
                Button("检查并保存") { Task { await configure(save:true) } }.buttonStyle(.borderedProminent)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:540).disabled(checking).interactiveDismissDisabled(checking)
    }
}

extension Controller {
    func refreshCatalog() async {
        guard let hub, !catalogSyncing else { return }
        let revision = catalogRevision
        catalogSyncing = true
        defer { if revision == catalogRevision { catalogSyncing = false } }
        do {
            let next = try await hub.catalog()
            guard revision == catalogRevision, !Task.isCancelled else { return }
            let discovered = next.devices.flatMap(\.controls)
            guard !busy, pending == nil else {
                syncDue = .now.addingTimeInterval(5)
                return
            }
            catalog = next
            discoveredHomeBindings = discovered
            bindings = HomeSettings.bindings()
            catalogNotice = "已同步 " + String(next.devices.count) + " 台 · " + String(next.entityCount) + " 个实体"
            syncDue = .now.addingTimeInterval(300)
            if CommandLine.arguments.contains("--device-status") {
                print("catalog devices=\(next.devices.count) entities=\(next.entityCount) bindings=\(effectiveHomeBindings.count) rooms=\(rooms.values.filter { !$0.isEmpty }.count)")
                fflush(stdout)
            }
        } catch {
            guard revision == catalogRevision else { return }
            catalogNotice = catalog == nil ? "设备同步失败，请检查家庭连接" : "刷新失败，显示上次清单"
            syncDue = .now.addingTimeInterval(30)
        }
    }

    func scheduleCatalog() {
        guard hub != nil, !catalogSyncing, !busy, pending == nil, Date() >= syncDue else { return }
        syncDue = .now.addingTimeInterval(30)
        Task { await refreshCatalog() }
    }
}

struct CatalogPanel: View {
    let controller:Controller
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("米家设备").font(.title2.bold())
                Spacer()
                Button("立即同步") { Task { await controller.refreshCatalog() } }
                    .disabled(controller.catalogSyncing || controller.busy || controller.pending != nil)
            }
            Text(controller.catalogSyncing ? "正在从 Home Assistant 同步…" : controller.catalogNotice)
            TextField("查找房间或设备",text:$query)
            List {
                ForEach(controller.catalog?.devices ?? []) { item in
                    if query.isEmpty || (item.area + item.name).localizedCaseInsensitiveContains(query) {
                        DisclosureGroup {
                            ForEach(Array(item.entities.enumerated()),id:\.offset) { _, name in
                                Text(name).foregroundStyle(.secondary)
                            }
                        } label: {
                            VStack(alignment:.leading) {
                                Text(item.area + " · " + item.name)
                                let aliases = controller.bindings.filter { binding in
                                    item.controls.contains { $0.entity == binding.entity }
                                }.map(\.name)
                                Text(aliases.isEmpty ? "仅清单" : "已绑定 · " + aliases.joined(separator:"、"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            ForEach(RoomLighting.allCases,id:\.self) { room in
                Picker(room.label,selection:Binding(get:{controller.rooms[room] ?? ""},set:{
                    controller.rooms[room] = $0
                    UserDefaults.standard.set($0,forKey:room.preference)
                })) {
                    Text("未指定").tag("")
                    if let saved = controller.rooms[room], !saved.isEmpty, !controller.bindings.contains(where:{$0.entity == saved}) {
                        Text("等待同步").tag(saved)
                    }
                    ForEach(controller.bindings.filter{ !$0.isScene },id:\.name) { device in
                        Text(device.name).tag(device.entity)
                    }
                }.disabled(controller.busy || controller.pending != nil)
            }
            Text("每 5 分钟同步一次。清单保留在 Mac，语音控制只使用照明、墙壁开关和手动绑定的别名。").font(.caption)
            HStack { Spacer(); Button("完成") { dismiss() } }
        }.padding(20).frame(width:520,height:500)
    }
}
