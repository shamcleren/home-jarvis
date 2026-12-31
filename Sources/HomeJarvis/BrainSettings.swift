import SwiftUI
import Security
import JarvisCore

enum BrainSettings {
    static let preference = "jarvis.cloud.model"
    static let visualPreference = "jarvis.cloud.visualModel"
    static func selection(_ defaults: UserDefaults) -> (CloudModel,CloudModel)? {
        guard let name = defaults.string(forKey:preference) else { return nil }
        let retired = ["gpt-6-luna","gemini-4-hydrogen"]
        let previous = defaults.string(forKey:visualPreference)
        if retired.contains(name) {
            defaults.set(CloudModel.helium.rawValue,forKey:preference)
            defaults.set(CloudModel.helium.rawValue,forKey:visualPreference)
            return (.helium,.helium)
        }
        guard let model = CloudModel(rawValue:name) else { return nil }
        if let previous, retired.contains(previous) {
            defaults.set(CloudModel.helium.rawValue,forKey:visualPreference)
            return (model,.helium)
        }
        return (model,previous.flatMap(CloudModel.init(rawValue:)) ?? model.visualDefault)
    }

    static func brain(model: CloudModel, visual: CloudModel, key: String) -> CloudBrain {
        CloudBrain(model:model,visualModel:visual,key:key,
                   visualKey:model.isGoogle == visual.isGoogle ? nil : load(visual))
    }

    // A generated target exercises image input without reading the desktop.
    @MainActor static func checkVision(_ brain: CloudBrain) async throws -> String {
        let target = CGRect(x: 540, y: 150, width: 220, height: 100)
        let test = NSImage(size: NSSize(width: 800, height: 400), flipped: true) { bounds in
            NSColor.white.setFill()
            bounds.fill()
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect:target, xRadius:14, yRadius:14).fill()
            return true
        }
        guard let data = test.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data:data),
              let jpeg = bitmap.representation(using:.jpeg, properties:[:]) else {
            throw Problem.message("无法生成测试图")
        }
        let start = ContinuousClock.now
        let point = try await brain.locate("唯一的蓝色圆角矩形", jpeg:jpeg)
        let elapsed = start.duration(to:.now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        let hit = target.contains(CGPoint(x:point.x * 800, y:point.y * 400))
        return "\(hit ? "通过" : "未命中") · \(ms) ms · \(brain.visualModel.label) 模拟图定位"
    }

    static func query(_ model: CloudModel) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: "HomeJarvis",
         kSecAttrService as String: model.service]
    }

    static func load(_ model: CloudModel) -> String? {
        var query = query(model)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty {
            return key
        }
        return model.environment.compactMap { ProcessInfo.processInfo.environment[$0] }.first { !$0.isEmpty }
    }

    static func save(_ key: String, for model: CloudModel) throws {
        let base = query(model)
        let attrs = [kSecValueData as String: Data(key.utf8)]
        var code = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if code == errSecItemNotFound {
            var new = base
            new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            new[kSecValueData as String] = Data(key.utf8)
            code = SecItemAdd(new as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw Problem.message("钥匙串写入失败（\(code)）") }
    }
}

struct BrainPanel: View {
    let controller: Controller
    @Environment(\.dismiss) private var dismiss
    @State private var model: CloudModel = .helium
    @State private var visualModel: CloudModel = .helium
    @State private var key = ""
    @State private var summary = ""
    @State private var testing = false
    @State private var vision = false
    @AppStorage("jarvis.limit.Gemini") private var geminiLimit = 0
    @AppStorage("jarvis.limit.OpenAI") private var openAILimit = 0

    private func load() throws -> CloudBrain {
        let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = entered.isEmpty ? BrainSettings.load(model) ?? "" : entered
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else {
            throw Problem.message("请粘贴该服务的 API Key")
        }
        if vision, model.isGoogle != visualModel.isGoogle, BrainSettings.load(visualModel) == nil {
            throw Problem.message("请先将 " + visualModel.label + " 选为日常模型并保存该服务的密钥")
        }
        return BrainSettings.brain(model:model,visual:visualModel,key:value)
    }

    private func apply() {
        do {
            guard !controller.busy else { throw Problem.message("请等上一条请求完成") }
            let brain = try load()
            let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !entered.isEmpty { try BrainSettings.save(entered, for: model) }
            UserDefaults.standard.set(model.rawValue, forKey: BrainSettings.preference)
            UserDefaults.standard.set(brain.visualModel.rawValue, forKey: BrainSettings.visualPreference)
            controller.configure(brain, vision: vision)
            key = ""
            dismiss()
        } catch { summary = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("家庭助手 · 大脑设置").font(.title2.bold())
            Picker("日常对话与工具", selection: Binding(get: { model }, set: { next in
                if next.isGoogle != model.isGoogle { key = "" }
                if visualModel == model { visualModel = next.visualDefault }
                model = next
                summary = ""
            })) {
                ForEach(CloudModel.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Picker("视觉桌面", selection: $visualModel) {
                ForEach(model.visualOptions, id: \.self) { Text($0.label).tag($0) }
            }.onChange(of: visualModel) { summary = "" }
            Text("密钥框对应日常模型。跨服务识图时，使用该视觉服务已保存的密钥。").font(.caption)
            SecureField("API Key · 留空使用已保存的密钥", text: $key).textFieldStyle(.roundedBorder)
            Link("打开官方密钥管理页", destination: URL(string: model.isGoogle ?
                "https://aistudio.google.com/apikey" : "https://platform.openai.com/api-keys")!)
            Text("原生遥控器在 Mac 识别语音，快捷指令使用手机听写。启用后转写文本、两轮会话和播放状态会发送至所选服务，可能产生费用。密钥保存在这台 Mac 的钥匙串中。")
            Toggle("允许云端识别所选应用窗口", isOn: $vision)
            Text("还需开启桌面控制。仅在看屏、定位控件时上传窗口截图。请避开敏感内容。此选择将保存在本机。").font(.caption)
            Text(vision ? "试连发送三条测试口令及一张生成的测试图，不读取屏幕。" : "试连发送三条测试口令，不操作设备。").font(.caption)
            GroupBox("本机今日用量 · 按标准价估算") {
                VStack(alignment:.leading,spacing:5) {
                    ForEach(CloudModel.allCases,id: \.self) { item in
                        Text(item.label + "   " + UsageMeter.shared.usage(item).summary)
                    }
                    Text(UsageMeter.shared.last).foregroundStyle(.secondary)
                    HStack {
                        Text("每日 Token 上限")
                        TextField("Gemini",value:$geminiLimit,format:.number).labelsHidden().frame(width:84).accessibilityLabel("Gemini")
                        Text("Gemini")
                        TextField("OpenAI",value:$openAILimit,format:.number).labelsHidden().frame(width:84).accessibilityLabel("OpenAI")
                        Text("OpenAI")
                    }
                    Text("0 不限。修改立即保存，达到后停止新请求。非账户余额，未扣赠金。").foregroundStyle(.secondary)
                }.font(.caption).frame(maxWidth:.infinity,alignment:.leading)
            }
            if !summary.isEmpty { Text(summary).textSelection(.enabled) }
            HStack {
                Button("使用本地模式") {
                    UserDefaults.standard.removeObject(forKey: BrainSettings.preference)
                    UserDefaults.standard.removeObject(forKey: BrainSettings.visualPreference)
                    controller.configure(nil, vision:false)
                    dismiss()
                }.disabled(controller.busy)
                Button("试连并检查工具") {
                    testing = true
                    Task {
                        defer { testing = false }
                        do {
                            let brain = try load()
                            summary = "正在测试三条模拟口令，不执行动作…"
                            summary = try await brain.checkTools()
                            if vision {
                                do { summary += "\n" + (try await BrainSettings.checkVision(brain)) }
                                catch { summary += "\n视觉试连失败 · " + error.localizedDescription }
                            }
                        } catch { summary = error.localizedDescription }
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("保存并启用") { apply() }.buttonStyle(.borderedProminent).disabled(controller.busy)
            }
        }.padding(24).frame(width: 550).disabled(testing)
        .interactiveDismissDisabled(testing)
        .onAppear {
            model = controller.brain?.model ?? .helium
            visualModel = controller.brain?.visualModel ?? model.visualDefault
            vision = controller.brain == nil ? (UserDefaults.standard.object(forKey:"jarvis.cloudVision") as? Bool ?? true) : controller.cloudVision
        }
    }
}
