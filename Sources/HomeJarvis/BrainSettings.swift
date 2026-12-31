import SwiftUI
import Security
import JarvisCore

enum BrainSettings {
    static let preference = "jarvis.cloud.model"
    static let visualPreference = "jarvis.cloud.visualModel"
    static let realtimeEnabledPreference = "jarvis.realtime.enabled"
    static let realtimeModelPreference = "jarvis.realtime.model"
    static let realtimeVoicePreference = "jarvis.realtime.voice"

    static func selection(_ defaults: UserDefaults) -> (CloudModel,CloudModel)? {
        guard let name = defaults.string(forKey:preference) else { return nil }
        let retired = ["gemini-4-hydrogen"]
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

    static func realtimeSelection(_ defaults: UserDefaults) -> (enabled: Bool, model: RealtimeModel, voice: RealtimeVoice) {
        let model = defaults.string(forKey: realtimeModelPreference).flatMap(RealtimeModel.init(rawValue:)) ?? .mini
        let voice = defaults.string(forKey: realtimeVoicePreference).flatMap(RealtimeVoice.init(rawValue:)) ?? .marin
        let hasKey = !(loadOpenAIKey() ?? "").isEmpty
        let enabled = defaults.object(forKey: realtimeEnabledPreference) as? Bool ?? hasKey
        return (enabled && hasKey, model, voice)
    }

    static func loadOpenAIKey() -> String? {
        load(.luna)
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
    @State private var model: CloudModel = .luna
    @State private var visualModel: CloudModel = .terra
    @State private var realtimeEnabled = true
    @State private var realtimeModel: RealtimeModel = .mini
    @State private var realtimeVoice: RealtimeVoice = .marin
    @State private var key = ""
    @State private var summary = ""
    @State private var testing = false
    @State private var vision = false
    @AppStorage("jarvis.limit.Gemini") private var geminiLimit = 0
    @AppStorage("jarvis.limit.OpenAI") private var openAILimit = 0

    // Stage 7 & 8: Generic local opt-in extensions (zero hardcoded user paths)
    @State private var memberName = ""
    @State private var memoryCount = 0
    @State private var vaultEnabled = false
    @State private var vaultRootPath = ""
    @State private var vaultReadSubdirs = ""
    @State private var vaultInboxSubdir = ""
    @State private var mcpServers = [MCPServerConfig]()
    @State private var newMCPName = ""
    @State private var newMCPMode = 0 // 0 = HTTP, 1 = stdio
    @State private var newMCPEndpoint = ""
    @State private var newMCPAllowTools = ""
    @State private var newMCPReadOnly = true

    private func resolvedOpenAIKey() -> String {
        let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isGoogle, !entered.isEmpty { return entered }
        return BrainSettings.loadOpenAIKey() ?? ""
    }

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
            UserDefaults.standard.set(realtimeEnabled, forKey: BrainSettings.realtimeEnabledPreference)
            UserDefaults.standard.set(realtimeModel.rawValue, forKey: BrainSettings.realtimeModelPreference)
            UserDefaults.standard.set(realtimeVoice.rawValue, forKey: BrainSettings.realtimeVoicePreference)
            controller.configure(brain, vision: vision)
            controller.configureRealtime(enabled: realtimeEnabled, model: realtimeModel, voice: realtimeVoice,
                                         apiKey: resolvedOpenAIKey())
            saveExtensions()
            key = ""
            dismiss()
        } catch { summary = error.localizedDescription }
    }

    private func saveExtensions() {
        controller.memberName = memberName
        let dirs = vaultReadSubdirs
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let vaultCfg = KnowledgeVaultConfig(
            enabled: vaultEnabled,
            rootPath: vaultRootPath.trimmingCharacters(in: .whitespacesAndNewlines),
            allowedReadSubdirs: dirs,
            inboxSubdir: vaultInboxSubdir.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        controller.updateKnowledgeVault(vaultCfg)
        controller.updateMCPServers(mcpServers)
    }

    private func chooseVaultFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择知识库根目录"
        if panel.runModal() == .OK, let url = panel.url {
            vaultRootPath = url.path
        }
    }

    private func addMCPServer() {
        let name = newMCPName.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = newMCPEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !endpoint.isEmpty else {
            summary = "请填写 MCP 服务名称与地址/命令"
            return
        }
        let allow = newMCPAllowTools
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let transport: MCPTransportKind
        if newMCPMode == 0 {
            transport = .http(url: endpoint, headers: [:])
        } else {
            let parts = endpoint.split(separator: " ").map(String.init)
            transport = .stdio(command: parts.first ?? endpoint, args: Array(parts.dropFirst()), env: [:])
        }
        mcpServers.append(MCPServerConfig(
            name: name,
            transport: transport,
            enabled: true,
            allowedTools: allow,
            readOnlyOnly: newMCPReadOnly
        ))
        newMCPName = ""
        newMCPEndpoint = ""
        newMCPAllowTools = ""
        saveExtensions()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("家庭助手 · 大脑设置").font(.title2.bold())

                GroupBox("实时语音大脑（OpenAI Realtime GA）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("启用原生 24kHz 实时语音对话", isOn: $realtimeEnabled)
                        Picker("实时语音模型", selection: $realtimeModel) {
                            ForEach(RealtimeModel.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.disabled(!realtimeEnabled)
                        Picker("语音音色", selection: $realtimeVoice) {
                            ForEach(RealtimeVoice.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.disabled(!realtimeEnabled)
                        HStack {
                            Button("试连实时语音") {
                                testing = true
                                Task {
                                    defer { testing = false }
                                    do {
                                        let apiKey = resolvedOpenAIKey()
                                        guard !apiKey.isEmpty else {
                                            throw Problem.message("请先配置 OpenAI API Key")
                                        }
                                        summary = "正在测试 OpenAI Realtime GA WebSocket 握手…"
                                        let elapsed = try await RealtimeSession.probe(
                                            model: realtimeModel,
                                            voice: realtimeVoice,
                                            apiKey: apiKey
                                        )
                                        let comps = elapsed.components
                                        let ms = comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000
                                        summary = "通过 · \(ms) ms · \(realtimeModel.label) (\(realtimeVoice.rawValue)) GA 握手成功"
                                    } catch {
                                        summary = "实时语音试连失败 · " + error.localizedDescription
                                    }
                                }
                            }
                            Text("复用 OpenAI 密钥，闲置 105 秒自动休眠").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }

                Picker("文字兜底与工具规划", selection: Binding(get: { model }, set: { next in
                    if next.isGoogle != model.isGoogle { key = "" }
                    if visualModel == model.visualDefault { visualModel = next.visualDefault }
                    model = next
                    summary = ""
                })) {
                    ForEach(CloudModel.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("视觉桌面", selection: $visualModel) {
                    ForEach(model.visualOptions, id: \.self) { Text($0.label).tag($0) }
                }.onChange(of: visualModel) { summary = "" }
                Text("密钥框对应所选模型厂商。实时语音与 OpenAI 模型共用本机钥匙串密钥。").font(.caption)
                SecureField("API Key · 留空使用已保存的密钥", text: $key).textFieldStyle(.roundedBorder)
                Link("打开官方密钥管理页", destination: URL(string: model.isGoogle ?
                    "https://aistudio.google.com/apikey" : "https://platform.openai.com/api-keys")!)
                Toggle("允许云端识别所选应用窗口", isOn: $vision)
                Text("还需开启桌面控制。仅在看屏、定位控件时上传窗口截图。请避开敏感内容。此选择将保存在本机。").font(.caption)

                GroupBox("本机长期记忆与成员（可选）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("当前成员名称")
                            TextField("留空表示仅使用家庭共享记忆", text: $memberName).textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Text("本机已存记忆：\(memoryCount) 条（存储在 Application Support/HomeJarvis/memory.json）")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if memoryCount > 0 {
                                Button("清空记忆", role: .destructive) {
                                    Task {
                                        try? await controller.memoryStore.clearAll()
                                        await controller.realtimeHub.reloadExtensionContext()
                                        memoryCount = 0
                                    }
                                }.controlSize(.small)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }

                DisclosureGroup("本机知识库安全挂载（Markdown / Obsidian，默认关闭）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("启用本机知识库工具（vault_notes）", isOn: $vaultEnabled)
                        HStack {
                            TextField("本地知识库根目录（如 Obsidian Vault 路径）", text: $vaultRootPath)
                                .textFieldStyle(.roundedBorder)
                            Button("选择目录…") { chooseVaultFolder() }
                        }.disabled(!vaultEnabled)
                        TextField("允许只读检索的相对子目录（逗号分隔，留空=拒绝全部读取）", text: $vaultReadSubdirs)
                            .textFieldStyle(.roundedBorder).disabled(!vaultEnabled)
                        TextField("允许追加速记的收件箱子目录（可选，留空=只读）", text: $vaultInboxSubdir)
                            .textFieldStyle(.roundedBorder).disabled(!vaultEnabled)
                        Text("安全约束：严格校验白名单与路径穿越，自动硬拦截 .git/.obsidian/密钥文件及标记 encrypted-body 或 jarvis_ignore: true 的笔记。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("立即应用知识库配置") { saveExtensions(); summary = "已保存本机知识库配置" }
                            .controlSize(.small)
                    }.padding(.top, 6)
                }

                DisclosureGroup("外部 MCP 工具服务（可选，\(mcpServers.filter(\.enabled).count) 个已启用）") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach($mcpServers) { $srv in
                            HStack(spacing: 8) {
                                Toggle("", isOn: $srv.enabled).labelsHidden()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(srv.name).font(.callout.bold())
                                    Text(srv.readOnlyOnly ? "仅只读工具" : "允许写操作")
                                        .font(.caption2).foregroundStyle(srv.readOnlyOnly ? Color.secondary : Color.orange)
                                }
                                Spacer()
                                Toggle("只读保护", isOn: $srv.readOnlyOnly).toggleStyle(.checkbox).controlSize(.small)
                                Button(role: .destructive) {
                                    mcpServers.removeAll { $0.id == srv.id }
                                    saveExtensions()
                                } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            }
                        }
                        Divider()
                        HStack(spacing: 6) {
                            TextField("服务名", text: $newMCPName).textFieldStyle(.roundedBorder).frame(width: 96)
                            Picker("", selection: $newMCPMode) {
                                Text("HTTP").tag(0)
                                Text("stdio").tag(1)
                            }.labelsHidden().frame(width: 74)
                            TextField(newMCPMode == 0 ? "https://..." : "命令与参数", text: $newMCPEndpoint)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack(spacing: 8) {
                            TextField("工具白名单（逗号分隔，留空=全部）", text: $newMCPAllowTools)
                                .textFieldStyle(.roundedBorder)
                            Toggle("仅只读", isOn: $newMCPReadOnly).toggleStyle(.checkbox).controlSize(.small)
                            Button("添加") { addMCPServer() }.controlSize(.small)
                        }
                        Button("保存 MCP 更改") { saveExtensions(); summary = "已保存 MCP 服务配置" }
                            .controlSize(.small)
                    }.padding(.top, 6)
                }

                GroupBox("本机今日用量 · 按标准价估算") {
                    VStack(alignment:.leading,spacing:5) {
                        ForEach(RealtimeModel.allCases, id: \.self) { item in
                            Text(item.label + "   " + UsageMeter.shared.usage(item).summary)
                        }
                        ForEach(CloudModel.allCases,id: \.self) { item in
                            Text(item.label + "   " + UsageMeter.shared.usage(item).summary)
                        }
                        if !UsageMeter.shared.last.isEmpty {
                            Text(UsageMeter.shared.last).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("每日 Token 上限")
                            TextField("Gemini",value:$geminiLimit,format:.number).labelsHidden().frame(width:84).accessibilityLabel("Gemini")
                            Text("Gemini")
                            TextField("OpenAI",value:$openAILimit,format:.number).labelsHidden().frame(width:84).accessibilityLabel("OpenAI")
                            Text("OpenAI")
                        }
                        Text("0 不限。OpenAI 限额统一覆盖文字、视觉与 Realtime 实时语音。").foregroundStyle(.secondary)
                    }.font(.caption).frame(maxWidth:.infinity,alignment:.leading)
                }
                if !summary.isEmpty { Text(summary).textSelection(.enabled) }
                HStack {
                    Button("使用本地模式") {
                        UserDefaults.standard.removeObject(forKey: BrainSettings.preference)
                        UserDefaults.standard.removeObject(forKey: BrainSettings.visualPreference)
                        UserDefaults.standard.set(false, forKey: BrainSettings.realtimeEnabledPreference)
                        controller.configure(nil, vision:false)
                        controller.configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
                        dismiss()
                    }.disabled(controller.busy)
                    Button("试连文字与视觉") {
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
            }.padding(24)
        }.frame(width: 580, height: 640).disabled(testing)
        .interactiveDismissDisabled(testing)
        .onAppear {
            model = controller.brain?.model ?? .luna
            visualModel = controller.brain?.visualModel ?? model.visualDefault
            vision = controller.brain == nil ? (UserDefaults.standard.object(forKey:"jarvis.cloudVision") as? Bool ?? true) : controller.cloudVision
            realtimeEnabled = controller.realtimeEnabled
            realtimeModel = controller.realtimeModel
            realtimeVoice = controller.realtimeVoice
            memberName = controller.memberName
            let vaultCfg = KnowledgeVaultConfig.load()
            vaultEnabled = vaultCfg.enabled
            vaultRootPath = vaultCfg.rootPath
            vaultReadSubdirs = vaultCfg.allowedReadSubdirs.joined(separator: ", ")
            vaultInboxSubdir = vaultCfg.inboxSubdir
            mcpServers = MCPServerConfig.loadAll()
            Task {
                let member = controller.memberName.isEmpty ? nil : controller.memberName
                memoryCount = await controller.memoryStore.list(member: member).count
            }
        }
    }
}
