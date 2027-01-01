import SwiftUI
import Security
import JarvisCore

enum BrainSettings {
    static let preference = "jarvis.cloud.model"
    static let visualPreference = "jarvis.cloud.visualModel"
    static let realtimeEnabledPreference = "jarvis.realtime.enabled"
    static let realtimeModelPreference = "jarvis.realtime.model"
    static let realtimeVoicePreference = "jarvis.realtime.voice"
    static let dataPolicyPreference = DataPolicy.preferenceKey
    static let allowLANPreference = DataPolicy.allowLANPreferenceKey

    static func savedDataPolicy(_ defaults: UserDefaults) -> DataPolicy? {
        defaults.string(forKey: dataPolicyPreference).flatMap(DataPolicy.init(rawValue:))
    }

    static func allowLAN(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: allowLANPreference)
    }

    static func saveDataPolicy(_ policy: DataPolicy, allowLAN: Bool? = nil, to defaults: UserDefaults) {
        defaults.set(policy.rawValue, forKey: dataPolicyPreference)
        if let allowLAN {
            defaults.set(allowLAN, forKey: allowLANPreference)
        }
    }

    /// Resolves the effective `DataPolicy` with backward-compatible migration:
    /// - Returns the persisted `jarvis.data.policy` if explicitly saved.
    /// - Otherwise preserves existing users' effective cloud / realtime / remote-compatible mode.
    /// - Defaults fresh installs or no-key startups cleanly to `.local` without failing startup.
    static func dataPolicy(
        _ defaults: UserDefaults,
        loadKey: ((CloudModel) -> String?)? = nil
    ) -> DataPolicy {
        if let saved = savedDataPolicy(defaults) {
            return saved
        }
        if CompatibleSettings.enabled(in: defaults) {
            if let raw = defaults.string(forKey: CompatibleSettings.addressPreference),
               let endpoint = try? CompatibleEndpoint(raw),
               !endpoint.isLoopback {
                return .hybrid
            }
            return .local
        }
        let hasCloud = selection(defaults) != nil
        let realtimeExplicit = defaults.object(forKey: realtimeEnabledPreference) as? Bool
        func checkOpenAIKey() -> Bool? {
            loadKey.map { loader in
                !(loader(.luna) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }

        if realtimeExplicit == true {
            if let hasOpenAIKey = checkOpenAIKey() {
                if hasOpenAIKey { return .realtime }
                return hasCloud ? .hybrid : .local
            }
            return .realtime
        }
        if hasCloud {
            if realtimeExplicit == false { return .hybrid }
            if checkOpenAIKey() == true { return .realtime }
            return .hybrid
        }
        return .local
    }

    @discardableResult
    static func migrateDataPolicyIfNeeded(
        _ defaults: UserDefaults,
        loadKey: ((CloudModel) -> String?)? = nil
    ) -> DataPolicy {
        if let saved = savedDataPolicy(defaults) {
            return saved
        }
        let resolved = dataPolicy(defaults, loadKey: loadKey)
        defaults.set(resolved.rawValue, forKey: dataPolicyPreference)
        return resolved
    }

    static func effectiveCloudSelection(
        _ defaults: UserDefaults,
        loadKey: ((CloudModel) -> String?)? = nil
    ) -> (CloudModel, CloudModel)? {
        guard dataPolicy(defaults, loadKey: loadKey).allowsCloudModels else { return nil }
        return selection(defaults)
    }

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

    static func realtimeSelection(
        _ defaults: UserDefaults,
        loadKey: (CloudModel) -> String? = load
    ) -> (enabled: Bool, model: RealtimeModel, voice: RealtimeVoice) {
        let model = defaults.string(forKey: realtimeModelPreference).flatMap(RealtimeModel.init(rawValue:)) ?? .mini
        let voice = defaults.string(forKey: realtimeVoicePreference).flatMap(RealtimeVoice.init(rawValue:)) ?? .marin
        if let policy = savedDataPolicy(defaults), !policy.allowsRealtimeCloud {
            return (false, model, voice)
        }
        if defaults.object(forKey: realtimeEnabledPreference) as? Bool == false {
            return (false, model, voice)
        }
        let hasKey = !(loadKey(.luna) ?? "").isEmpty
        return (hasKey, model, voice)
    }

    static func loadOpenAIKey() -> String? {
        load(.luna)
    }

    static func brain(
        model: CloudModel,
        visual: CloudModel,
        key: String,
        loadKey: (CloudModel) -> String? = load
    ) -> CloudBrain {
        CloudBrain(model:model,visualModel:visual,key:key,
                   visualKey:model.isGoogle == visual.isGoogle ? nil : loadKey(visual))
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
    enum Mode: String, CaseIterable, Sendable {
        case cloud
        case compatible

        var label: String {
            switch self {
            case .cloud: "云端模型"
            case .compatible: "兼容文字模式"
            }
        }
    }

    let controller: Controller
    let defaults: UserDefaults
    let credentialStore: CompatibleSettings.CredentialStore
    let speechCredentialStore: LocalSpeechSettings.CredentialStore

    @Environment(\.dismiss) private var dismiss
    @State private var dataPolicy: DataPolicy
    @State private var allowLAN: Bool
    @State private var mode: Mode
    @State private var model: CloudModel
    @State private var visualModel: CloudModel
    @State private var realtimeEnabled: Bool
    @State private var realtimeModel: RealtimeModel
    @State private var realtimeVoice: RealtimeVoice
    @State private var key = ""
    @State private var compatible: CompatibleSettings.Draft
    @State private var asrDraft: LocalSpeechSettings.ASRDraft
    @State private var ttsDraft: LocalSpeechSettings.TTSDraft
    @State private var summary = ""
    @State private var testing = false
    @State private var vision: Bool
    @AppStorage private var geminiLimit: Int
    @AppStorage private var openAILimit: Int

    // Persona & transparent local memory governance
    @State private var personaStyle: PersonaStyle
    @State private var personaAssistantName: String
    @State private var personaUserTitle: String
    @State private var personaCustomTrait: String

    // Stage 7 & 8: Generic local opt-in extensions (zero hardcoded user paths)
    @State private var memberName = ""
    @State private var memories = [MemoryItem]()
    @State private var memoryFilterQuery = ""
    @State private var memoryScopeFilter = "all" // "all" | "shared" | "personal"
    @State private var editingMemoryID: String?
    @State private var draftMemoryFact = ""
    @State private var draftMemoryScope = "家庭"
    @State private var draftMemoryTags = ""
    @State private var showClearMemoryConfirm = false
    @State private var vaultEnabled = false
    @State private var vaultRootPath = ""
    @State private var vaultReadSubdirs = ""
    @State private var vaultInboxSubdir = ""
    @State private var libraryRoots: [String] = []
    @State private var newLibraryRootPath = ""
    // Family utilities & compound scenes governance
    @State private var activeTimers = [FamilyTimerItem]()
    @State private var familyLists = [String]()
    @State private var selectedFamilyList = FamilyListStore.defaultListName
    @State private var familyListItems = [FamilyListItem]()
    @State private var newListItemText = ""
    @State private var familyScenes = [FamilyScene]()
    @State private var newSceneName = ""
    @State private var newSceneTriggers = ""
    @State private var newSceneActionKind = "home_off"
    @State private var newSceneActionTarget = ""
    @State private var newSceneActionValue = ""
    @State private var draftSceneActions = [FamilySceneAction]()
    @State private var mcpServers = [MCPServerConfig]()
    @State private var newMCPName = ""
    @State private var newMCPMode = 0 // 0 = HTTP, 1 = stdio
    @State private var newMCPEndpoint = ""
    @State private var newMCPAllowTools = ""
    @State private var newMCPReadOnly = true

    // v0.4.5: Multi-member family sharing & transparent audit ledger
    @State private var familyMembers = [FamilyMember]()
    @State private var newFamilyMemberName = ""
    @State private var newFamilyMemberRole: FamilyRole = .member
    @State private var newFamilyMemberDevice = ""
    @State private var newFamilyMemberScope = ""
    @State private var auditFilter: AuditFilter = .all
    @State private var auditEntries = [AuditLogEntry]()
    @State private var auditStats = AuditSummaryStats(total: 0, cloudOutboundCount: 0, localOnlyCount: 0, deviceChangeCount: 0)
    @State private var showClearAuditConfirm = false

    // v0.4.7: Multimodal vision routing & living-room offline wake word
    @State private var localVisionEnabled: Bool
    @State private var localVisionAddress: String
    @State private var localVisionModel: String
    @State private var localVisionPreferLocal: Bool
    @State private var wakeWordEnabled: Bool
    @State private var wakeWordsText: String

    init(
        controller: Controller,
        defaults: UserDefaults = .standard,
        credentialStore: CompatibleSettings.CredentialStore = .keychain,
        speechCredentialStore: LocalSpeechSettings.CredentialStore = .keychain,
        initialMode: Mode? = nil
    ) {
        self.controller = controller
        self.defaults = defaults
        self.credentialStore = credentialStore
        self.speechCredentialStore = speechCredentialStore

        let savedCloud = BrainSettings.selection(defaults)
        let resolvedModel = controller.brain?.model ?? savedCloud?.0 ?? .luna
        let resolvedVisual = controller.brain?.visualModel ?? savedCloud?.1 ?? resolvedModel.visualDefault
        let resolvedVision = controller.brain == nil
            ? (defaults.object(forKey: "jarvis.cloudVision") as? Bool ?? true)
            : controller.cloudVision

        let savedCompatible = CompatibleSettings.saved(in: defaults)
        let activeCompatible = controller.compatibleBrain
        let compatibleActive = activeCompatible != nil || savedCompatible.enabled

        let resolvedRealtimeEnabled: Bool
        let resolvedRealtimeModel: RealtimeModel
        let resolvedRealtimeVoice: RealtimeVoice
        if compatibleActive {
            resolvedRealtimeEnabled = defaults.object(forKey: BrainSettings.realtimeEnabledPreference) as? Bool ?? false
            resolvedRealtimeModel = defaults.string(forKey: BrainSettings.realtimeModelPreference)
                .flatMap(RealtimeModel.init(rawValue:)) ?? controller.realtimeModel
            resolvedRealtimeVoice = defaults.string(forKey: BrainSettings.realtimeVoicePreference)
                .flatMap(RealtimeVoice.init(rawValue:)) ?? controller.realtimeVoice
        } else {
            resolvedRealtimeEnabled = controller.realtimeEnabled
            resolvedRealtimeModel = controller.realtimeModel
            resolvedRealtimeVoice = controller.realtimeVoice
        }

        let resolvedPolicy: DataPolicy
        if let explicit = BrainSettings.savedDataPolicy(defaults) {
            resolvedPolicy = explicit
        } else if compatibleActive {
            let addr = activeCompatible?.endpoint.baseURL.absoluteString ?? savedCompatible.address
            let ep = try? CompatibleEndpoint(addr)
            resolvedPolicy = (ep?.isLoopback == false) ? .hybrid : .local
        } else if resolvedRealtimeEnabled {
            resolvedPolicy = .realtime
        } else if controller.brain != nil || savedCloud != nil {
            resolvedPolicy = .hybrid
        } else {
            resolvedPolicy = .local
        }

        _dataPolicy = State(initialValue: resolvedPolicy)
        _allowLAN = State(initialValue: BrainSettings.allowLAN(defaults))
        _mode = State(initialValue: initialMode ?? (compatibleActive ? .compatible : .cloud))
        _model = State(initialValue: resolvedModel)
        _visualModel = State(initialValue: resolvedVisual)
        _vision = State(initialValue: resolvedVision)
        _realtimeEnabled = State(initialValue: resolvedPolicy.allowsRealtimeCloud ? resolvedRealtimeEnabled : false)
        _realtimeModel = State(initialValue: resolvedRealtimeModel)
        _realtimeVoice = State(initialValue: resolvedRealtimeVoice)
        _compatible = State(initialValue: CompatibleSettings.Draft(
            address: activeCompatible?.endpoint.baseURL.absoluteString ?? savedCompatible.address,
            model: activeCompatible?.model ?? savedCompatible.model
        ))
        _asrDraft = State(initialValue: LocalSpeechSettings.ASRDraft(from: LocalSpeechSettings.savedASR(in: defaults)))
        _ttsDraft = State(initialValue: LocalSpeechSettings.TTSDraft(from: LocalSpeechSettings.savedTTS(in: defaults)))
        let savedPersona = defaults === UserDefaults.standard
            ? controller.persona
            : AssistantPersona.load(from: defaults)
        _personaStyle = State(initialValue: savedPersona.style)
        _personaAssistantName = State(initialValue: savedPersona.assistantName)
        _personaUserTitle = State(initialValue: savedPersona.userTitle)
        _personaCustomTrait = State(initialValue: savedPersona.customTrait)
        _geminiLimit = AppStorage(wrappedValue: 0, "jarvis.limit.Gemini", store: defaults)
        _openAILimit = AppStorage(wrappedValue: 0, "jarvis.limit.OpenAI", store: defaults)
        let savedVision = defaults === UserDefaults.standard
            ? controller.visionSettings
            : LocalVisionSettings.load(from: defaults)
        _localVisionEnabled = State(initialValue: savedVision.enabled)
        _localVisionAddress = State(initialValue: savedVision.address)
        _localVisionModel = State(initialValue: savedVision.model)
        _localVisionPreferLocal = State(initialValue: savedVision.preferLocal)
        let savedWake = defaults === UserDefaults.standard
            ? controller.wakeWordConfig
            : WakeWordConfig.load(from: defaults)
        _wakeWordEnabled = State(initialValue: savedWake.enabled)
        _wakeWordsText = State(initialValue: savedWake.wakeWords.joined(separator: ", "))
    }

    private var draftPersona: AssistantPersona {
        AssistantPersona(
            style: personaStyle,
            assistantName: personaAssistantName,
            userTitle: personaUserTitle,
            customTrait: personaCustomTrait
        )
    }

    private var filteredMemories: [MemoryItem] {
        let q = memoryFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return memories.filter { item in
            switch memoryScopeFilter {
            case "shared":
                guard item.scope == .shared else { return false }
            case "personal":
                if case .shared = item.scope { return false }
            default:
                break
            }
            guard !q.isEmpty else { return true }
            return item.key.lowercased().contains(q)
                || item.value.lowercased().contains(q)
                || item.scope.label.lowercased().contains(q)
                || item.tags.joined(separator: " ").lowercased().contains(q)
        }
    }

    private func reloadMemories() async {
        memories = await controller.memoryStore.listAll()
    }

    private func reloadFamilyUtilities() async {
        activeTimers = await controller.familyTimerStore.activeTimers()
        familyLists = await controller.familyListStore.allListNames()
        if !familyLists.contains(selectedFamilyList) {
            selectedFamilyList = FamilyListStore.defaultListName
        }
        familyListItems = await controller.familyListStore.listItems(
            listName: selectedFamilyList,
            includeCompleted: true
        )
        familyScenes = await controller.familySceneStore.list()
    }

    private func reloadFamilyMembers() async {
        familyMembers = await controller.familyMemberStore.list()
    }

    private func reloadAuditLogs() async {
        auditStats = await controller.auditLogStore.stats(recentCount: 100)
        auditEntries = await controller.auditLogStore.list(filter: auditFilter, limit: 60)
    }

    private func addFamilyMember() {
        let name = newFamilyMemberName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            summary = "请填写成员名称"
            return
        }
        let role = newFamilyMemberRole
        let device = newFamilyMemberDevice.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = newFamilyMemberScope.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                _ = try await controller.familyMemberStore.add(
                    name: name,
                    role: role,
                    deviceIdentifier: device.isEmpty ? nil : device,
                    memoryScope: scope.isEmpty ? nil : scope
                )
                newFamilyMemberName = ""
                newFamilyMemberDevice = ""
                newFamilyMemberScope = ""
                await reloadFamilyMembers()
                summary = "已添加家庭成员「\(name)」"
            } catch {
                summary = error.localizedDescription
            }
        }
    }

    private func addDraftSceneAction() {
        let target = newSceneActionTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let intVal = Int(newSceneActionValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let action: FamilySceneAction?
        switch newSceneActionKind {
        case "home_on":
            action = target.isEmpty ? nil : .homeOn(target: target)
        case "home_off":
            action = target.isEmpty ? nil : .homeOff(target: target)
        case "home_brightness":
            let level = (1...100).contains(intVal) ? intVal : 30
            action = target.isEmpty ? nil : .homeBrightness(target: target, brightness: level)
        case "media_pause":
            action = .media(action: "pause")
        case "media_volume":
            let level = (0...100).contains(intVal) ? intVal : 40
            action = .media(action: "set_volume", value: level)
        case "timer":
            let seconds = max(1, intVal > 0 ? intVal : 600)
            action = .timer(label: target.isEmpty ? "倒计时" : target, durationSeconds: seconds)
        case "mac_open_app":
            action = target.isEmpty ? nil : .macOpenApp(app: target)
        default:
            action = nil
        }
        guard let action else {
            summary = "请填写该动作所需的目标设备、应用或参数"
            return
        }
        draftSceneActions.append(action)
        newSceneActionTarget = ""
        newSceneActionValue = ""
    }

    private func saveNewFamilyScene() {
        let name = newSceneName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            summary = "请填写情景名称"
            return
        }
        let triggers = newSceneTriggers
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let actionsToSave = draftSceneActions
        Task {
            do {
                let scene = FamilyScene(
                    name: name,
                    triggers: triggers.isEmpty ? [name] : triggers,
                    actions: actionsToSave,
                    isPresetSkeleton: false
                )
                _ = try await controller.familySceneStore.upsert(scene)
                newSceneName = ""
                newSceneTriggers = ""
                draftSceneActions = []
                await reloadFamilyUtilities()
                summary = "已保存自定义情景「\(name)」"
            } catch {
                summary = error.localizedDescription
            }
        }
    }

    private func savePersonaOnly() {
        let next = draftPersona.normalized()
        personaAssistantName = next.assistantName
        personaUserTitle = next.userTitle
        personaCustomTrait = next.customTrait
        controller.updatePersona(next, defaults: defaults)
        summary = "已保存人设与称呼设置"
    }

    private func saveVisionSettingsOnly(silent: Bool = false) {
        let trimmedAddress = localVisionAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = localVisionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if localVisionEnabled {
            do {
                let endpoint = try CompatibleEndpoint(trimmedAddress.isEmpty ? LocalVisionSettings.defaultAddress : trimmedAddress)
                try dataPolicy.validateEndpoint(endpoint, allowLAN: allowLAN)
            } catch {
                if !silent { summary = error.localizedDescription }
                return
            }
        }
        let next = LocalVisionSettings(
            enabled: localVisionEnabled,
            address: trimmedAddress.isEmpty ? LocalVisionSettings.defaultAddress : trimmedAddress,
            model: trimmedModel.isEmpty ? LocalVisionSettings.defaultModel : trimmedModel,
            preferLocal: localVisionPreferLocal
        )
        localVisionAddress = next.address
        localVisionModel = next.model
        controller.updateVisionSettings(next, defaults: defaults)
        if !silent { summary = "已保存视觉模型与数据去向设置" }
    }

    private func saveWakeWordSettingsOnly(silent: Bool = false) {
        let words = WakeWordConfig.parseWakeWordsInput(wakeWordsText)
        let next = WakeWordConfig(
            enabled: wakeWordEnabled,
            wakeWords: words,
            commandTimeoutSeconds: controller.wakeWordConfig.commandTimeoutSeconds,
            playbackCooldownMs: controller.wakeWordConfig.playbackCooldownMs
        )
        wakeWordsText = next.wakeWords.joined(separator: ", ")
        controller.updateWakeWordConfig(next, defaults: defaults)
        if !silent { summary = wakeWordEnabled ? "已保存并开启客厅离线唤醒配置" : "已保存唤醒词配置（远场监听保持关闭）" }
    }

    private func submitMemoryDraft() {
        let fact = draftMemoryFact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fact.isEmpty else {
            summary = "请填写要记住的内容"
            return
        }
        let tags = draftMemoryTags
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let fallbackMember = memberName.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = MemoryScope.parse(draftMemoryScope, member: fallbackMember.isEmpty ? nil : fallbackMember)
        let editID = editingMemoryID
        Task {
            do {
                if let editID {
                    _ = try await controller.memoryStore.update(id: editID, fact: fact, scope: scope, tags: tags)
                    summary = "已更新本机记忆"
                } else {
                    _ = try await controller.memoryStore.rememberFact(fact, scope: scope, tags: tags)
                    summary = "已保存到本机长期记忆"
                }
                await controller.realtimeHub.reloadExtensionContext()
                await reloadMemories()
                editingMemoryID = nil
                draftMemoryFact = ""
                draftMemoryTags = ""
                draftMemoryScope = "家庭"
            } catch {
                summary = error.localizedDescription
            }
        }
    }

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

    private func saveLocalSpeech(policy: DataPolicy, allowLAN: Bool) throws {
        var activeASR: OpenAICompatibleASR?
        if asrDraft.mode == .externalOpenAICompatible {
            let provider = try LocalSpeechSettings.saveASR(
                mode: .externalOpenAICompatible,
                address: asrDraft.address,
                model: asrDraft.model,
                enteredKey: asrDraft.key,
                clearSavedKey: asrDraft.clearSavedKey,
                in: defaults,
                store: speechCredentialStore,
                policy: policy,
                allowLAN: allowLAN
            )
            activeASR = provider
            asrDraft.address = provider.endpoint.baseURL.absoluteString
            asrDraft.model = provider.model
            asrDraft.key = ""
            asrDraft.clearSavedKey = false
        } else {
            LocalSpeechSettings.setASRMode(.appleOnDevice, in: defaults)
        }

        var activeTTS: OpenAICompatibleTTS?
        if ttsDraft.mode == .externalOpenAICompatible {
            let provider = try LocalSpeechSettings.saveTTS(
                mode: .externalOpenAICompatible,
                address: ttsDraft.address,
                model: ttsDraft.model,
                voice: ttsDraft.voice,
                speed: ttsDraft.speed,
                responseFormat: ttsDraft.responseFormat,
                enteredKey: ttsDraft.key,
                clearSavedKey: ttsDraft.clearSavedKey,
                in: defaults,
                store: speechCredentialStore,
                policy: policy,
                allowLAN: allowLAN
            )
            activeTTS = provider
            ttsDraft.address = provider.endpoint.baseURL.absoluteString
            ttsDraft.model = provider.model
            ttsDraft.voice = provider.voice
            ttsDraft.key = ""
            ttsDraft.clearSavedKey = false
        } else {
            LocalSpeechSettings.setTTSMode(.appleSystem, in: defaults)
        }

        controller.configureLocalSpeech(
            asrMode: asrDraft.mode,
            externalASR: activeASR,
            asrEndpoint: activeASR?.endpoint,
            ttsMode: ttsDraft.mode,
            externalTTS: activeTTS,
            ttsEndpoint: activeTTS?.endpoint
        )
    }

    private func probeASR() {
        testing = true
        Task {
            defer { testing = false }
            do {
                if asrDraft.mode == .externalOpenAICompatible {
                    let prepared = try LocalSpeechSettings.prepareASR(
                        address: asrDraft.address,
                        model: asrDraft.model,
                        enteredKey: asrDraft.key,
                        clearSavedKey: asrDraft.clearSavedKey,
                        in: defaults,
                        store: speechCredentialStore,
                        policy: dataPolicy,
                        allowLAN: allowLAN
                    )
                    summary = "正在发送 0.5 秒静音测试本地 ASR 连接…"
                    summary = try await prepared.provider.probe()
                } else {
                    let ready = await Mandarin.ready
                    summary = ready
                        ? "Apple 设备端普通话听写已就绪"
                        : "未检测到设备端普通话模型，请在首次设置或系统语音设置中安装"
                }
            } catch {
                summary = "听写测试失败 · " + error.localizedDescription
            }
        }
    }

    private func probeTTS() {
        testing = true
        Task {
            defer { testing = false }
            do {
                if ttsDraft.mode == .externalOpenAICompatible {
                    let prepared = try LocalSpeechSettings.prepareTTS(
                        address: ttsDraft.address,
                        model: ttsDraft.model,
                        voice: ttsDraft.voice,
                        speed: ttsDraft.speed,
                        responseFormat: ttsDraft.responseFormat,
                        enteredKey: ttsDraft.key,
                        clearSavedKey: ttsDraft.clearSavedKey,
                        in: defaults,
                        store: speechCredentialStore,
                        policy: dataPolicy,
                        allowLAN: allowLAN
                    )
                    summary = "正在测试本地 TTS 合成「已就绪」…"
                    summary = try await prepared.provider.probe()
                } else {
                    summary = "正在测试 Apple 系统语音合成…"
                    summary = try await AppleSystemTTSProvider().probe()
                }
            } catch {
                summary = "播报测试失败 · " + error.localizedDescription
            }
        }
    }

    private func applyCloud() {
        do {
            guard !controller.busy else { throw Problem.message("请等上一条请求完成") }
            guard dataPolicy.allowsCloudModels else {
                throw Problem.message("当前为本地数据策略（Local），禁止启用云端模型；请切换至混合/原生实时策略，或改用本机兼容模型/本地模式")
            }
            if realtimeEnabled && !dataPolicy.allowsRealtimeCloud {
                throw Problem.message("仅「原生实时 Realtime」数据策略允许启用云端实时语音，请切换数据策略或关闭实时语音")
            }
            let brain = try load()
            try saveLocalSpeech(policy: dataPolicy, allowLAN: allowLAN)
            let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !entered.isEmpty { try BrainSettings.save(entered, for: model) }
            CompatibleSettings.disable(in: defaults)
            BrainSettings.saveDataPolicy(dataPolicy, allowLAN: allowLAN, to: defaults)
            let effectiveRealtime = realtimeEnabled && dataPolicy.allowsRealtimeCloud
            defaults.set(model.rawValue, forKey: BrainSettings.preference)
            defaults.set(brain.visualModel.rawValue, forKey: BrainSettings.visualPreference)
            defaults.set(effectiveRealtime, forKey: BrainSettings.realtimeEnabledPreference)
            defaults.set(realtimeModel.rawValue, forKey: BrainSettings.realtimeModelPreference)
            defaults.set(realtimeVoice.rawValue, forKey: BrainSettings.realtimeVoicePreference)
            controller.applyDataPolicy(dataPolicy, allowLAN: allowLAN)
            controller.configure(brain, vision: vision)
            controller.configureRealtime(enabled: effectiveRealtime, model: realtimeModel, voice: realtimeVoice,
                                         apiKey: effectiveRealtime ? resolvedOpenAIKey() : "")
            saveExtensions()
            key = ""
            dismiss()
        } catch { summary = error.localizedDescription }
    }

    private func applyCompatible() {
        do {
            guard !controller.busy else { throw Problem.message("请等上一条请求完成") }
            try saveLocalSpeech(policy: dataPolicy, allowLAN: allowLAN)
            let brain = try CompatibleSettings.save(
                address: compatible.address,
                model: compatible.model,
                enteredKey: compatible.key,
                clearSavedKey: compatible.clearSavedKey,
                in: defaults,
                store: credentialStore,
                policy: dataPolicy,
                allowLAN: allowLAN
            )
            BrainSettings.saveDataPolicy(dataPolicy, allowLAN: allowLAN, to: defaults)
            controller.applyDataPolicy(dataPolicy, allowLAN: allowLAN)
            controller.configureCompatible(brain)
            saveExtensions()
            compatible.address = brain.endpoint.baseURL.absoluteString
            compatible.model = brain.model
            compatible.key = ""
            compatible.clearSavedKey = false
            dismiss()
        } catch {
            summary = error.localizedDescription
        }
    }

    private func useLocalMode() {
        do {
            guard !controller.busy else { throw Problem.message("请等上一条请求完成") }
            try saveLocalSpeech(policy: .local, allowLAN: allowLAN)
            CompatibleSettings.disable(in: defaults)
            dataPolicy = .local
            BrainSettings.saveDataPolicy(.local, allowLAN: allowLAN, to: defaults)
            defaults.removeObject(forKey: BrainSettings.preference)
            defaults.removeObject(forKey: BrainSettings.visualPreference)
            defaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)
            controller.applyDataPolicy(.local, allowLAN: allowLAN)
            controller.configure(nil, vision: false)
            controller.configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
            dismiss()
        } catch {
            summary = error.localizedDescription
        }
    }

    private func probeCompatible() {
        testing = true
        Task {
            defer { testing = false }
            do {
                let prepared = try CompatibleSettings.prepare(
                    address: compatible.address,
                    model: compatible.model,
                    enteredKey: compatible.key,
                    clearSavedKey: compatible.clearSavedKey,
                    in: defaults,
                    store: credentialStore,
                    policy: dataPolicy,
                    allowLAN: allowLAN
                )
                summary = "正在发送合成对话试连兼容服务，不执行动作，也不发送家庭清单或截图…"
                summary = try await prepared.brain.probe()
            } catch {
                summary = "兼容服务试连失败 · " + error.localizedDescription
            }
        }
    }

    private func discoverCompatibleModels() {
        testing = true
        Task {
            defer { testing = false }
            do {
                let endpoint = try CompatibleEndpoint(compatible.address)
                summary = "正在查询本机 Ollama 模型清单…"
                let names = try await endpoint.ollamaModels()
                compatible.applyDiscoveredModels(names)
                if names.isEmpty {
                    summary = "未发现本机 Ollama 模型，请先拉取模型或手动填写模型名"
                } else {
                    summary = "已发现 \(names.count) 个本机模型，可从下拉菜单选择或手动修改"
                }
            } catch {
                compatible.discoveredModels = []
                summary = "模型发现失败 · " + error.localizedDescription
            }
        }
    }

    private func saveExtensions() {
        controller.updatePersona(draftPersona, defaults: defaults)
        saveVisionSettingsOnly(silent: true)
        saveWakeWordSettingsOnly(silent: true)
        guard defaults === UserDefaults.standard else { return }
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

    private func chooseLibraryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "添加只读目录"
        if panel.runModal() == .OK, let url = panel.url {
            addLibraryRoot(url.path)
        }
    }

    private func addLibraryRoot(_ rawPath: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let updated = LibrarySearchSettings.normalizeRoots(libraryRoots + [trimmed])
        libraryRoots = updated
        controller.updateLibrarySearchRoots(updated, defaults: defaults)
        newLibraryRootPath = ""
        summary = "已添加只读检索目录"
    }

    private func removeLibraryRoot(_ path: String) {
        let updated = libraryRoots.filter { $0 != path }
        libraryRoots = updated
        controller.updateLibrarySearchRoots(updated, defaults: defaults)
        summary = "已移除只读检索目录"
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
            do {
                try dataPolicy.validateMCPServer(url: URL(string: endpoint), isStdio: false, allowLAN: allowLAN)
            } catch {
                summary = error.localizedDescription
                return
            }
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

    private var compatibleAddressBinding: Binding<String> {
        Binding(
            get: { compatible.address },
            set: { next in
                guard next != compatible.address else { return }
                compatible.updateAddress(next)
                summary = ""
            }
        )
    }

    private var compatibleKeyBinding: Binding<String> {
        Binding(
            get: { compatible.key },
            set: { compatible.updateKey($0) }
        )
    }

    private var compatibleSection: some View {
        let hasSavedForCurrent = CompatibleSettings.hasSavedKey(for: compatible.address, in: defaults)
        let reusingSavedKey = hasSavedForCurrent && !compatible.clearSavedKey
        return GroupBox("兼容文字模式（OpenAI 兼容 / Ollama）") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("服务基础地址").font(.callout.bold())
                    TextField(CompatibleSettings.defaultAddress, text: compatibleAddressBinding)
                        .textFieldStyle(.roundedBorder)
                    Text("默认 \(CompatibleSettings.defaultAddress)。填写 API 基础地址，不要包含 /chat/completions；仅本机回环地址允许 HTTP，其他服务须用 HTTPS。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("模型名称").font(.callout.bold())
                    HStack(spacing: 8) {
                        TextField("手动填写模型名，例如 qwen2.5:7b", text: $compatible.model)
                            .textFieldStyle(.roundedBorder)
                        Button("发现本机模型") { discoverCompatibleModels() }
                        if !compatible.discoveredModels.isEmpty {
                            Menu("已发现 \(compatible.discoveredModels.count) 个") {
                                ForEach(compatible.discoveredModels, id: \.self) { name in
                                    Button(name) { compatible.model = name }
                                }
                            }.fixedSize()
                        }
                    }
                    Text("支持手动填写任意兼容模型名；本机 Ollama 的 /v1 地址可自动读取模型清单（不发送密钥）。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("API Key（可选）").font(.callout.bold())
                    SecureField(
                        reusingSavedKey ? "留空沿用此地址已保存的独立密钥" : "可选 · 本机服务通常留空",
                        text: compatibleKeyBinding
                    ).textFieldStyle(.roundedBorder)
                    Text("仅按当前服务地址独立存取本机钥匙串，不回退 OpenAI / Gemini 密钥或环境变量；更换地址会自动清空输入。")
                        .font(.caption).foregroundStyle(.secondary)
                    if reusingSavedKey {
                        HStack {
                            Text("此地址已在钥匙串保存独立密钥，留空将沿用。")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("清除此地址密钥", role: .destructive) {
                                compatible.markClearSavedKey()
                                summary = "已标记清除此地址密钥，点击「保存并启用」生效"
                            }.controlSize(.small)
                        }
                    } else if hasSavedForCurrent && compatible.clearSavedKey && compatible.key.isEmpty {
                        HStack {
                            Text("保存时将从此地址钥匙串移除已保存密钥，改用无密钥访问。")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button("撤销") {
                                compatible.undoClearSavedKey()
                                summary = ""
                            }.controlSize(.small)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("能力范围与数据边界").font(.callout.bold())
                    ForEach(CompatibleSettings.disclosures, id: \.self) { line in
                        Text("• " + line).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("• 切换为兼容模式会保留旧版云端模型选择与厂商密钥，切回云端或本地模式时自动停用兼容服务。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var localSpeechSection: some View {
        let hasSavedASRKey = LocalSpeechSettings.hasSavedASRKey(for: asrDraft.address, in: defaults)
        let reusingASRKey = hasSavedASRKey && !asrDraft.clearSavedKey
        let hasSavedTTSKey = LocalSpeechSettings.hasSavedTTSKey(for: ttsDraft.address, in: defaults)
        let reusingTTSKey = hasSavedTTSKey && !ttsDraft.clearSavedKey

        return GroupBox("本地语音服务（ASR / TTS）") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("语音识别（ASR）", selection: $asrDraft.mode) {
                        Text("开源外部服务 (Whisper 等)").tag(LocalSpeechSettings.ASRMode.externalOpenAICompatible)
                        Text("Apple 设备端听写").tag(LocalSpeechSettings.ASRMode.appleOnDevice)
                    }
                    if asrDraft.mode == .externalOpenAICompatible {
                        HStack(spacing: 8) {
                            TextField(LocalSpeechSettings.defaultASRAddress, text: Binding(
                                get: { asrDraft.address },
                                set: { asrDraft.updateAddress($0) }
                            )).textFieldStyle(.roundedBorder)
                            TextField(LocalSpeechSettings.defaultASRModel, text: $asrDraft.model)
                                .textFieldStyle(.roundedBorder).frame(width: 140)
                        }
                        HStack(spacing: 8) {
                            SecureField(
                                reusingASRKey ? "留空沿用此 ASR 地址已保存密钥" : "ASR API Key（可选，本机通常留空）",
                                text: Binding(get: { asrDraft.key }, set: { asrDraft.updateKey($0) })
                            ).textFieldStyle(.roundedBorder)
                            Button("测试听写") { probeASR() }.fixedSize()
                        }
                        if reusingASRKey {
                            HStack {
                                Text("已为当前 ASR 地址保存独立密钥").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Button("清除 ASR 密钥", role: .destructive) { asrDraft.markClearSavedKey() }.controlSize(.mini)
                            }
                        } else if hasSavedASRKey && asrDraft.clearSavedKey && asrDraft.key.isEmpty {
                            HStack {
                                Text("保存时将移除当前 ASR 地址密钥").font(.caption2).foregroundStyle(.orange)
                                Spacer()
                                Button("撤销") { asrDraft.undoClearSavedKey() }.controlSize(.mini)
                            }
                        }
                    } else {
                        HStack {
                            Text("使用 macOS 设备端普通话模型，无需额外服务。").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("测试听写") { probeASR() }.controlSize(.small)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Picker("语音播报（TTS）", selection: $ttsDraft.mode) {
                            Text("开源外部服务 (Kokoro 等)").tag(LocalSpeechSettings.TTSMode.externalOpenAICompatible)
                            Text("Apple 系统语音").tag(LocalSpeechSettings.TTSMode.appleSystem)
                        }
                        Menu("中文 TTS 预设") {
                            ForEach(LocalTTSPreset.all) { preset in
                                Button(preset.title) {
                                    ttsDraft.applyPreset(preset)
                                    summary = preset.note
                                }
                            }
                        }
                        .fixedSize()
                    }
                    if ttsDraft.mode == .externalOpenAICompatible {
                        HStack(spacing: 8) {
                            TextField(LocalSpeechSettings.defaultTTSAddress, text: Binding(
                                get: { ttsDraft.address },
                                set: { ttsDraft.updateAddress($0) }
                            )).textFieldStyle(.roundedBorder)
                            TextField(LocalSpeechSettings.defaultTTSModel, text: $ttsDraft.model)
                                .textFieldStyle(.roundedBorder).frame(width: 96)
                            TextField(LocalSpeechSettings.defaultTTSVoice, text: $ttsDraft.voice)
                                .textFieldStyle(.roundedBorder).frame(width: 108)
                        }
                        HStack(spacing: 8) {
                            SecureField(
                                reusingTTSKey ? "留空沿用此 TTS 地址已保存密钥" : "TTS API Key（可选，本机通常留空）",
                                text: Binding(get: { ttsDraft.key }, set: { ttsDraft.updateKey($0) })
                            ).textFieldStyle(.roundedBorder)
                            Button("测试播报") { probeTTS() }.fixedSize()
                        }
                        if reusingTTSKey {
                            HStack {
                                Text("已为当前 TTS 地址保存独立密钥").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Button("清除 TTS 密钥", role: .destructive) { ttsDraft.markClearSavedKey() }.controlSize(.mini)
                            }
                        } else if hasSavedTTSKey && ttsDraft.clearSavedKey && ttsDraft.key.isEmpty {
                            HStack {
                                Text("保存时将移除当前 TTS 地址密钥").font(.caption2).foregroundStyle(.orange)
                                Spacer()
                                Button("撤销") { ttsDraft.undoClearSavedKey() }.controlSize(.mini)
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("使用 macOS 原生系统语音合成 24 kHz 音频流回传 iPhone。").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("测试播报") { probeTTS() }.controlSize(.small)
                            }
                            Text(LocalTTSPreset.appleSystem.note)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }

                Text("当未启用云端原生实时语音时，iPhone 按住说话将通过本地 ASR → 规划 → 本地 TTS 流式播报。")
                    .font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var dataPolicySection: some View {
        GroupBox("数据边界与网络策略") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("数据策略", selection: $dataPolicy) {
                    ForEach(DataPolicy.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: dataPolicy) {
                    if !dataPolicy.allowsRealtimeCloud {
                        realtimeEnabled = false
                    }
                    if !dataPolicy.allowsCloudModels {
                        vision = false
                    }
                    summary = ""
                }

                Text(dataPolicy.boundaryDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 3) {
                    ForEach(dataPolicy.disclosures, id: \.self) { line in
                        Text("• " + line).font(.caption).foregroundStyle(.secondary)
                    }
                }

                if dataPolicy == .local {
                    Toggle("允许访问已明确配置的局域网端点（RFC1918 / .local）", isOn: $allowLAN)
                        .font(.caption)
                    if mode == .cloud {
                        Text("当前为本地策略，保存云端模型将被阻止；请切换到「兼容文字模式」配置本机模型，或点击下方「使用本地模式」。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var cloudSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("实时语音大脑（OpenAI Realtime GA）") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("启用原生 24kHz 实时语音对话", isOn: $realtimeEnabled)
                        .disabled(!dataPolicy.allowsRealtimeCloud)
                    if !dataPolicy.allowsRealtimeCloud {
                        Text("当前数据策略为「\(dataPolicy.label)」，如需开启云端实时语音请先切换至「原生实时 Realtime」。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("实时语音模型", selection: $realtimeModel) {
                        ForEach(RealtimeModel.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.disabled(!realtimeEnabled || !dataPolicy.allowsRealtimeCloud)
                    Picker("语音音色", selection: $realtimeVoice) {
                        ForEach(RealtimeVoice.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.disabled(!realtimeEnabled || !dataPolicy.allowsRealtimeCloud)
                    HStack {
                        Button("试连实时语音") {
                            testing = true
                            Task {
                                defer { testing = false }
                                do {
                                    guard dataPolicy.allowsRealtimeCloud else {
                                        throw Problem.message("当前数据策略禁止连接云端实时语音服务，请先切换至「原生实时 Realtime」")
                                    }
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
                        }.disabled(!dataPolicy.allowsRealtimeCloud)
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
        }
    }

    private var personaSection: some View {
        GroupBox("人设与称呼（本地 / 云端 / 实时语音统一）") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("说话风格", selection: $personaStyle) {
                    ForEach(PersonaStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text(personaStyle.summary)
                    .font(.caption).foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("助手名称").font(.caption.bold())
                        TextField(AssistantPersona.defaultAssistantName, text: $personaAssistantName)
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("对你的称呼（可选）").font(.caption.bold())
                        TextField("例如：主人、爸妈或自定义名字", text: $personaUserTitle)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("自定义性格补充（一句以内，可选）").font(.caption.bold())
                    TextField("例如：说话温柔幽默，关心家人作息", text: $personaCustomTrait)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("口吻预览：").font(.caption.bold()).foregroundStyle(.secondary)
                    Text("「\(draftPersona.previewLine())」")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)

                HStack {
                    Text("切换本地 7B、云端规划或 Realtime 实时语音时，共用同一套人设与称呼。")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("保存人设") { savePersonaOnly() }.controlSize(.small)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var memoryGovernanceSection: some View {
        GroupBox("本机长期记忆治理（跨模型共享）") {
            VStack(alignment: .leading, spacing: 8) {
                Text("仅存本机，切换本地/云端模型共享，不会未经授权外传。")
                    .font(.caption).foregroundStyle(.secondary)

                HStack {
                    Text("当前成员名称")
                    TextField("留空表示仅使用家庭共享记忆", text: $memberName).textFieldStyle(.roundedBorder)
                }

                Divider()

                // Add or edit a single memory item
                VStack(alignment: .leading, spacing: 6) {
                    Text(editingMemoryID == nil ? "手工新增记忆" : "正在编辑选中记忆")
                        .font(.caption.bold())
                    TextField("例如：看电影时喜欢把客厅灯调到 20%", text: $draftMemoryFact)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 8) {
                        TextField("作用域（默认 家庭，或成员名）", text: $draftMemoryScope)
                            .textFieldStyle(.roundedBorder)
                        TextField("标签（可选，逗号分隔）", text: $draftMemoryTags)
                            .textFieldStyle(.roundedBorder)
                        if editingMemoryID != nil {
                            Button("取消") {
                                editingMemoryID = nil
                                draftMemoryFact = ""
                                draftMemoryTags = ""
                                draftMemoryScope = "家庭"
                            }.controlSize(.small)
                        }
                        Button(editingMemoryID == nil ? "添加记忆" : "保存修改") {
                            submitMemoryDraft()
                        }.controlSize(.small)
                    }
                }

                Divider()

                // Filter bar
                HStack(spacing: 8) {
                    TextField("按关键字或成员筛选记忆…", text: $memoryFilterQuery)
                        .textFieldStyle(.roundedBorder)
                    Picker("作用域筛选", selection: $memoryScopeFilter) {
                        Text("全部").tag("all")
                        Text("家庭共享").tag("shared")
                        Text("个人").tag("personal")
                    }
                    .labelsHidden()
                    .frame(width: 96)
                }

                if filteredMemories.isEmpty {
                    Text(memories.isEmpty ? "本机还没有保存长期记忆。" : "当前筛选条件下没有匹配的记忆。")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredMemories.prefix(30)) { item in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.scope.label)
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.12))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                        if !item.tags.isEmpty {
                                            Text(item.tags.joined(separator: " · "))
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(item.displayFact)
                                        .font(.caption)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                Button("编辑") {
                                    editingMemoryID = item.id
                                    draftMemoryFact = item.fact
                                    draftMemoryScope = item.scope.shortLabel
                                    draftMemoryTags = item.tags.joined(separator: ", ")
                                }.controlSize(.mini)
                                Button("遗忘", role: .destructive) {
                                    Task {
                                        _ = try? await controller.memoryStore.forgetByID(item.id)
                                        await controller.realtimeHub.reloadExtensionContext()
                                        await reloadMemories()
                                    }
                                }.controlSize(.mini)
                            }
                            .padding(.vertical, 2)
                            if item.id != filteredMemories.prefix(30).last?.id {
                                Divider()
                            }
                        }
                    }
                }

                HStack {
                    Text("本机共 \(memories.count) 条记忆（Application Support/HomeJarvis/memory.json）")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    if !memories.isEmpty {
                        Button("清空全部记忆", role: .destructive) {
                            showClearMemoryConfirm = true
                        }.controlSize(.small)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var librarySearchSection: some View {
        let statuses = LibrarySearchSettings.rootStatuses(for: libraryRoots)
        return GroupBox("Mac 与 NAS 只读目录") {
            VStack(alignment: .leading, spacing: 8) {
                Text("添加已挂载的 NAS 影音库或家庭文档目录，语音可直接搜索文件名与轻量文档片段。")
                    .font(.caption).foregroundStyle(.secondary)

                if statuses.isEmpty {
                    Text("尚未添加目录。未添加时语音搜文件会自动提示先在此处配置。")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(statuses) { item in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(item.accessible ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.displayName).font(.callout.weight(.medium))
                                        Text(item.accessible ? "已挂载 / 可访问" : "未挂载 / 不可访问")
                                            .font(.caption2)
                                            .foregroundStyle(item.accessible ? Color.green : Color.orange)
                                    }
                                    Text(item.path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    removeLibraryRoot(item.path)
                                } label: {
                                    Image(systemName: "trash")
                                }.buttonStyle(.borderless)
                                    .help("移除目录")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                HStack(spacing: 6) {
                    TextField("输入目录路径或点右侧选择…", text: $newLibraryRootPath)
                        .textFieldStyle(.roundedBorder)
                    Button("添加") { addLibraryRoot(newLibraryRootPath) }
                        .controlSize(.small)
                        .disabled(newLibraryRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("选择目录…") { chooseLibraryFolder() }
                        .controlSize(.small)
                }

                Text("安全约束：仅只读检索、自动屏蔽密钥与越界链接（拦截 .. 路径穿越、目录外符号链接、.ssh/.git/.env/*.pem/*.key 等敏感文件）。")
                    .font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var familyUtilitySection: some View {
        GroupBox("家庭工具与情景（100% 本机存储）") {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Active Timers
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("进行中的计时器与提醒（\(activeTimers.count)）").font(.callout.bold())
                        Spacer()
                        if !activeTimers.isEmpty {
                            Button("全部取消", role: .destructive) {
                                Task {
                                    _ = try? await controller.familyTimerStore.cancel(labelOrID: nil)
                                    await reloadFamilyUtilities()
                                    summary = "已取消全部提醒"
                                }
                            }.controlSize(.mini)
                        }
                    }
                    if activeTimers.isEmpty {
                        Text("当前没有进行中的计时器或提醒。语音说「15 分钟后提醒我关火」即可创建。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(activeTimers) { timer in
                            HStack(spacing: 8) {
                                Text("「\(timer.label)」").font(.caption.bold())
                                Text("还剩 \(FamilyTimerStore.formatDuration(timer.remainingSeconds(at: Date())))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("取消", role: .destructive) {
                                    Task {
                                        _ = try? await controller.familyTimerStore.cancel(labelOrID: timer.id)
                                        await reloadFamilyUtilities()
                                    }
                                }.controlSize(.mini)
                            }
                        }
                    }
                }

                Divider()

                // 2. Shopping List & Memos
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("家庭清单与备忘录").font(.callout.bold())
                        Picker("列表", selection: $selectedFamilyList) {
                            ForEach(familyLists.isEmpty ? FamilyListStore.builtinListNames : familyLists, id: \.self) { name in
                                Text(name).tag(name)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                        .onChange(of: selectedFamilyList) {
                            Task { await reloadFamilyUtilities() }
                        }
                        Spacer()
                        if familyListItems.contains(where: \.completed) {
                            Button("清理已完成") {
                                Task {
                                    _ = try? await controller.familyListStore.clearCompleted(listName: selectedFamilyList)
                                    await reloadFamilyUtilities()
                                }
                            }.controlSize(.mini)
                        }
                    }

                    HStack(spacing: 6) {
                        TextField("添加条目（支持顿号/逗号/和分隔，如 牛奶、鸡蛋和纸巾）", text: $newListItemText)
                            .textFieldStyle(.roundedBorder)
                        Button("添加") {
                            let text = newListItemText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            Task {
                                _ = try? await controller.familyListStore.addItems(text, listName: selectedFamilyList)
                                newListItemText = ""
                                await reloadFamilyUtilities()
                            }
                        }.controlSize(.small)
                            .disabled(newListItemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if familyListItems.isEmpty {
                        Text("「\(selectedFamilyList)」目前是空的。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(familyListItems.prefix(25)) { item in
                            HStack(spacing: 8) {
                                Button {
                                    Task {
                                        _ = try? await controller.familyListStore.toggleCompleted(id: item.id)
                                        await reloadFamilyUtilities()
                                    }
                                } label: {
                                    Image(systemName: item.completed ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(item.completed ? Color.green : Color.secondary)
                                }.buttonStyle(.borderless)
                                Text(item.title)
                                    .font(.caption)
                                    .strikethrough(item.completed)
                                    .foregroundStyle(item.completed ? Color.secondary : Color.primary)
                                Spacer()
                                Button(role: .destructive) {
                                    Task {
                                        _ = try? await controller.familyListStore.remove(itemNameOrID: item.id, listName: item.listName)
                                        await reloadFamilyUtilities()
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Divider()

                // 3. Configurable Compound Scenes
                VStack(alignment: .leading, spacing: 6) {
                    Text("复合情景预设（\(familyScenes.count)）").font(.callout.bold())
                    Text("所有情景动作均经过统一执行策略与设备核验，高危步骤自动要求二次确认。")
                        .font(.caption2).foregroundStyle(.secondary)

                    ForEach(familyScenes) { scene in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("「\(scene.name)」")
                                    .font(.caption.bold())
                                Text(scene.actions.isEmpty
                                     ? "骨架模板（待配置动作）· 触发词：\(scene.triggers.joined(separator: " / "))"
                                     : scene.actions.map(\.displaySummary).joined(separator: " → "))
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("删除", role: .destructive) {
                                Task {
                                    _ = try? await controller.familySceneStore.remove(idOrName: scene.id)
                                    await reloadFamilyUtilities()
                                }
                            }.controlSize(.mini)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("新增 / 覆盖情景").font(.caption.bold())
                        HStack(spacing: 6) {
                            TextField("情景名（如 看电影、晚安）", text: $newSceneName)
                                .textFieldStyle(.roundedBorder)
                            TextField("语音触发词（逗号分隔，可选）", text: $newSceneTriggers)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack(spacing: 6) {
                            Picker("动作", selection: $newSceneActionKind) {
                                Text("关灯/开关").tag("home_off")
                                Text("开灯/开关").tag("home_on")
                                Text("调亮度").tag("home_brightness")
                                Text("暂停播放").tag("media_pause")
                                Text("设音量").tag("media_volume")
                                Text("设提醒(秒)").tag("timer")
                                Text("打开应用").tag("mac_open_app")
                            }.labelsHidden().frame(width: 108)
                            TextField("设备名 / 提醒标签 / 应用名", text: $newSceneActionTarget)
                                .textFieldStyle(.roundedBorder)
                            TextField("数值", text: $newSceneActionValue)
                                .textFieldStyle(.roundedBorder).frame(width: 58)
                            Button("加一步") { addDraftSceneAction() }.controlSize(.small)
                        }
                        if !draftSceneActions.isEmpty {
                            Text("已编排步骤：\(draftSceneActions.map(\.displaySummary).joined(separator: " → "))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        HStack {
                            if !draftSceneActions.isEmpty {
                                Button("清空步骤") { draftSceneActions = [] }.controlSize(.mini)
                            }
                            Spacer()
                            Button("保存情景") { saveNewFamilyScene() }
                                .controlSize(.small)
                                .disabled(newSceneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var visionSettingsSection: some View {
        GroupBox("视觉模型与数据去向（拍照识图 / 屏幕排障）") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("启用本地视觉模型（OpenAI 兼容多模态）", isOn: $localVisionEnabled)
                HStack(spacing: 8) {
                    TextField(LocalVisionSettings.defaultAddress, text: $localVisionAddress)
                        .textFieldStyle(.roundedBorder)
                    TextField(LocalVisionSettings.defaultModel, text: $localVisionModel)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 170)
                }
                .disabled(!localVisionEnabled)

                if dataPolicy != .local {
                    Toggle("混合 / 实时模式下优先使用本地视觉（避免图片上云）", isOn: $localVisionPreferLocal)
                        .font(.caption)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("• 推荐本机 Ollama 地址 \(LocalVisionSettings.defaultAddress)，模型 \(LocalVisionSettings.defaultModel)。")
                    Text("• 本地 Local 策略下严禁向任何公网地址发送图片；若未开启本地视觉，会返回温和中文提示。")
                    Text("• 混合 / 实时策略下，若已开启上方「允许云端识别所选应用窗口」，可按偏好在本地视觉与云端视觉之间路由。")
                    Text("• 每次识图仅记录路由与去向到审计台账，严禁将图片 base64 原文写入日志；儿童 / 访客禁止触发 Mac 截屏。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("保存视觉设置") { saveVisionSettingsOnly() }.controlSize(.small)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var wakeWordSection: some View {
        let engineState = controller.wakeWordEngine.state()
        let statusLabel = wakeWordEnabled ? engineState.badgeLabel : "已关闭（默认不开启麦克风）"
        let statusColor: Color = !wakeWordEnabled ? .secondary : (engineState == .suppressed ? .orange : .green)
        return GroupBox("客厅离线唤醒与卫星麦") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("启用客厅远场离线唤醒词", isOn: $wakeWordEnabled)
                    Spacer()
                    Text(statusLabel)
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("自定义唤醒词（逗号或顿号分隔）").font(.caption.bold())
                    TextField("嘿 Jarvis, 你好 Jarvis, 小贾, 贾维斯", text: $wakeWordsText)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("• 100% 本机离线检测，零云端上传。")
                    Text("• 默认关闭远场监听，启动时绝不私自开启麦克风；内置 16kHz 能量 VAD 与同音容错。")
                    Text("• 助手播报语音期间及播报结束后冷却窗口内自动丢弃麦克风输入，杜绝自唤醒。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("保存唤醒词设置") { saveWakeWordSettingsOnly() }.controlSize(.small)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var localServicesOpsSection: some View {
        GroupBox("7×24 本地三服务运维（LLM / ASR / TTS）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(controller.servicesSnapshot?.summaryLabel ?? "尚未检查本地三服务状态")
                        .font(.callout.bold())
                    Spacer()
                    Button("一键重检") {
                        Task { await controller.inspectLocalServices() }
                    }
                    .controlSize(.small)
                    .disabled(controller.inspectingServices)
                }
                if let snap = controller.servicesSnapshot {
                    Text("最近巡检：\(snap.checkedAt.formatted(date: .omitted, time: .standard))")
                        .font(.caption2).foregroundStyle(.secondary)
                    ForEach(snap.records) { rec in
                        HStack(alignment: .top, spacing: 8) {
                            Text(rec.service.shortName)
                                .font(.caption2.bold())
                                .frame(width: 34, alignment: .leading)
                            Text(rec.state.label)
                                .font(.caption2.bold())
                                .foregroundStyle(rec.state == .healthy ? Color.green : (rec.state == .disabled ? Color.secondary : Color.orange))
                                .frame(width: 42, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.detail).font(.caption).foregroundStyle(.secondary)
                                if let hint = rec.recoveryHint {
                                    Text(hint).font(.caption2).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    if let guidance = snap.degradedGuidance {
                        Text(guidance).font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("支持将本机 llama-server、whisper-server 与 Kokoro-FastAPI 通过 launchd 注册为开机自启与崩溃自拉起服务（强制绑定 127.0.0.1）。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var familyMembersSection: some View {
        GroupBox("家庭成员与权限（多台 iPhone 共享中枢）") {
            VStack(alignment: .leading, spacing: 8) {
                Text("为家里不同成员设置角色与记忆作用域。儿童 / 访客默认仅允许只读状态查询、问答、基础媒体、普通计时器与查看清单；敏感写操作、Mac 控制与清空记忆会被温和拦截。")
                    .font(.caption).foregroundStyle(.secondary)

                if familyMembers.isEmpty {
                    Text("尚未添加成员，默认以家长 / 主人身份运行。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(familyMembers) { member in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(member.name).font(.callout.bold())
                                    if controller.activeMember?.id == member.id {
                                        Text("当前使用中")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(Color.green.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                    Picker("角色", selection: Binding(
                                        get: { member.role },
                                        set: { nextRole in
                                            Task {
                                                if let updated = try? await controller.familyMemberStore.updateRole(id: member.id, role: nextRole) {
                                                    if controller.activeMember?.id == updated.id {
                                                        controller.setActiveMember(updated)
                                                    }
                                                    await reloadFamilyMembers()
                                                }
                                            }
                                        }
                                    )) {
                                        ForEach(FamilyRole.allCases, id: \.self) { role in
                                            Text(role.label).tag(role)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 112)
                                    Spacer()
                                    if controller.activeMember?.id != member.id {
                                        Button("设为当前") {
                                            controller.setActiveMember(member)
                                            memberName = member.name
                                            summary = "已切换当前成员为「\(member.name)」（\(member.role.shortLabel)）"
                                        }.controlSize(.mini)
                                    }
                                    Button("删除", role: .destructive) {
                                        Task {
                                            _ = try? await controller.familyMemberStore.remove(id: member.id)
                                            if controller.activeMember?.id == member.id {
                                                controller.setActiveMember(nil)
                                            }
                                            await reloadFamilyMembers()
                                        }
                                    }.controlSize(.mini)
                                }
                                HStack(spacing: 8) {
                                    Text("记忆作用域：\(member.effectiveMemoryScope().label)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if let dev = member.deviceIdentifier {
                                        Text("设备：\(dev)")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                if let pairing = controller.pairing {
                                    let payload = FamilyPairingPayload.make(pairing: pairing, member: member)
                                    Text("扫码配对载荷：\(payload.summaryLine)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            if member.id != familyMembers.last?.id {
                                Divider()
                            }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("新增家庭成员").font(.caption.bold())
                    HStack(spacing: 6) {
                        TextField("成员名称（如 爸爸、小朋友）", text: $newFamilyMemberName)
                            .textFieldStyle(.roundedBorder)
                        Picker("角色", selection: $newFamilyMemberRole) {
                            ForEach(FamilyRole.allCases, id: \.self) { role in
                                Text(role.label).tag(role)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 112)
                    }
                    HStack(spacing: 6) {
                        TextField("关联 iPhone 标识（可选）", text: $newFamilyMemberDevice)
                            .textFieldStyle(.roundedBorder)
                        TextField("记忆作用域（默认成员名，或 家庭）", text: $newFamilyMemberScope)
                            .textFieldStyle(.roundedBorder)
                        Button("添加") { addFamilyMember() }
                            .controlSize(.small)
                            .disabled(newFamilyMemberName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Text("安全承诺：成员扫码配对载荷仅含局域网/Tailnet 中枢地址与成员身份，严禁携带任何云端 API Key。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var auditLogSection: some View {
        GroupBox("数据与动作审计台账（本地有界 · 自动脱敏）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(auditStats.headline, systemImage: auditStats.cloudOutboundCount == 0 ? "checkmark.shield.fill" : "exclamationmark.shield")
                        .font(.callout.bold())
                        .foregroundStyle(auditStats.cloudOutboundCount == 0 ? Color.green : Color.orange)
                    Spacer()
                    Button("刷新") {
                        Task { await reloadAuditLogs() }
                    }.controlSize(.mini)
                    if auditStats.total > 0 {
                        Button("清空日志", role: .destructive) {
                            showClearAuditConfirm = true
                        }.controlSize(.mini)
                    }
                }

                Picker("筛选", selection: $auditFilter) {
                    ForEach(AuditFilter.allCases, id: \.self) { f in
                        Text(f.label).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: auditFilter) {
                    Task { await reloadAuditLogs() }
                }

                if auditEntries.isEmpty {
                    Text("当前筛选条件下暂无交互审计记录。")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(auditEntries.prefix(25)) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.timestamp.formatted(date: .omitted, time: .standard))
                                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    Text("\(item.memberName) · \(item.source.label)")
                                        .font(.caption2.bold())
                                    Text(item.route.label)
                                        .font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                                    Text(item.outbound.label)
                                        .font(.caption2)
                                        .foregroundStyle(item.outbound == .cloud ? Color.orange : Color.green)
                                    Spacer()
                                    Text("\(item.latencyMs) ms")
                                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Text(item.summary)
                                    .font(.caption)
                                    .lineLimit(2)
                                if !item.actionsExecuted.isEmpty {
                                    Text("执行：\(item.actionsExecuted.joined(separator: " / ")) · \(item.verified ? "已核验" : "告警")")
                                        .font(.caption2).foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            if item.id != auditEntries.prefix(25).last?.id {
                                Divider()
                            }
                        }
                    }
                }

                Text("最多保留最近 \(AuditLogStore.defaultMaxEntries) 条交互记录，自动抹除 sk-/Bearer/token 等敏感凭证，零公网外传。")
                    .font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }

    private var setupGuideReport: SetupGuide.Report {
        let activeRole = familyMembers.first?.role ?? .owner
        let haAddress = defaults.string(forKey: "jarvis.home.address")
            ?? defaults.string(forKey: "home.address")
            ?? ""
        let haDevices = controller.catalog?.devices.count ?? 0
        let snapshot = SetupGuide.Snapshot(
            dataPolicy: dataPolicy,
            allowLAN: allowLAN,
            compatibleEnabled: mode == .compatible,
            compatibleAddress: compatible.address,
            compatibleModel: compatible.model,
            cloudModelLabel: mode == .cloud ? model.label : nil,
            localASREnabled: asrDraft.mode == .externalOpenAICompatible,
            localASRAddress: asrDraft.address,
            localTTSEnabled: ttsDraft.mode == .externalOpenAICompatible,
            localTTSAddress: ttsDraft.address,
            realtimeEnabled: realtimeEnabled,
            homeAssistantAddress: haAddress,
            homeDeviceCount: haDevices,
            assistantName: personaAssistantName,
            memberCount: familyMembers.count,
            activeMemberRole: activeRole,
            libraryRootCount: libraryRoots.count,
            localVisionEnabled: localVisionEnabled,
            wakeWordEnabled: wakeWordEnabled
        )
        return SetupGuide.evaluate(snapshot)
    }

    private var setupGuideSection: some View {
        let report = setupGuideReport
        return GroupBox("首次上手向导 / 环境体检") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(report.summaryText)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("只读配置评估")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("下一步建议：\(report.nextStepTitle)")
                        .font(.caption.weight(.semibold))
                    Text(report.nextStepDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

                ForEach(report.checks) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Text(item.status.badge)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                item.status == .ready
                                    ? Color.green.opacity(0.16)
                                    : (item.status == .attention ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.14)),
                                in: Capsule()
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.title)：\(item.summary)")
                                .font(.caption)
                            if let hint = item.actionHint {
                                Text(hint)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Text("提示：如需检查本机端口（11434/11435/8080/8880）与应用签名状态，可在终端运行 Scripts/doctor.sh（纯只读、零副作用）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("家庭助手 · 大脑设置").font(.title2.bold())

                setupGuideSection

                dataPolicySection

                Picker("大脑模式", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) {
                    key = ""
                    compatible.key = ""
                    summary = ""
                }

                if mode == .compatible {
                    compatibleSection
                } else {
                    cloudSection
                }

                localSpeechSection

                visionSettingsSection

                wakeWordSection

                localServicesOpsSection

                personaSection

                familyMembersSection

                memoryGovernanceSection

                familyUtilitySection

                librarySearchSection

                auditLogSection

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

                if mode == .cloud {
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
                }
                if !summary.isEmpty { Text(summary).textSelection(.enabled) }
                HStack {
                    Button("使用本地模式") { useLocalMode() }.disabled(controller.busy)
                    if mode == .compatible {
                        Button("试连兼容服务") { probeCompatible() }
                    } else {
                        Button("试连文字与视觉") {
                            testing = true
                            Task {
                                defer { testing = false }
                                do {
                                    guard dataPolicy.allowsCloudModels else {
                                        throw Problem.message("当前为本地数据策略（Local），禁止向云端模型发起试连请求")
                                    }
                                    let brain = try load()
                                    summary = "正在测试三条模拟口令，不执行动作…"
                                    summary = try await brain.checkTools()
                                    if vision {
                                        do { summary += "\n" + (try await BrainSettings.checkVision(brain)) }
                                        catch { summary += "\n视觉试连失败 · " + error.localizedDescription }
                                    }
                                } catch { summary = error.localizedDescription }
                            }
                        }.disabled(!dataPolicy.allowsCloudModels)
                    }
                    Spacer()
                    Button("取消") { dismiss() }
                    Button("保存并启用") {
                        if mode == .compatible { applyCompatible() }
                        else { applyCloud() }
                    }.buttonStyle(.borderedProminent).disabled(controller.busy)
                }
            }.padding(24)
        }.frame(width: 580, height: 640).disabled(testing)
        .interactiveDismissDisabled(testing)
        .onAppear {
            libraryRoots = controller.librarySearchRoots
            guard defaults === UserDefaults.standard else { return }
            memberName = controller.memberName
            let vaultCfg = KnowledgeVaultConfig.load()
            vaultEnabled = vaultCfg.enabled
            vaultRootPath = vaultCfg.rootPath
            vaultReadSubdirs = vaultCfg.allowedReadSubdirs.joined(separator: ", ")
            vaultInboxSubdir = vaultCfg.inboxSubdir
            mcpServers = MCPServerConfig.loadAll()
            Task {
                await reloadMemories()
                await reloadFamilyUtilities()
                await reloadFamilyMembers()
                await reloadAuditLogs()
            }
        }
        .alert("确认清空全部记忆？", isPresented: $showClearMemoryConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空全部", role: .destructive) {
                Task {
                    try? await controller.memoryStore.clearAll()
                    await controller.realtimeHub.reloadExtensionContext()
                    await reloadMemories()
                    editingMemoryID = nil
                    summary = "已清空本机全部长期记忆"
                }
            }
        } message: {
            Text("此操作会删除本机保存的所有家庭与个人长期记忆，且无法恢复。")
        }
        .alert("确认清空审计日志？", isPresented: $showClearAuditConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空日志", role: .destructive) {
                Task {
                    try? await controller.auditLogStore.clearAll()
                    await reloadAuditLogs()
                    summary = "已清空本机审计台账"
                }
            }
        } message: {
            Text("此操作会清除本机保存的交互与动作审计记录，且无法恢复。")
        }
    }
}
