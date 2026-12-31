import SwiftUI
import Security
import JarvisCore

struct HomeOperation {
    let call:ToolCall
    let device:HomeBinding
    let description:String

    init(_ step:ToolCall,bindings:[HomeBinding]) throws {
        guard let item = bindings.first(where:{ $0.name == step.text }) else {
            throw Problem.message("没有匹配的家居设备，请在「米家」中设置")
        }
        call = step
        device = item
        description = try item.describe(step)
    }
}

struct HomeApproval {
    let id = UUID()
    let expires = ContinuousClock.now + .seconds(45)
    let items:[HomeOperation]
    let sentence:String
    var summary:String { items.map(\.description).joined(separator:"，") }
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
            if discover || !devices.isEmpty {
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
                result = reports.joined(separator:" · ")
            } else { result = "手机上的快捷指令需在 iPhone 上核对，Mac 不会试运行。" }
            if save {
                guard !controller.busy, controller.pending == nil else { throw Problem.message("请等当前操作结束") }
                try HomeSettings.save(devices.isEmpty ? "" : address,token:key,lines:lines)
                controller.bindings = bindings
                controller.hub = hub
                token = ""
                dismiss()
            }
        } catch { result = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Label("米家与家庭场景",systemImage:"house").font(.title2.bold())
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
            Text("云端规划只使用别名，不发送实体 ID 和访问令牌。手机快捷指令需点按确认。灯光写入或运行场景同样需确认。").font(.caption).foregroundStyle(.secondary)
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
