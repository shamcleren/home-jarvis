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
    static let allowRemoteInLocalPreference = DataPolicy.allowRemoteInLocalPreferenceKey

    static func savedDataPolicy(_ defaults: UserDefaults) -> DataPolicy? {
        defaults.string(forKey: dataPolicyPreference).flatMap(DataPolicy.init(rawValue:))
    }

    static func allowLAN(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: allowLANPreference)
    }

    static func savedAllowRemoteInLocal(_ defaults: UserDefaults) -> Bool? {
        defaults.object(forKey: allowRemoteInLocalPreference) as? Bool
    }

    static func saveAllowRemoteInLocal(_ allow: Bool, to defaults: UserDefaults) {
        defaults.set(allow, forKey: allowRemoteInLocalPreference)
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

    static func syncDraftForPolicyChange(
        _ policy: DataPolicy,
        mode: inout BrainPanel.Mode,
        realtimeEnabled: inout Bool
    ) {
        switch policy {
        case .local:
            mode = .compatible
            realtimeEnabled = false
        case .hybrid:
            realtimeEnabled = false
        case .realtime:
            mode = .cloud
            realtimeEnabled = true
        }
    }

    static func validateRealtimeOpenAIKey(
        effectiveRealtime: Bool,
        openAIKey: String
    ) throws {
        guard !effectiveRealtime || !openAIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("还没有保存 OpenAI 密钥，无法开启实时语音对话。请先选择 OpenAI 模型并保存密钥，或先取消勾选「启用实时语音对话」。")
        }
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
            case .compatible: "本地模型"
            }
        }
    }

    let controller: Controller
    let defaults: UserDefaults
    let credentialStore: CompatibleSettings.CredentialStore
    let speechCredentialStore: LocalSpeechSettings.CredentialStore

    @Environment(\.dismiss) private var dismiss

    // Conversational settings bar state
    @State private var chatCommand = ""
    @State private var chatFeedback: (ok: Bool, text: String)?
    @State private var runningChatCommand = false
    @FocusState private var chatFocused: Bool

    // Core settings state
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

    // Persona & voice
    @State private var personaStyle: PersonaStyle
    @State private var personaAssistantName: String
    @State private var personaUserTitle: String
    @State private var personaCustomTrait: String

    // Progressive disclosure toggles (all collapsed by default for visual calm)
    @State private var showAdvanced = false
    @State private var showHomeSheet = false

    // Advanced & governance state
    @State private var memberName = ""
    @State private var memories = [MemoryItem]()
    @State private var memoryFilterQuery = ""
    @State private var memoryScopeFilter = "all"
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
    @State private var newMCPMode = 0
    @State private var newMCPEndpoint = ""
    @State private var newMCPAllowTools = ""
    @State private var newMCPReadOnly = true
    @State private var familyMembers = [FamilyMember]()
    @State private var pairingMemberForQR: FamilyMember?
    @State private var newFamilyMemberName = ""
    @State private var newFamilyMemberRole: FamilyRole = .member
    @State private var newFamilyMemberDevice = ""
    @State private var newFamilyMemberScope = ""
    @State private var auditFilter: AuditFilter = .all
    @State private var auditEntries = [AuditLogEntry]()
    @State private var auditStats = AuditSummaryStats(total: 0, cloudOutboundCount: 0, localOnlyCount: 0, deviceChangeCount: 0)
    @State private var showClearAuditConfirm = false
    @State private var localVisionEnabled: Bool
    @State private var localVisionAddress: String
    @State private var localVisionModel: String
    @State private var localVisionPreferLocal: Bool
    @State private var wakeWordEnabled: Bool
    @State private var wakeWordsText: String
    // Camera gateway ("eye") & HA speaker announce ("mouth") optional advanced settings
    @State private var cameraGatewayAddress: String
    @State private var cameraGatewayKey = ""
    @State private var cameraBindings: [CameraBinding]
    @State private var discoveredCameraStreams = [String]()
    @State private var newCameraAlias = ""
    @State private var newCameraStream = ""
    @State private var newCameraRoom = ""
    @State private var newCameraPrivacyZone = false
    @State private var newCameraHAEntity = ""
    @State private var newCameraPrivacySwitch = ""
    @State private var newCameraPrivacySwitchMeansOn = true
    @State private var defaultAnnouncementSpeakerID: String
    @State private var quietHoursEnabled: Bool
    @State private var quietHoursStart: Int
    @State private var quietHoursEnd: Int
    @State private var cameraOrSpeakerBusy = false
    // Optional image generation settings (cloud model + quality + optional local OpenAI-compatible endpoint)
    @State private var imageCloudModel: String
    @State private var imageDefaultQuality: String
    @State private var imageLocalAddress: String
    @State private var imageLocalModel: String
    @State private var imagePreferLocal: Bool
    @State private var canvasDefaultMode: MacCanvasDisplayMode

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
        let savedCamAddr = defaults === UserDefaults.standard
            ? controller.cameraGatewayAddress
            : CameraSettings.loadGatewayAddress(from: defaults)
        let savedCamBindings = defaults === UserDefaults.standard
            ? controller.cameraBindings
            : CameraSettings.loadBindings(from: defaults)
        let savedSpeakerID = defaults === UserDefaults.standard
            ? controller.defaultAnnouncementSpeakerEntityID
            : SpeakerAnnouncementSettings.loadDefaultEntityID(from: defaults)
        let savedQuiet = defaults === UserDefaults.standard
            ? controller.announcementQuietHours
            : SpeakerAnnouncementSettings.loadQuietHours(from: defaults)
        let savedImageGen = defaults === UserDefaults.standard
            ? controller.imageGenerationSettings
            : ImageGenerationSettings.load(from: defaults)
        let savedCanvasMode = defaults === UserDefaults.standard
            ? controller.canvasDefaultMode
            : MacCanvasDisplayMode.load(from: defaults)
        _cameraGatewayAddress = State(initialValue: savedCamAddr)
        _cameraBindings = State(initialValue: savedCamBindings)
        _defaultAnnouncementSpeakerID = State(initialValue: savedSpeakerID)
        _quietHoursEnabled = State(initialValue: savedQuiet.enabled)
        _quietHoursStart = State(initialValue: savedQuiet.startHour)
        _quietHoursEnd = State(initialValue: savedQuiet.endHour)
        _imageCloudModel = State(initialValue: savedImageGen.cloudModel)
        _imageDefaultQuality = State(initialValue: savedImageGen.defaultQuality)
        _imageLocalAddress = State(initialValue: savedImageGen.localAddress)
        _imageLocalModel = State(initialValue: savedImageGen.localModel)
        _imagePreferLocal = State(initialValue: savedImageGen.preferLocal)
        _canvasDefaultMode = State(initialValue: savedCanvasMode)
    }

    // MARK: - Computed Helpers & Synchronization

    private var draftPersona: AssistantPersona {
        AssistantPersona(
            style: personaStyle,
            assistantName: personaAssistantName,
            userTitle: personaUserTitle,
            customTrait: personaCustomTrait
        )
    }

    private var quickConfigChips: [String] {
        [
            "查看当前配置",
            dataPolicy == .local ? "切到混合模式" : "切到纯本地模式",
            personaStyle == .butler ? "换成温暖家人" : "换成温柔管家",
            wakeWordEnabled ? "静音唤醒词" : "开启唤醒词"
        ]
    }

    private var statusBadgeText: String {
        let policyText: String = switch dataPolicy {
        case .local: "仅本地"
        case .hybrid: "混合"
        case .realtime: "实时语音"
        }
        return "\(policyText) · \(controller.activeModelLabel)"
    }

    private var policyOneLiner: String {
        switch dataPolicy {
        case .local: "全部在本机运行，不上传对话与音频"
        case .hybrid: "优先本地，按需连接云端模型"
        case .realtime: "支持低延迟云端实时语音对话"
        }
    }

    private var selectedVoicePresetID: String {
        if ttsDraft.mode == .appleSystem { return LocalTTSPreset.appleSystem.id }
        if let matched = LocalTTSPreset.all.first(where: { !$0.usesAppleSystem && $0.voice == ttsDraft.voice }) {
            return matched.id
        }
        return LocalTTSPreset.kokoroXiaoxiao.id
    }

    private func voicePresetShortLabel(_ preset: LocalTTSPreset) -> String {
        switch preset.id {
        case LocalTTSPreset.kokoroXiaoxiao.id: "晓晓女声（推荐）"
        case LocalTTSPreset.kokoroYunxi.id: "云希男声"
        case LocalTTSPreset.cosyVoice2.id: "自然口语女声"
        case LocalTTSPreset.qwen3TTSMLX.id: "本地暖声"
        case LocalTTSPreset.appleSystem.id: "系统语音"
        default: preset.title
        }
    }

    private func syncFromController() {
        dataPolicy = controller.dataPolicy
        allowLAN = controller.allowLAN
        if controller.compatibleBrain != nil {
            mode = .compatible
        } else if controller.brain != nil || controller.realtimeEnabled {
            mode = .cloud
        }
        realtimeEnabled = controller.realtimeEnabled
        realtimeModel = controller.realtimeModel
        realtimeVoice = controller.realtimeVoice
        personaStyle = controller.persona.style
        personaAssistantName = controller.persona.assistantName
        personaUserTitle = controller.persona.userTitle
        personaCustomTrait = controller.persona.customTrait
        wakeWordEnabled = controller.wakeWordConfig.enabled
        wakeWordsText = controller.wakeWordConfig.wakeWords.joined(separator: ", ")
        localVisionEnabled = controller.visionSettings.enabled
        localVisionAddress = controller.visionSettings.address
        localVisionModel = controller.visionSettings.model
        localVisionPreferLocal = controller.visionSettings.preferLocal
        cameraGatewayAddress = controller.cameraGatewayAddress
        cameraBindings = controller.cameraBindings
        defaultAnnouncementSpeakerID = controller.defaultAnnouncementSpeakerEntityID
        quietHoursEnabled = controller.announcementQuietHours.enabled
        quietHoursStart = controller.announcementQuietHours.startHour
        quietHoursEnd = controller.announcementQuietHours.endHour
        imageCloudModel = controller.imageGenerationSettings.cloudModel
        imageDefaultQuality = controller.imageGenerationSettings.defaultQuality
        imageLocalAddress = controller.imageGenerationSettings.localAddress
        imageLocalModel = controller.imageGenerationSettings.localModel
        imagePreferLocal = controller.imageGenerationSettings.preferLocal
        canvasDefaultMode = controller.canvasDefaultMode
        asrDraft = LocalSpeechSettings.ASRDraft(from: LocalSpeechSettings.savedASR(in: defaults))
        ttsDraft = LocalSpeechSettings.TTSDraft(from: LocalSpeechSettings.savedTTS(in: defaults))
        Task {
            await reloadFamilyMembers()
            await reloadFamilyUtilities()
            await reloadAuditLogs()
        }
    }

    private func runChatCommand(_ raw: String? = nil) {
        let text = (raw ?? chatCommand).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !runningChatCommand else { return }
        if raw == nil { chatCommand = "" }
        runningChatCommand = true
        Task {
            defer { runningChatCommand = false }
            let result = await controller.applyConversationalConfig(
                text,
                source: .mac,
                speechStore: speechCredentialStore
            )
            chatFeedback = (result.ok, result.reply)
            syncFromController()
        }
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    brainCard
                    voiceAndPersonaCard
                    homeAndScenesCard
                    advancedDisclosureSection
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }

            Divider()

            footerBar
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
        }
        .frame(width: 540, height: 610)
        .disabled(testing)
        .interactiveDismissDisabled(testing)
        .sheet(isPresented: $showHomeSheet) { HomePanel(controller: controller) }
        .sheet(item: $pairingMemberForQR) { member in
            VStack(spacing: 12) {
                Text("为「\(member.name)」配对 iPhone").font(.title3.bold())
                if let qr = controller.qr(forMember: member.name) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 216, height: 216)
                        .padding(12)
                        .background(.white)
                }
                if let pair = controller.pairingPayload(forMember: member.name) {
                    Text(FamilyPairingPayload.make(pairing: pair, member: member).summaryLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Text("扫码后该 iPhone 连接时将自动识别为「\(member.name)（\(member.role.shortLabel)）」，配对码不含任何云端 API Key。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button("关闭") { pairingMemberForQR = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(24)
        }
        .onChange(of: controller.configRevision) {
            syncFromController()
        }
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
                    summary = "已清空全部长期记忆"
                }
            }
        } message: {
            Text("将删除本机保存的所有长期记忆，且无法恢复。")
        }
        .alert("确认清空审计日志？", isPresented: $showClearAuditConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空日志", role: .destructive) {
                Task {
                    try? await controller.auditLogStore.clearAll()
                    await reloadAuditLogs()
                    summary = "已清空审计日志"
                }
            }
        } message: {
            Text("将清除本机保存的交互与操作记录，且无法恢复。")
        }
    }

    // MARK: - Top Conversational Settings Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text("设置")
                    .font(.title2.weight(.semibold))
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(dataPolicy == .local ? Color.green : Color.accentColor)
                        .frame(width: 7, height: 7)
                    Text(statusBadgeText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: Capsule())
            }

            // Conversational-first command bar
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.tint)
                TextField("告诉 Jarvis 你想改什么…", text: $chatCommand)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($chatFocused)
                    .onSubmit { runChatCommand() }
                if runningChatCommand {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button { runChatCommand() } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(chatCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary.opacity(0.45) : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(chatCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("发送设置指令")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(chatFocused ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.12), lineWidth: 1)
            )

            // 4 ultra-clean quick chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickConfigChips, id: \.self) { chip in
                        Button {
                            runChatCommand(chip)
                        } label: {
                            Text(chip)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(runningChatCommand)
                    }
                }
            }

            if let feedback = chatFeedback {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(feedback.ok ? Color.green : Color.orange)
                        .padding(.top, 1)
                    Text(feedback.text)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        chatFeedback = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    (feedback.ok ? Color.green : Color.orange).opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
        }
    }

    // MARK: - Core Card 1: Running Mode & Brain

    private var brainCard: some View {
        settingsCard(title: "运行与大脑", symbol: "cpu") {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text("运行模式").font(.callout)
                    Spacer()
                    Picker("", selection: $dataPolicy) {
                        Text("仅本地").tag(DataPolicy.local)
                        Text("混合").tag(DataPolicy.hybrid)
                        Text("实时语音").tag(DataPolicy.realtime)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    .onChange(of: dataPolicy) {
                        BrainSettings.syncDraftForPolicyChange(
                            dataPolicy,
                            mode: &mode,
                            realtimeEnabled: &realtimeEnabled
                        )
                        summary = ""
                    }
                }
                Text(policyOneLiner)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                HStack {
                    Text("大脑来源").font(.callout)
                    Spacer()
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 200)
                    .onChange(of: mode) {
                        key = ""
                        compatible.key = ""
                        summary = ""
                    }
                }

                if mode == .compatible {
                    HStack(spacing: 8) {
                        Text("当前模型").font(.callout)
                        Spacer()
                        TextField("例如 gemma4:12b", text: $compatible.model)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                        Button("发现") { discoverCompatibleModels() }
                            .controlSize(.small)
                        if !compatible.discoveredModels.isEmpty {
                            Menu("\(compatible.discoveredModels.count) 个") {
                                ForEach(compatible.discoveredModels, id: \.self) { name in
                                    Button(name) { compatible.model = name }
                                }
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }
                } else {
                    HStack {
                        Text("日常模型").font(.callout)
                        Spacer()
                        Picker("", selection: $model) {
                            ForEach(CloudModel.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                        .onChange(of: model) { visualModel = model.visualDefault }
                    }

                    HStack {
                        Text("视觉模型").font(.callout)
                        Spacer()
                        Picker("", selection: $visualModel) {
                            ForEach(model.visualOptions, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                    }

                    HStack {
                        Text("密钥").font(.callout)
                        Spacer()
                        SecureField("已保存可留空", text: $key)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 190)
                    }

                    if dataPolicy.allowsRealtimeCloud {
                        Toggle("启用实时语音对话", isOn: $realtimeEnabled)
                            .controlSize(.small)
                        if realtimeEnabled {
                            HStack {
                                Text("实时模型").font(.callout)
                                Spacer()
                                Picker("", selection: $realtimeModel) {
                                    ForEach(RealtimeModel.allCases, id: \.self) { Text($0.label).tag($0) }
                                }
                                .labelsHidden()
                                .frame(width: 190)
                            }
                            HStack {
                                Text("实时音色").font(.callout)
                                Spacer()
                                Picker("", selection: $realtimeVoice) {
                                    ForEach(RealtimeVoice.allCases, id: \.self) { Text($0.label).tag($0) }
                                }
                                .labelsHidden()
                                .frame(width: 190)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Core Card 2: Voice & Persona

    private var voiceAndPersonaCard: some View {
        settingsCard(title: "语音与人设", symbol: "waveform") {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("助手名字").font(.caption).foregroundStyle(.secondary)
                        TextField("贾维斯", text: $personaAssistantName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { savePersonaOnly() }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("怎么称呼你").font(.caption).foregroundStyle(.secondary)
                        TextField("留空自动称呼", text: $personaUserTitle)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { savePersonaOnly() }
                    }
                }

                HStack {
                    Text("说话风格").font(.callout)
                    Spacer()
                    Picker("", selection: $personaStyle) {
                        ForEach(PersonaStyle.allCases, id: \.self) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    .onChange(of: personaStyle) { savePersonaOnly(silent: true) }
                }

                HStack {
                    Text("播报音色").font(.callout)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { selectedVoicePresetID },
                        set: { nextID in
                            guard let preset = LocalTTSPreset.all.first(where: { $0.id == nextID }) else { return }
                            ttsDraft.applyPreset(preset)
                            try? saveLocalSpeech(policy: dataPolicy, allowLAN: allowLAN)
                            summary = "播报音色已切到\(voicePresetShortLabel(preset))"
                        }
                    )) {
                        ForEach(LocalTTSPreset.all) { preset in
                            Text(voicePresetShortLabel(preset)).tag(preset.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("离线唤醒词", isOn: $wakeWordEnabled)
                        .controlSize(.small)
                        .onChange(of: wakeWordEnabled) { saveWakeWordSettingsOnly(silent: true) }
                    Text("监听状态：\(controller.wakeWordListener.statusText)")
                        .font(.caption2)
                        .foregroundStyle(controller.wakeWordListener.isListening ? Color.green : Color.secondary)
                }

                HStack {
                    Text("操作确认").font(.callout)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { controller.confirmationMode },
                        set: { next in
                            controller.confirmationMode = next
                            ExecutionPolicy.saveConfirmationMode(next, in: defaults)
                            controller.configRevision &+= 1
                        }
                    )) {
                        ForEach(ExecutionConfirmationMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }
            }
        }
    }

    // MARK: - Core Card 3: Home & Scenes

    private var homeAndScenesCard: some View {
        settingsCard(title: "家居与情景", symbol: "house") {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("智能家居连接").font(.callout)
                        Text(controller.hub == nil ? "未连接 Home Assistant" : controller.catalogNotice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("管理家居…") { showHomeSheet = true }
                        .controlSize(.small)
                }

                Divider()

                HStack {
                    Text("复合情景").font(.callout)
                    Spacer()
                    Text("\(familyScenes.count) 个已就绪")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("本地视觉识图", isOn: $localVisionEnabled)
                    .controlSize(.small)
                    .onChange(of: localVisionEnabled) { saveVisionSettingsOnly(silent: true) }
            }
        }
    }

    // MARK: - Progressive Disclosure: Advanced Settings (Collapsed by Default)

    private var advancedDisclosureSection: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                setupAndHealthDisclosure
                serviceEndpointsDisclosure
                cameraAndSpeakerDisclosure
                imageGenerationDisclosure
                householdDataDisclosure
                extensionsDisclosure
                auditLogDisclosure
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("高级设置")
                    .font(.callout.weight(.medium))
                Text("服务参数 · 记忆与成员 · 目录扩展 · 审计")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var setupAndHealthDisclosure: some View {
        let report = setupGuideReport
        return DisclosureGroup("环境体检与本地服务（\(report.summaryText)）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(report.nextStepTitle).font(.caption.weight(.semibold))
                    Spacer()
                    Button {
                        Task { await controller.inspectLocalServices() }
                    } label: {
                        if controller.inspectingServices {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("检测本地服务", systemImage: "stethoscope")
                        }
                    }
                    .controlSize(.small)
                    .disabled(controller.inspectingServices)
                }

                ForEach(report.checks) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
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
                        Text("\(item.title)：\(item.summary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let snap = controller.servicesSnapshot {
                    Divider()
                    ForEach(snap.records) { rec in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(rec.state == .healthy ? Color.green : (rec.state == .down ? Color.red : Color.orange))
                                .frame(width: 7, height: 7)
                            Text("\(rec.service.displayName) · \(rec.state.label)")
                                .font(.caption.weight(.medium))
                            Text(rec.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var serviceEndpointsDisclosure: some View {
        let hasSavedForCurrent = CompatibleSettings.hasSavedKey(for: compatible.address, in: defaults)
        let reusingSavedKey = hasSavedForCurrent && !compatible.clearSavedKey
        return DisclosureGroup("服务地址与语音细项") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("允许局域网设备提供模型与语音服务", isOn: $allowLAN)
                    .controlSize(.small)

                if mode == .compatible {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本地模型服务地址").font(.caption.weight(.semibold))
                        TextField(CompatibleSettings.defaultAddress, text: compatibleAddressBinding)
                            .textFieldStyle(.roundedBorder)
                        SecureField(reusingSavedKey ? "留空沿用已保存密钥" : "可选访问密钥", text: compatibleKeyBinding)
                            .textFieldStyle(.roundedBorder)
                        if reusingSavedKey {
                            Button("清除已保存密钥", role: .destructive) {
                                compatible.markClearSavedKey()
                                summary = "已标记清除密钥，点「保存并启用」生效"
                            }
                            .controlSize(.mini)
                        }
                    }
                } else {
                    Toggle("允许云端识别应用窗口", isOn: $vision)
                        .controlSize(.small)
                    HStack(spacing: 8) {
                        Text("每日额度上限").font(.caption)
                        TextField("Gemini", value: $geminiLimit, format: .number).frame(width: 74)
                        Text("Gemini").font(.caption).foregroundStyle(.secondary)
                        TextField("OpenAI", value: $openAILimit, format: .number).frame(width: 74)
                        Text("OpenAI").font(.caption).foregroundStyle(.secondary)
                    }
                    .textFieldStyle(.roundedBorder)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("语音识别").font(.caption.weight(.semibold))
                        Spacer()
                        Picker("", selection: $asrDraft.mode) {
                            ForEach(LocalSpeechSettings.ASRMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                        Button("测试") { probeASR() }.controlSize(.mini)
                    }
                    if asrDraft.mode == .externalOpenAICompatible {
                        HStack(spacing: 6) {
                            TextField("识别服务地址", text: Binding(get: { asrDraft.address }, set: { asrDraft.updateAddress($0) }))
                            TextField("模型", text: $asrDraft.model).frame(width: 110)
                        }
                        .textFieldStyle(.roundedBorder)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("语音播报").font(.caption.weight(.semibold))
                        Spacer()
                        Picker("", selection: $ttsDraft.mode) {
                            ForEach(LocalSpeechSettings.TTSMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                        Button("测试") { probeTTS() }.controlSize(.mini)
                    }
                    if ttsDraft.mode == .externalOpenAICompatible {
                        HStack(spacing: 6) {
                            TextField("播报服务地址", text: Binding(get: { ttsDraft.address }, set: { ttsDraft.updateAddress($0) }))
                            TextField("音色", text: $ttsDraft.voice).frame(width: 110)
                        }
                        .textFieldStyle(.roundedBorder)
                        HStack(spacing: 8) {
                            Text("语速 \(String(format: "%.1fx", ttsDraft.speed))").font(.caption)
                            Slider(value: $ttsDraft.speed, in: 0.5...1.8, step: 0.1)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("唤醒词词表（逗号分隔）").font(.caption.weight(.semibold))
                    HStack(spacing: 6) {
                        TextField("贾维斯, 嘿贾维斯", text: $wakeWordsText)
                            .textFieldStyle(.roundedBorder)
                        Button("应用") { saveWakeWordSettingsOnly() }.controlSize(.small)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("补充性格说明（可选）").font(.caption.weight(.semibold))
                    HStack(spacing: 6) {
                        TextField("例如：少客套，直接报结果", text: $personaCustomTrait)
                            .textFieldStyle(.roundedBorder)
                        Button("应用") { savePersonaOnly() }.controlSize(.small)
                    }
                }

                if localVisionEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本地视觉模型").font(.caption.weight(.semibold))
                        HStack(spacing: 6) {
                            TextField("视觉服务地址", text: $localVisionAddress)
                            TextField("模型名", text: $localVisionModel).frame(width: 130)
                            Button("应用") { saveVisionSettingsOnly() }.controlSize(.small)
                        }
                        .textFieldStyle(.roundedBorder)
                        Toggle("拍照优先走本地视觉", isOn: $localVisionPreferLocal)
                            .controlSize(.small)
                            .onChange(of: localVisionPreferLocal) { saveVisionSettingsOnly(silent: true) }
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var imageGenerationDisclosure: some View {
        let localActive = !imageLocalAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let resolvedModel = imageCloudModel.isEmpty ? ImageGenerationSettings.defaultCloudModel : imageCloudModel
        let tag = localActive ? "已配本地端点" : "云端 \(resolvedModel) · 画质 \(imageDefaultQuality)"
        return DisclosureGroup("图像生成（可选 · \(tag)）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("云端画图模型").font(.caption.weight(.semibold))
                    TextField(ImageGenerationSettings.defaultCloudModel, text: $imageCloudModel)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 170)
                    Menu("预设") {
                        ForEach(ImageGenerationSettings.supportedCloudModels, id: \.self) { model in
                            Button(model) {
                                imageCloudModel = model
                                saveImageGenerationSettingsOnly()
                            }
                        }
                    }
                    .controlSize(.small)
                    Spacer()
                    Button("应用") { saveImageGenerationSettingsOnly() }
                        .controlSize(.small)
                }
                HStack(spacing: 8) {
                    Text("默认画质档位").font(.caption.weight(.semibold))
                    Picker("默认画质", selection: $imageDefaultQuality) {
                        Text("低 (low)").tag("low")
                        Text("中 (medium)").tag("medium")
                        Text("高 (high)").tag("high")
                        Text("自动 (auto)").tag("auto")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: imageDefaultQuality) { saveImageGenerationSettingsOnly(silent: true) }
                }
                Text("复用已有 OpenAI 密钥，仅在混合/实时模式下启用；仅本地模式绝不静默上云。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("本地 OpenAI 兼容图像端点（可选，留空禁用）").font(.caption.weight(.semibold))
                    HStack(spacing: 6) {
                        TextField("http://127.0.0.1:8188/v1", text: $imageLocalAddress)
                        TextField("模型名（可选）", text: $imageLocalModel).frame(width: 130)
                    }
                    .textFieldStyle(.roundedBorder)
                    Toggle("混合模式下优先使用本地画图端点", isOn: $imagePreferLocal)
                        .controlSize(.small)
                        .onChange(of: imagePreferLocal) { saveImageGenerationSettingsOnly(silent: true) }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Mac 画板默认模式").font(.caption.weight(.semibold))
                        Picker("Mac 画板默认模式", selection: $canvasDefaultMode) {
                            Text("卡片画板").tag(MacCanvasDisplayMode.card)
                            Text("全局透明叠加").tag(MacCanvasDisplayMode.transparentOverlay)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .onChange(of: canvasDefaultMode) { _, nextMode in
                            controller.updateCanvasDefaultMode(nextMode, defaults: defaults)
                            summary = "已将 Mac 画板默认模式设为「\(nextMode.label)」"
                        }
                    }
                    Text("卡片模式适合展示 AI 生图与投屏；全局透明模式可直接在任意窗口上方涂鸦批注，支持一键鼠标穿透与 Esc 退出。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var cameraAndSpeakerDisclosure: some View {
        let speakers = controller.effectiveHomeBindings.filter(\.isMediaPlayer)
        return DisclosureGroup("摄像头与音箱播报（可选 · \(cameraBindings.count) 摄像头 · \(speakers.count) 音箱）") {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Generic go2rtc / HA Camera Gateway ("Eye")
                VStack(alignment: .leading, spacing: 6) {
                    Text("摄像头网关（go2rtc / HA，留空即禁用）").font(.caption.weight(.semibold))
                    HStack(spacing: 6) {
                        TextField("http://homeassistant.local:1984", text: $cameraGatewayAddress)
                            .textFieldStyle(.roundedBorder)
                        Button("保存") { saveCameraGatewayOnly() }
                            .controlSize(.small)
                        Button("发现流") { discoverCameraStreams() }
                            .controlSize(.small)
                            .disabled(cameraOrSpeakerBusy || cameraGatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    SecureField("可选网关凭证（Bearer 或 user:pass，留空不变）", text: $cameraGatewayKey)
                        .textFieldStyle(.roundedBorder)

                    if !discoveredCameraStreams.isEmpty {
                        Menu("选择发现的流（\(discoveredCameraStreams.count)）") {
                            ForEach(discoveredCameraStreams, id: \.self) { stream in
                                Button(stream) {
                                    newCameraStream = stream
                                    if newCameraAlias.isEmpty { newCameraAlias = stream }
                                }
                            }
                        }
                        .controlSize(.mini)
                    }

                    ForEach($cameraBindings) { $cam in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(cam.alias).font(.caption.weight(.medium))
                                Text(cam.streamName.isEmpty ? (cam.haCameraEntityID ?? "") : cam.streamName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Toggle("隐私区", isOn: $cam.privacyZone)
                                    .toggleStyle(.checkbox)
                                    .controlSize(.mini)
                                    .onChange(of: cam.privacyZone) { persistCameraBindings() }
                                Button("测试抓拍") { probeCamera(cam) }
                                    .controlSize(.mini)
                                    .disabled(cameraOrSpeakerBusy)
                                Button(role: .destructive) {
                                    cameraBindings.removeAll { $0.id == cam.id }
                                    persistCameraBindings()
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                            }
                            if let priv = cam.privacySwitchEntityID, !priv.isEmpty {
                                Text("隐私/开关联动：\(priv)（\(cam.privacySwitchMeansCameraOn ? "off=遮蔽拒拍" : "on=遮蔽拒拍")）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            TextField("别名（如 客厅摄像头）", text: $newCameraAlias)
                            TextField("流名（如 living_room）", text: $newCameraStream)
                            TextField("房间", text: $newCameraRoom).frame(width: 68)
                        }
                        .textFieldStyle(.roundedBorder)
                        HStack(spacing: 6) {
                            TextField("可选 HA camera.xxx", text: $newCameraHAEntity)
                            TextField("可选隐私/电源 switch.xxx", text: $newCameraPrivacySwitch)
                        }
                        .textFieldStyle(.roundedBorder)
                        HStack(spacing: 8) {
                            Toggle("隐私区", isOn: $newCameraPrivacyZone).controlSize(.mini)
                            Toggle("开关 off=遮蔽/休眠", isOn: $newCameraPrivacySwitchMeansOn).controlSize(.mini)
                            Spacer()
                            Button("添加摄像头") { addCameraBinding() }
                                .controlSize(.small)
                                .disabled(newCameraAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }

                Divider()

                // 2. HA media_player Hi-Fi Announcement ("Mouth")
                VStack(alignment: .leading, spacing: 6) {
                    Text("音箱高保真播报（HomePod / HA media_player）").font(.caption.weight(.semibold))
                    HStack(spacing: 6) {
                        Text("默认播报音箱").font(.caption)
                        Picker("", selection: $defaultAnnouncementSpeakerID) {
                            Text("自动（单音箱时默认）").tag("")
                            ForEach(speakers, id: \.entity) { sp in
                                Text("\(sp.name) · \(sp.entity)").tag(sp.entity)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: defaultAnnouncementSpeakerID) {
                            controller.updateDefaultAnnouncementSpeaker(defaultAnnouncementSpeakerID, defaults: defaults)
                        }
                        Button("测试播报") { testAnnouncementSpeaker() }
                            .controlSize(.small)
                            .disabled(cameraOrSpeakerBusy || speakers.isEmpty || controller.hub == nil)
                    }
                    HStack(spacing: 8) {
                        Toggle("夜间静默需确认", isOn: $quietHoursEnabled)
                            .controlSize(.small)
                            .onChange(of: quietHoursEnabled) { saveQuietHoursOnly() }
                        if quietHoursEnabled {
                            Picker("起", selection: $quietHoursStart) {
                                ForEach(0..<24, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(h) }
                            }
                            .frame(width: 82)
                            .onChange(of: quietHoursStart) { saveQuietHoursOnly() }
                            Text("至").font(.caption)
                            Picker("止", selection: $quietHoursEnd) {
                                ForEach(0..<24, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(h) }
                            }
                            .frame(width: 82)
                            .onChange(of: quietHoursEnd) { saveQuietHoursOnly() }
                        }
                    }
                    if speakers.isEmpty {
                        Text("连接 Home Assistant 并同步设备后，已接入的 HomePod、小爱音箱等 media_player 会自动出现在此处。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var householdDataDisclosure: some View {
        DisclosureGroup("记忆、家庭成员与情景（\(memories.count) 记忆 · \(familyMembers.count) 成员 · \(familyScenes.count) 情景）") {
            VStack(alignment: .leading, spacing: 12) {
                // Memory quick governance
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("长期记忆").font(.caption.weight(.semibold))
                        Spacer()
                        if !memories.isEmpty {
                            Button("清空", role: .destructive) { showClearMemoryConfirm = true }
                                .controlSize(.mini)
                        }
                    }
                    HStack(spacing: 6) {
                        TextField(editingMemoryID == nil ? "新增一条偏好或家庭事实…" : "编辑选中记忆…", text: $draftMemoryFact)
                            .textFieldStyle(.roundedBorder)
                        Button(editingMemoryID == nil ? "添加" : "保存") { submitMemoryDraft() }
                            .controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        TextField("筛选记忆…", text: $memoryFilterQuery).textFieldStyle(.roundedBorder)
                        Picker("", selection: $memoryScopeFilter) {
                            Text("全部").tag("all")
                            Text("家庭").tag("shared")
                            Text("个人").tag("personal")
                        }
                        .labelsHidden()
                        .frame(width: 78)
                    }
                    ForEach(filteredMemories.prefix(12)) { item in
                        HStack(spacing: 6) {
                            Text(item.scope.label)
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            Text(item.displayFact).font(.caption).lineLimit(2)
                            Spacer()
                            Button("编辑") {
                                editingMemoryID = item.id
                                draftMemoryFact = item.fact
                                draftMemoryScope = item.scope.shortLabel
                                draftMemoryTags = item.tags.joined(separator: ", ")
                            }.controlSize(.mini)
                            Button("删", role: .destructive) {
                                Task {
                                    _ = try? await controller.memoryStore.forgetByID(item.id)
                                    await controller.realtimeHub.reloadExtensionContext()
                                    await reloadMemories()
                                }
                            }.controlSize(.mini)
                        }
                    }
                }

                Divider()

                // Family members
                VStack(alignment: .leading, spacing: 6) {
                    Text("家庭成员").font(.caption.weight(.semibold))
                    ForEach(familyMembers) { member in
                        HStack(spacing: 6) {
                            Text(member.name).font(.caption.weight(.medium))
                            if controller.activeMember?.id == member.id {
                                Text("当前").font(.caption2).foregroundStyle(.green)
                            }
                            Picker("", selection: Binding(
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
                                ForEach(FamilyRole.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 100)
                            Spacer()
                            if controller.pairing != nil {
                                Button("配对码") {
                                    pairingMemberForQR = member
                                }.controlSize(.mini)
                            }
                            if controller.activeMember?.id != member.id {
                                Button("切换") {
                                    controller.setActiveMember(member)
                                    memberName = member.name
                                }.controlSize(.mini)
                            }
                            Button("删", role: .destructive) {
                                Task {
                                    _ = try? await controller.familyMemberStore.remove(id: member.id)
                                    if controller.activeMember?.id == member.id {
                                        controller.setActiveMember(nil)
                                    }
                                    await reloadFamilyMembers()
                                }
                            }.controlSize(.mini)
                        }
                    }
                    HStack(spacing: 6) {
                        TextField("成员名", text: $newFamilyMemberName).textFieldStyle(.roundedBorder)
                        Picker("", selection: $newFamilyMemberRole) {
                            ForEach(FamilyRole.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden().frame(width: 100)
                        Button("添加") { addFamilyMember() }
                            .controlSize(.small)
                            .disabled(newFamilyMemberName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Divider()

                // Compound scenes
                VStack(alignment: .leading, spacing: 6) {
                    Text("复合情景").font(.caption.weight(.semibold))
                    ForEach(familyScenes) { scene in
                        HStack {
                            Text(scene.name).font(.caption.weight(.medium))
                            Text("\(scene.actions.count) 步").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Button("删", role: .destructive) {
                                Task {
                                    _ = try? await controller.familySceneStore.remove(idOrName: scene.id)
                                    await reloadFamilyUtilities()
                                }
                            }.controlSize(.mini)
                        }
                    }
                    HStack(spacing: 6) {
                        TextField("情景名（如 晚安）", text: $newSceneName).textFieldStyle(.roundedBorder)
                        TextField("触发词（逗号分隔）", text: $newSceneTriggers).textFieldStyle(.roundedBorder)
                    }
                    HStack(spacing: 6) {
                        Picker("", selection: $newSceneActionKind) {
                            Text("关灯").tag("home_off")
                            Text("开灯").tag("home_on")
                            Text("调亮度").tag("home_brightness")
                            Text("暂停媒体").tag("media_pause")
                            Text("调音量").tag("media_volume")
                        }.labelsHidden().frame(width: 90)
                        TextField("设备或参数", text: $newSceneActionTarget).textFieldStyle(.roundedBorder)
                        Button("+ 动作") { addDraftSceneAction() }.controlSize(.mini)
                        Button("保存情景") { saveNewFamilyScene() }
                            .controlSize(.mini)
                            .disabled(newSceneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftSceneActions.isEmpty)
                    }
                    if !draftSceneActions.isEmpty {
                        Text("已添 \(draftSceneActions.count) 步：\(draftSceneActions.map(\.displaySummary).joined(separator: " → "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var extensionsDisclosure: some View {
        DisclosureGroup("本机目录与外部扩展（\(libraryRoots.count) 目录 · \(mcpServers.filter(\.enabled).count) 扩展）") {
            VStack(alignment: .leading, spacing: 10) {
                // Local/NAS read-only library roots
                VStack(alignment: .leading, spacing: 6) {
                    Text("只读文件检索目录").font(.caption.weight(.semibold))
                    ForEach(libraryRoots, id: \.self) { path in
                        HStack {
                            Text(path).font(.caption).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("移除", role: .destructive) { removeLibraryRoot(path) }.controlSize(.mini)
                        }
                    }
                    HStack(spacing: 6) {
                        TextField("目录路径", text: $newLibraryRootPath).textFieldStyle(.roundedBorder)
                        Button("添加") { addLibraryRoot(newLibraryRootPath) }
                            .controlSize(.small)
                            .disabled(newLibraryRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("选择…") { chooseLibraryFolder() }.controlSize(.small)
                    }
                }

                Divider()

                // Local Markdown / Obsidian Vault
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("启用本机笔记知识库", isOn: $vaultEnabled).controlSize(.small)
                    if vaultEnabled {
                        HStack(spacing: 6) {
                            TextField("知识库根目录", text: $vaultRootPath).textFieldStyle(.roundedBorder)
                            Button("选择…") { chooseVaultFolder() }.controlSize(.small)
                        }
                        HStack(spacing: 6) {
                            TextField("只读子目录（逗号分隔）", text: $vaultReadSubdirs).textFieldStyle(.roundedBorder)
                            TextField("速记收件箱（可选）", text: $vaultInboxSubdir).textFieldStyle(.roundedBorder)
                        }
                        Button("保存知识库配置") { saveExtensions(); summary = "已保存知识库配置" }
                            .controlSize(.mini)
                    }
                }

                Divider()

                // External MCP
                VStack(alignment: .leading, spacing: 6) {
                    Text("外部工具服务").font(.caption.weight(.semibold))
                    ForEach($mcpServers) { $srv in
                        HStack(spacing: 6) {
                            Toggle("", isOn: $srv.enabled).labelsHidden()
                            Text(srv.name).font(.caption.weight(.medium))
                            Spacer()
                            Toggle("仅只读", isOn: $srv.readOnlyOnly).toggleStyle(.checkbox).controlSize(.mini)
                            Button(role: .destructive) {
                                mcpServers.removeAll { $0.id == srv.id }
                                saveExtensions()
                            } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                    }
                    HStack(spacing: 6) {
                        TextField("名称", text: $newMCPName).textFieldStyle(.roundedBorder).frame(width: 84)
                        Picker("", selection: $newMCPMode) {
                            Text("HTTP").tag(0)
                            Text("命令").tag(1)
                        }.labelsHidden().frame(width: 72)
                        TextField(newMCPMode == 0 ? "https://..." : "命令与参数", text: $newMCPEndpoint)
                            .textFieldStyle(.roundedBorder)
                        Button("添加") { addMCPServer() }.controlSize(.mini)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    private var auditLogDisclosure: some View {
        DisclosureGroup("安全审计日志（\(auditStats.total) 条）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(auditStats.headline).font(.caption.weight(.medium))
                    Spacer()
                    Button("刷新") { Task { await reloadAuditLogs() } }.controlSize(.mini)
                    if auditStats.total > 0 {
                        Button("清空", role: .destructive) { showClearAuditConfirm = true }.controlSize(.mini)
                    }
                }
                Picker("", selection: $auditFilter) {
                    ForEach(AuditFilter.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: auditFilter) { Task { await reloadAuditLogs() } }

                if auditEntries.isEmpty {
                    Text("暂无记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(auditEntries.prefix(15)) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.timestamp.formatted(date: .omitted, time: .standard))
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                Text(item.memberName).font(.caption2.bold())
                                Text(item.route.label).font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Text(item.outbound.label)
                                    .font(.caption2)
                                    .foregroundStyle(item.outbound == .cloud ? Color.orange : Color.green)
                            }
                            Text(item.summary).font(.caption).lineLimit(2)
                        }
                        if item.id != auditEntries.prefix(15).last?.id { Divider() }
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    // MARK: - Footer

    private var footerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Button("测试连接") {
                    if mode == .compatible { probeCompatible() }
                    else { probeCloud() }
                }
                .disabled(mode == .cloud && !dataPolicy.allowsCloudModels)

                Button("纯本地模式") { useLocalMode() }
                    .disabled(controller.busy)

                Spacer()

                Button("取消") { dismiss() }
                Button("保存并启用") {
                    if mode == .compatible { applyCompatible() }
                    else { applyCloud() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.busy)
            }
        }
    }

    private func settingsCard<Content: View>(
        title: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
    }

    // MARK: - Filtering, Persistence & Probes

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
        guard !name.isEmpty else { return }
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
                summary = "已添加成员「\(name)」"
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
        default:
            action = nil
        }
        guard let action else {
            summary = "请填写目标设备"
            return
        }
        draftSceneActions.append(action)
        newSceneActionTarget = ""
        newSceneActionValue = ""
    }

    private func saveNewFamilyScene() {
        let name = newSceneName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !draftSceneActions.isEmpty else { return }
        let triggers = newSceneTriggers
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let scene = FamilyScene(
            name: name,
            triggers: triggers.isEmpty ? [name] : triggers,
            actions: draftSceneActions,
            isPresetSkeleton: false
        )
        Task {
            do {
                _ = try await controller.familySceneStore.upsert(scene)
                newSceneName = ""
                newSceneTriggers = ""
                draftSceneActions = []
                await reloadFamilyUtilities()
                summary = "已保存情景「\(name)」"
            } catch {
                summary = error.localizedDescription
            }
        }
    }

    private func savePersonaOnly(silent: Bool = false) {
        let normalized = draftPersona.normalized()
        personaAssistantName = normalized.assistantName
        personaUserTitle = normalized.userTitle
        personaCustomTrait = normalized.customTrait
        controller.updatePersona(normalized, defaults: defaults)
        if !silent { summary = "已更新助手人设" }
    }

    private func saveVisionSettingsOnly(silent: Bool = false) {
        let next = LocalVisionSettings(
            enabled: localVisionEnabled,
            address: localVisionAddress,
            model: localVisionModel,
            preferLocal: localVisionPreferLocal
        )
        controller.updateVisionSettings(next, defaults: defaults)
        if !silent { summary = "已更新本地视觉设置" }
    }

    private func saveImageGenerationSettingsOnly(silent: Bool = false) {
        let trimmedAddr = imageLocalAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        var validatedAddr = ""
        if !trimmedAddr.isEmpty {
            do {
                let ep = try CompatibleEndpoint(trimmedAddr)
                try dataPolicy.validateEndpoint(ep, allowLAN: allowLAN)
                validatedAddr = ep.baseURL.absoluteString
            } catch {
                summary = error.localizedDescription
                return
            }
        }
        let migratedCloud = ImageGenerationSettings.migratedCloudModel(
            ImageGenerationSettings.resolveCloudModelAlias(imageCloudModel)
        )
        let next = ImageGenerationSettings(
            cloudModel: migratedCloud,
            defaultSize: controller.imageGenerationSettings.defaultSize,
            defaultQuality: imageDefaultQuality,
            localAddress: validatedAddr,
            localModel: imageLocalModel,
            preferLocal: imagePreferLocal
        )
        imageCloudModel = next.cloudModel
        imageDefaultQuality = next.defaultQuality
        imageLocalAddress = next.localAddress
        imageLocalModel = next.localModel
        controller.updateImageGenerationSettings(next, defaults: defaults)
        if !silent {
            summary = next.hasLocalEndpoint
                ? "已保存图像生成设置（含本地兼容端点）"
                : "已保存图像生成设置（\(next.cloudModel) · 画质 \(next.defaultQuality)）"
        }
    }

    private func saveWakeWordSettingsOnly(silent: Bool = false) {
        let words = wakeWordsText
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let next = WakeWordConfig(
            enabled: wakeWordEnabled,
            wakeWords: words.isEmpty ? WakeWordConfig.defaultWakeWords : words
        )
        wakeWordsText = next.wakeWords.joined(separator: ", ")
        controller.updateWakeWordConfig(next, defaults: defaults)
        if !silent { summary = wakeWordEnabled ? "已开启离线唤醒词" : "已关闭离线唤醒词" }
    }

    private func saveCameraGatewayOnly() {
        let trimmed = cameraGatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            controller.updateCameraGatewayAddress("", defaults: defaults)
            cameraGatewayKey = ""
            discoveredCameraStreams = []
            summary = "已清空摄像头网关地址（摄像头按需视觉已静默禁用）"
            return
        }
        do {
            let endpoint = try CameraGatewayEndpoint(trimmed)
            try endpoint.validate(against: dataPolicy, allowLAN: allowLAN)
            controller.updateCameraGatewayAddress(endpoint.baseURL.absoluteString, defaults: defaults)
            cameraGatewayAddress = endpoint.baseURL.absoluteString
            let keyTrimmed = cameraGatewayKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !keyTrimmed.isEmpty {
                try Controller.saveCameraGatewayCredential(keyTrimmed, for: endpoint, defaults: defaults)
                cameraGatewayKey = ""
            }
            summary = "已保存摄像头网关地址"
        } catch {
            summary = error.localizedDescription
        }
    }

    private func persistCameraBindings() {
        controller.updateCameraBindings(cameraBindings, defaults: defaults)
        cameraBindings = controller.cameraBindings
    }

    private func addCameraBinding() {
        let candidate = CameraBinding(
            alias: newCameraAlias,
            streamName: newCameraStream,
            room: newCameraRoom,
            privacyZone: newCameraPrivacyZone,
            canLook: true,
            haCameraEntityID: newCameraHAEntity.isEmpty ? nil : newCameraHAEntity,
            privacySwitchEntityID: newCameraPrivacySwitch.isEmpty ? nil : newCameraPrivacySwitch,
            privacySwitchMeansCameraOn: newCameraPrivacySwitchMeansOn
        )
        guard candidate.isValid else {
            summary = "请填写有效的摄像头别名，并至少提供一个合法的 go2rtc 流名或 HA camera.xxx 实体"
            return
        }
        cameraBindings.append(candidate)
        persistCameraBindings()
        newCameraAlias = ""
        newCameraStream = ""
        newCameraRoom = ""
        newCameraPrivacyZone = false
        newCameraHAEntity = ""
        newCameraPrivacySwitch = ""
        newCameraPrivacySwitchMeansOn = true
        summary = "已添加摄像头「\(candidate.alias)」"
    }

    private func discoverCameraStreams() {
        let trimmed = cameraGatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cameraOrSpeakerBusy = true
        Task {
            defer { cameraOrSpeakerBusy = false }
            do {
                let endpoint = try CameraGatewayEndpoint(trimmed)
                let key = cameraGatewayKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? controller.cameraCredentialLoader(endpoint)
                    : cameraGatewayKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let streams = try await controller.cameraGatewayClient.listStreams(
                    endpoint: endpoint,
                    key: key,
                    policy: dataPolicy,
                    allowLAN: allowLAN
                )
                discoveredCameraStreams = streams
                summary = streams.isEmpty ? "网关可达，但尚未发现可用流" : "发现 \(streams.count) 路摄像头流：\(streams.joined(separator: "、"))"
            } catch {
                summary = "发现摄像头流失败 · \(error.localizedDescription)"
            }
        }
    }

    private func probeCamera(_ binding: CameraBinding) {
        cameraOrSpeakerBusy = true
        Task {
            defer { cameraOrSpeakerBusy = false }
            do {
                summary = try await controller.probeCameraSnapshot(binding: binding)
            } catch {
                summary = "测试抓拍失败 · \(error.localizedDescription)"
            }
        }
    }

    private func testAnnouncementSpeaker() {
        cameraOrSpeakerBusy = true
        Task {
            defer { cameraOrSpeakerBusy = false }
            do {
                summary = try await controller.testSpeakerAnnouncement()
            } catch {
                summary = "测试播报失败 · \(error.localizedDescription)"
            }
        }
    }

    private func saveQuietHoursOnly() {
        controller.updateAnnouncementQuietHours(
            QuietHours(enabled: quietHoursEnabled, startHour: quietHoursStart, endHour: quietHoursEnd),
            defaults: defaults
        )
    }

    private func submitMemoryDraft() {
        let fact = draftMemoryFact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fact.isEmpty else { return }
        let scope = MemoryScope.parse(draftMemoryScope, member: memberName.isEmpty ? nil : memberName)
        let tags = draftMemoryTags
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let editID = editingMemoryID
        Task {
            do {
                if let editID {
                    _ = try await controller.memoryStore.update(id: editID, fact: fact, scope: scope, tags: tags)
                    summary = "已更新记忆"
                } else {
                    _ = try await controller.memoryStore.rememberFact(fact, scope: scope, tags: tags)
                    summary = "已添加记忆"
                }
                editingMemoryID = nil
                draftMemoryFact = ""
                draftMemoryTags = ""
                draftMemoryScope = "家庭"
                await controller.realtimeHub.reloadExtensionContext()
                await reloadMemories()
            } catch {
                summary = error.localizedDescription
            }
        }
    }

    private func resolvedOpenAIKey() -> String {
        let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isGoogle, !entered.isEmpty { return entered }
        return (controller.cloudKeyLoader(.luna) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func load() throws -> CloudBrain {
        let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = entered.isEmpty ? BrainSettings.load(model) ?? "" : entered
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else {
            throw Problem.message("请先填写密钥")
        }
        if vision, model.isGoogle != visualModel.isGoogle, BrainSettings.load(visualModel) == nil {
            throw Problem.message("请先为 \(visualModel.label) 保存对应密钥")
        }
        return BrainSettings.brain(model: model, visual: visualModel, key: value)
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
                    summary = "测试语音识别中…"
                    summary = try await prepared.provider.probe()
                } else {
                    let ready = await Mandarin.ready
                    summary = ready ? "系统普通话听写已就绪" : "尚未安装系统普通话模型"
                }
            } catch {
                summary = "语音识别测试失败 · \(error.localizedDescription)"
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
                    summary = "测试语音播报中…"
                    summary = try await prepared.provider.probe()
                } else {
                    summary = "测试系统播报中…"
                    summary = try await AppleSystemTTSProvider().probe()
                }
            } catch {
                summary = "播报测试失败 · \(error.localizedDescription)"
            }
        }
    }

    private func probeCloud() {
        testing = true
        Task {
            defer { testing = false }
            do {
                guard dataPolicy.allowsCloudModels else {
                    throw Problem.message("当前为仅本地模式，无法试连云端模型")
                }
                let brain = try load()
                summary = "正在测试云端模型…"
                summary = try await brain.checkTools()
                if vision {
                    do { summary += "\n" + (try await BrainSettings.checkVision(brain)) }
                    catch { summary += "\n视觉测试失败 · " + error.localizedDescription }
                }
            } catch {
                summary = error.localizedDescription
            }
        }
    }

    private func applyCloud() {
        do {
            guard !controller.busy else { throw Problem.message("请等上一条请求完成") }
            guard dataPolicy.allowsCloudModels else {
                throw Problem.message("当前为仅本地模式，请切换至混合或实时语音后再启用云端模型")
            }
            if realtimeEnabled && !dataPolicy.allowsRealtimeCloud {
                throw Problem.message("仅实时语音模式允许开启云端实时语音")
            }
            let brain = try load()
            let effectiveRealtime = realtimeEnabled && dataPolicy.allowsRealtimeCloud
            let openAIKey = effectiveRealtime ? resolvedOpenAIKey() : ""
            try BrainSettings.validateRealtimeOpenAIKey(effectiveRealtime: effectiveRealtime, openAIKey: openAIKey)
            try saveLocalSpeech(policy: dataPolicy, allowLAN: allowLAN)
            let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !entered.isEmpty { try BrainSettings.save(entered, for: model) }
            CompatibleSettings.disable(in: defaults)
            BrainSettings.saveDataPolicy(dataPolicy, allowLAN: allowLAN, to: defaults)
            defaults.set(model.rawValue, forKey: BrainSettings.preference)
            defaults.set(brain.visualModel.rawValue, forKey: BrainSettings.visualPreference)
            defaults.set(effectiveRealtime, forKey: BrainSettings.realtimeEnabledPreference)
            defaults.set(realtimeModel.rawValue, forKey: BrainSettings.realtimeModelPreference)
            defaults.set(realtimeVoice.rawValue, forKey: BrainSettings.realtimeVoicePreference)
            controller.applyDataPolicy(dataPolicy, allowLAN: allowLAN)
            controller.configure(brain, vision: vision)
            controller.configureRealtime(enabled: effectiveRealtime, model: realtimeModel, voice: realtimeVoice,
                                         apiKey: openAIKey)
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
            defaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)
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
                summary = "正在连接本地模型…"
                summary = try await prepared.brain.probe()
            } catch {
                summary = "连接失败 · \(error.localizedDescription)"
            }
        }
    }

    private func discoverCompatibleModels() {
        testing = true
        Task {
            defer { testing = false }
            do {
                let endpoint = try CompatibleEndpoint(compatible.address)
                summary = "正在查询本机模型…"
                let names = try await endpoint.ollamaModels()
                compatible.applyDiscoveredModels(names)
                summary = names.isEmpty ? "未发现本机模型，请手动填写" : "已发现 \(names.count) 个本机模型"
            } catch {
                compatible.discoveredModels = []
                summary = "模型发现失败 · \(error.localizedDescription)"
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
        panel.prompt = "选择目录"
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
        summary = "已添加只读目录"
    }

    private func removeLibraryRoot(_ path: String) {
        let updated = libraryRoots.filter { $0 != path }
        libraryRoots = updated
        controller.updateLibrarySearchRoots(updated, defaults: defaults)
        summary = "已移除只读目录"
    }

    private func addMCPServer() {
        let name = newMCPName.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = newMCPEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !endpoint.isEmpty else { return }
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
}
