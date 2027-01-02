@preconcurrency import ApplicationServices
import AppKit
import CoreImage
import JarvisCore
import JarvisLink
import Observation

@Observable @MainActor
final class Controller {
    let microphone = MacVoice()
    let talk = HandsFree()
    var handsFreeTurn = false

    private var localTurn:UUID?
    private var localInput: Remote.Voice.Continuation?
    private var activeTurn:UUID?

    func toggleTalk() async {
        if talk.enabled {
            talk.stop()
            wakeWordListener.resumeAfterExclusiveMic(reason: "免按键")
            return
        }
        guard !busy, pending == nil, !microphone.preparing else { return }
        wakeWordListener.pauseForExclusiveMic(reason: "免按键")
        await talk.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .draft(let id,let line):
                if localTurn == nil {
                    guard !busy, pending == nil else { talk.stop(); return }
                    let (stream, input) = Remote.Voice.makeStream()
                    localTurn = id
                    localInput = input
                    Task {
                        let answer = await self.handle(.dictation(id),input:stream)
                        if self.localTurn == id {
                            self.localTurn = nil
                            self.localInput = nil
                        }
                        self.talk.replied(answer,for:id)
                    }
                }
                if localTurn == id { localInput?.yield(Data(line.utf8)) }
            case .commit(let id): if localTurn == id { localInput?.finish() }
            case .discard(let id): if localTurn == id { localInput?.finish(throwing:CancellationError()) }
            case .interrupt(let id): if activeTurn == id { interrupt(keepListening:true) }
            }
        }
        if !talk.enabled {
            wakeWordListener.resumeAfterExclusiveMic(reason: "免按键")
        }
    }
    var welcomeVisible = false
    private(set) var history = Timeline()
    var showConsole: (() -> Void)?
    var settingsVisible = false
    @ObservationIgnored var onFeedback: ((Feedback) -> Void)?
    @ObservationIgnored var onClick: ((CGPoint) -> Void)?

    @ObservationIgnored lazy var realtimeHub = RealtimeHub(controller: self)
    @ObservationIgnored lazy var wakeWordListener = MacWakeWordListener(controller: self)
    @ObservationIgnored lazy var macSpeech: MacSpeech = {
        let speech = MacSpeech()
        speech.localTTSResolver = { [weak self] in
            guard let self else { return nil }
            return self.realtimeHub.localVoicePipeline.validatedExternalTTSProvider(controller: self)
        }
        speech.ttsCache = self.realtimeHub.localVoicePipeline.ttsCache
        speech.wakeWordEngine = self.wakeWordEngine
        return speech
    }()
    @ObservationIgnored let memoryStore: MemoryStore
    @ObservationIgnored let macControl: MacControlService
    @ObservationIgnored let librarySearchEngine: LibrarySearchEngine
    @ObservationIgnored let familyTimerStore: FamilyTimerStore
    @ObservationIgnored let familyListStore: FamilyListStore
    @ObservationIgnored let familySceneStore: FamilySceneStore
    @ObservationIgnored let familyMemberStore: FamilyMemberStore
    @ObservationIgnored let auditLogStore: AuditLogStore
    @ObservationIgnored let serviceSupervisor: ServiceSupervisor
    @ObservationIgnored let visionRouter: VisionRouter
    @ObservationIgnored let macDesktopAgent: MacDesktopAgent
    @ObservationIgnored var activeDesktopCancelToken: DesktopAgentCancellationToken?
    @ObservationIgnored var onDesktopAgentVisualEvent: MacDesktopAgent.VisualEventHandler?
    @ObservationIgnored var lastControlledVideoAppName: String?
    @ObservationIgnored let wakeWordEngine: WakeWordEngine
    @ObservationIgnored let cameraGatewayClient: CameraGatewayClient
    @ObservationIgnored let lanAudioBroadcaster: LANAudioBroadcaster
    @ObservationIgnored let speakerAnnouncementLimiter: SpeakerAnnouncementLimiter
    @ObservationIgnored let imageGenerator: ImageGenerator
    @ObservationIgnored let desktopCanvas: DesktopCanvasPanel
    @ObservationIgnored var canvasDisplayHandler: (@MainActor (_ imageData: Data, _ title: String, _ subtitle: String?) -> Void)?
    @ObservationIgnored var canvasCloseHandler: (@MainActor () -> Void)?
    @ObservationIgnored var videoFullScreenExpander: (@MainActor (_ preferredAppName: String?, _ fallbackTarget: NSRunningApplication?) async throws -> String?)?
    @ObservationIgnored var lastRichMediaImage: (data: Data, title: String)?
    @ObservationIgnored var macScreenCaptureOverride: (@Sendable () async throws -> Data)?
    @ObservationIgnored var cloudKeyLoader: (CloudModel) -> String? = Controller.defaultCloudKeyLoader
    @ObservationIgnored var compatibleCredentialStore: CompatibleSettings.CredentialStore = Controller.defaultCompatibleCredentialStore
    @ObservationIgnored var speechCredentialStore: LocalSpeechSettings.CredentialStore = Controller.defaultSpeechCredentialStore
    @ObservationIgnored var cameraCredentialLoader: (CameraGatewayEndpoint) -> String = Controller.loadCameraGatewayCredential
    @ObservationIgnored var announcementClock: @Sendable () -> Date = { Date() }
    @ObservationIgnored var announcementRouteResolver: @Sendable (String, UInt16) -> String? = { host, port in
        LANRouteResolver.resolveLocalIP(forTargetHost: host, targetPort: port)
    }
    @ObservationIgnored var announcementTTSOverride: (@Sendable (String) async throws -> Data)?
    @ObservationIgnored var tailscaleAddressProvider: @MainActor () -> [String] = Controller.tailscaleAddresses
    @ObservationIgnored private(set) var visionAuditRecordedThisTurn = false
    @ObservationIgnored private var configAuditRecordedThisTurn = false
    @ObservationIgnored private let familyBriefingExternalProvider: FamilyBriefingService.ExternalNoteProvider?
    @ObservationIgnored var onTimerAlert: ((FamilyTimerItem, String, Bool) -> Void)?
    @ObservationIgnored private let dangerousMacHandler: (@MainActor (MacDangerousOperation, String?) async throws -> String)?
    @ObservationIgnored private let fallbackDefaults: UserDefaults
    @ObservationIgnored private let isolatedDefaultsSuiteName: String?
    @ObservationIgnored var knowledgeVault: LocalKnowledgeVault
    @ObservationIgnored var mcpRegistry: MCPRegistry
    var librarySearchRoots: [String]
    var persona: AssistantPersona
    var visionSettings: LocalVisionSettings
    var imageGenerationSettings: ImageGenerationSettings
    var canvasDefaultMode: MacCanvasDisplayMode
    var wakeWordConfig: WakeWordConfig
    var cameraGatewayAddress: String
    var cameraBindings: [CameraBinding]
    var defaultAnnouncementSpeakerEntityID: String
    var announcementQuietHours: QuietHours
    var activeMemberRole: FamilyRole = .owner
    var activeMember: FamilyMember?
    var servicesSnapshot: LocalServicesSnapshot?
    var inspectingServices = false
    var realtimeEnabled = false
    var realtimeModel: RealtimeModel = .mini
    var realtimeVoice: RealtimeVoice = .marin
    var realtimePhoneTurn = false
    var configRevision: Int = 0

    func updateLibrarySearchRoots(_ roots: [String], defaults: UserDefaults? = nil) {
        let normalized = LibrarySearchSettings.normalizeRoots(roots)
        librarySearchRoots = normalized
        LibrarySearchSettings.saveRoots(normalized, to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updatePersona(_ next: AssistantPersona, defaults: UserDefaults? = nil) {
        let normalized = next.normalized()
        persona = normalized
        normalized.save(to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updateVisionSettings(_ next: LocalVisionSettings, defaults: UserDefaults? = nil) {
        visionSettings = next
        next.save(to: defaults ?? defaultsStore)
        configRevision &+= 1
    }

    func updateImageGenerationSettings(_ next: ImageGenerationSettings, defaults: UserDefaults? = nil) {
        imageGenerationSettings = next
        next.save(to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updateCanvasDefaultMode(_ mode: MacCanvasDisplayMode, defaults: UserDefaults? = nil) {
        canvasDefaultMode = mode
        let targetDefaults = defaults ?? defaultsStore
        mode.save(to: targetDefaults)
        desktopCanvas.setDisplayMode(mode, persist: targetDefaults === defaultsStore)
        configRevision &+= 1
    }

    var effectiveRichMediaCapabilities: CompatibleBrain.RichMediaCapabilities {
        let canMacScreen = pairing != nil && !activeMemberRole.isRestricted
        let canLibraryFile = !librarySearchRoots.isEmpty && !activeMemberRole.isRestricted
        let canGenImage: Bool = switch dataPolicy {
        case .local:
            imageGenerationSettings.hasLocalEndpoint
        case .hybrid, .realtime:
            imageGenerationSettings.hasLocalEndpoint
                || (brain != nil && !(brain?.model.isGoogle ?? true))
                || realtimeEnabled
        }
        let canCanvas = pairing != nil && !activeMemberRole.isRestricted
        return CompatibleBrain.RichMediaCapabilities(
            canSendMacScreen: canMacScreen,
            canSendLibraryFile: canLibraryFile,
            canGenerateImage: canGenImage,
            canUseMacCanvas: canCanvas
        )
    }

    var hasDesktopAgentVisionReady: Bool {
        if macDesktopAgent.hasCustomPlanner { return true }
        let hasLocal = visionSettings.enabled
            && !visionSettings.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !visionSettings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasCloud = dataPolicy.allowsCloudModels && cloudVision && brain != nil
        return switch dataPolicy {
        case .local: hasLocal
        case .hybrid, .realtime: hasLocal || hasCloud
        }
    }

    /// True only when desktop control is explicitly enabled, the active member is allowed,
    /// AND a multimodal vision backend is available. Preserves 100% byte-identical KV prefix when off.
    var effectiveDesktopAgentCapable: Bool {
        desktopEnabled && !activeMemberRole.isRestricted && hasDesktopAgentVisionReady
    }

    /// Exposes the dedicated `family_member` tool in `CompatibleBrain` whenever an active member or camera is
    /// configured (preserving the minimal 8-tool KV prefix when neither is configured).
    var effectiveFamilyMemberToolEnabled: Bool {
        activeMember != nil || !cameraBindings.isEmpty
    }

    func updateWakeWordConfig(_ next: WakeWordConfig, defaults: UserDefaults? = nil) {
        wakeWordConfig = next
        next.save(to: defaults ?? defaultsStore)
        wakeWordEngine.updateConfig(next)
        wakeWordListener.syncWithConfig()
        configRevision &+= 1
    }

    func updateCameraGatewayAddress(_ address: String, defaults: UserDefaults? = nil) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        cameraGatewayAddress = trimmed
        CameraSettings.saveGatewayAddress(trimmed, to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updateCameraBindings(_ bindings: [CameraBinding], defaults: UserDefaults? = nil) {
        let clean = CameraSettings.normalize(bindings)
        cameraBindings = clean
        CameraSettings.saveBindings(clean, to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updateDefaultAnnouncementSpeaker(_ entityID: String, defaults: UserDefaults? = nil) {
        let clean = entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        defaultAnnouncementSpeakerEntityID = clean
        SpeakerAnnouncementSettings.saveDefaultEntityID(clean, to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    func updateAnnouncementQuietHours(_ next: QuietHours, defaults: UserDefaults? = nil) {
        announcementQuietHours = next
        SpeakerAnnouncementSettings.saveQuietHours(next, to: defaults ?? defaultsStore)
        configRevision &+= 1
    }

    var effectiveCameraAliases: [String] {
        cameraBindings.filter(\.canLook).map(\.alias).sorted()
    }

    var effectiveCameraPromptLabels: [String] {
        cameraBindings
            .filter(\.canLook)
            .sorted { $0.alias < $1.alias }
            .map { binding in
                let room = binding.room.trimmingCharacters(in: .whitespacesAndNewlines)
                if !room.isEmpty && !binding.alias.contains(room) {
                    return "\(binding.alias)（\(room)）"
                }
                return binding.alias
            }
    }

    var effectiveAnnouncementSpeakerAliases: [String] {
        var names = Set(effectiveHomeBindings.filter(\.isMediaPlayer).map(\.name))
        if let fallbackDefault = resolvedDefaultAnnouncementSpeakerName {
            names.insert(fallbackDefault)
        }
        return names.sorted()
    }

    var resolvedDefaultAnnouncementSpeakerName: String? {
        let speakers = effectiveHomeBindings.filter(\.isMediaPlayer)
        let cleanDefaultID = defaultAnnouncementSpeakerEntityID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDefaultID.isEmpty {
            if let matched = speakers.first(where: { $0.entity == cleanDefaultID }) {
                return matched.name
            }
            if HomeBinding.validID(cleanDefaultID), cleanDefaultID.hasPrefix("media_player.") {
                return "默认音箱"
            }
        }
        if speakers.count == 1 {
            return speakers[0].name
        }
        return nil
    }

    nonisolated static func loadCameraGatewayCredential(_ endpoint: CameraGatewayEndpoint) -> String {
        guard !JarvisStorage.isRunningUnitTests else { return "" }
        guard UserDefaults.standard.bool(forKey: CameraSettings.hasKeyPreferenceKey) else {
            return ""
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "HomeJarvis",
            kSecAttrService as String: endpoint.keychainService,
            kSecReturnData as String: true
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else {
            return ""
        }
        return key
    }

    static func saveCameraGatewayCredential(_ key: String, for endpoint: CameraGatewayEndpoint, defaults: UserDefaults = .standard) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "HomeJarvis",
            kSecAttrService as String: endpoint.keychainService
        ]
        if trimmed.isEmpty {
            _ = SecItemDelete(base as CFDictionary)
            defaults.set(false, forKey: CameraSettings.hasKeyPreferenceKey)
            return
        }
        let attrs = [kSecValueData as String: Data(trimmed.utf8)]
        var code = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if code == errSecItemNotFound {
            var input = base
            input[kSecValueData as String] = Data(trimmed.utf8)
            input[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            code = SecItemAdd(input as CFDictionary, nil)
        }
        guard code == errSecSuccess else {
            throw Problem.message("无法写入摄像头网关凭证到钥匙串（\(code)）")
        }
        defaults.set(true, forKey: CameraSettings.hasKeyPreferenceKey)
    }

    /// Speaks a reply on the Mac using high-quality local TTS (when configured & allowed by `DataPolicy`)
    /// with seamless fallback to Apple system speech, syncing `wakeWordEngine.setPlaybackActive`.
    func speakMacReply(_ text: String, respectTTSToggle: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if respectTTSToggle && !defaultsStore.bool(forKey: "jarvis.tts") { return }
        macSpeech.speak(trimmed)
    }

    func updateRoomAliases(_ next: [String: [String]], defaults: UserDefaults? = nil) {
        roomAliases = next
        RoomAliasStore.save(next, to: defaults ?? defaultsStore)
        configRevision &+= 1
        realtimeHub.refreshSessionConfig()
    }

    var defaultsStore: UserDefaults {
        userDefaults ?? fallbackDefaults
    }

    var memberName: String {
        get {
            if let active = activeMember, !active.name.isEmpty { return active.name }
            return defaultsStore.string(forKey: "jarvis.memberName") ?? ""
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultsStore.set(clean, forKey: "jarvis.memberName")
            if activeMember?.name != clean {
                activeMember = nil
            }
            Task { @MainActor in await realtimeHub.reloadExtensionContext() }
        }
    }

    func setActiveMember(_ member: FamilyMember?) {
        activeMember = member
        activeMemberRole = member?.role ?? .owner
        let cleanName = member?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        defaultsStore.set(cleanName, forKey: "jarvis.memberName")
        Task { @MainActor in await realtimeHub.reloadExtensionContext() }
    }

    /// Combines the active family member's profile context (aliases, relationship, preferences) with long-term memory
    /// while strictly bounding length to prevent prompt bloat.
    func combinedMemoryAndMemberContext(memoryContext: String) -> String {
        let memberSnippet = activeMember?.conversationProfileContext(maxChars: 220) ?? ""
        let cleanMem = memoryContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if memberSnippet.isEmpty { return cleanMem }
        if cleanMem.isEmpty { return memberSnippet }
        return memberSnippet + "\n" + cleanMem
    }

    /// Identifies a connected iPhone client from `.identify(memberName:deviceID:)`.
    /// Matches `FamilyMemberStore` by `deviceIdentifier` first, then by `memberName`.
    /// Automatically switches `activeMember`, `activeMemberRole`, refreshes personal memory context & Realtime
    /// instructions, and writes a sanitized audit entry. Unknown/legacy devices preserve the existing member.
    @discardableResult
    func identifyConnectedDevice(memberName: String?, deviceID: String?) async -> FamilyMember? {
        let cleanDevice = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = memberName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validDevice = (cleanDevice?.isEmpty == false) ? cleanDevice : nil
        let validName = (cleanName?.isEmpty == false) ? cleanName : nil
        guard validDevice != nil || validName != nil else { return nil }

        var matched: FamilyMember?
        if let validDevice {
            matched = await familyMemberStore.find(deviceIdentifier: validDevice)
        }
        if matched == nil, let validName {
            matched = await familyMemberStore.find(name: validName)
            if var found = matched, found.deviceIdentifier == nil, let validDevice {
                found.deviceIdentifier = validDevice
                matched = (try? await familyMemberStore.upsert(found)) ?? found
            }
        }
        guard let resolved = matched else { return nil }

        let changed = activeMember?.id != resolved.id || activeMemberRole != resolved.role
        activeMember = resolved
        activeMemberRole = resolved.role
        defaultsStore.set(resolved.name, forKey: "jarvis.memberName")
        await realtimeHub.reloadExtensionContext(pushSessionUpdate: true)
        if changed {
            configRevision &+= 1
        }
        await auditLogStore.record(AuditLogEntry(
            memberName: resolved.name,
            source: .iphone,
            route: .fastPath,
            outbound: .none,
            summary: "设备身份识别：已切换为「\(resolved.name)」（\(resolved.role.label)）",
            actionsExecuted: ["device_identify: \(resolved.role.rawValue)"],
            verified: true
        ))
        return resolved
    }

    func recordAuditEntry(_ entry: AuditLogEntry) {
        let store = auditLogStore
        Task {
            await store.record(entry)
        }
    }

    func buildLocalServiceTargets() -> LocalServiceTargets {
        let llmTarget: LocalServiceTarget
        if let compatibleBrain {
            let url = ServiceSupervisor.probeURL(fromBaseURL: compatibleBrain.endpoint.baseURL, kind: .llm)
            llmTarget = LocalServiceTarget(
                kind: .llm,
                enabled: true,
                probeURL: url,
                displayEndpoint: compatibleBrain.endpoint.baseURL.absoluteString
            )
        } else {
            llmTarget = LocalServiceTarget(kind: .llm, enabled: false)
        }

        let pipeline = realtimeHub.localVoicePipeline
        let asrTarget: LocalServiceTarget
        if pipeline.asrMode == .externalOpenAICompatible, let ep = pipeline.configuredASREndpoint {
            let url = ServiceSupervisor.probeURL(fromBaseURL: ep.baseURL, kind: .asr)
            asrTarget = LocalServiceTarget(
                kind: .asr,
                enabled: true,
                probeURL: url,
                displayEndpoint: ep.baseURL.absoluteString
            )
        } else {
            asrTarget = LocalServiceTarget(kind: .asr, enabled: false)
        }

        let ttsTarget: LocalServiceTarget
        if pipeline.ttsMode == .externalOpenAICompatible, let ep = pipeline.configuredTTSEndpoint {
            let url = ServiceSupervisor.probeURL(fromBaseURL: ep.baseURL, kind: .tts)
            ttsTarget = LocalServiceTarget(
                kind: .tts,
                enabled: true,
                probeURL: url,
                displayEndpoint: ep.baseURL.absoluteString
            )
        } else {
            ttsTarget = LocalServiceTarget(kind: .tts, enabled: false)
        }

        return LocalServiceTargets(llm: llmTarget, asr: asrTarget, tts: ttsTarget)
    }

    @discardableResult
    func inspectLocalServices(targets: LocalServiceTargets? = nil) async -> LocalServicesSnapshot {
        inspectingServices = true
        defer { inspectingServices = false }
        let resolved = targets ?? buildLocalServiceTargets()
        let snapshot = await serviceSupervisor.inspect(targets: resolved)
        servicesSnapshot = snapshot
        return snapshot
    }

    func updateKnowledgeVault(_ config: KnowledgeVaultConfig) {
        config.save(to: defaultsStore)
        Task { @MainActor in
            await knowledgeVault.updateConfig(config)
            await realtimeHub.reloadExtensionContext()
        }
    }

    func updateMCPServers(_ configs: [MCPServerConfig]) {
        MCPServerConfig.saveAll(configs, to: defaultsStore)
        Task { @MainActor in
            await mcpRegistry.updateConfigs(configs)
            await realtimeHub.reloadExtensionContext()
        }
    }

    private static func defaultHub() -> HomeHub? {
        JarvisStorage.isRunningUnitTests ? nil : HomeSettings.load()
    }

    private static var defaultCloudKeyLoader: (CloudModel) -> String? {
        if JarvisStorage.isRunningUnitTests {
            return { _ in nil }
        }
        return BrainSettings.load
    }

    private static var defaultCompatibleCredentialStore: CompatibleSettings.CredentialStore {
        JarvisStorage.isRunningUnitTests
            ? CompatibleSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
            : .keychain
    }

    private static var defaultSpeechCredentialStore: LocalSpeechSettings.CredentialStore {
        JarvisStorage.isRunningUnitTests
            ? LocalSpeechSettings.CredentialStore(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
            : .keychain
    }

    func openSettings() {
        guard !busy else { return }
        showConsole?()
        settingsVisible = true
    }
    var lastPhoneContact: Date?
    typealias AudioHandler = @MainActor (ToolCall) throws -> String
    private let media: Media.Handler
    private let usesDefaultMediaHandler: Bool
    private let audio: AudioHandler

    init(
        hub: HomeHub? = Controller.defaultHub(),
        media: Media.Handler? = nil,
        audio: @escaping AudioHandler = SystemAudio.perform,
        memoryStore: MemoryStore = MemoryStore(),
        persona: AssistantPersona? = nil,
        macControl: MacControlService = MacControlService(),
        librarySearchEngine: LibrarySearchEngine = LibrarySearchEngine(),
        librarySearchRoots: [String]? = nil,
        familyTimerStore: FamilyTimerStore = FamilyTimerStore(),
        familyListStore: FamilyListStore = FamilyListStore(),
        familySceneStore: FamilySceneStore = FamilySceneStore(),
        familyMemberStore: FamilyMemberStore = FamilyMemberStore(),
        auditLogStore: AuditLogStore = AuditLogStore(),
        serviceSupervisor: ServiceSupervisor = ServiceSupervisor(),
        visionRouter: VisionRouter = VisionRouter(),
        macDesktopAgent: MacDesktopAgent = MacDesktopAgent(),
        visionSettings: LocalVisionSettings? = nil,
        wakeWordEngine: WakeWordEngine? = nil,
        wakeWordConfig: WakeWordConfig? = nil,
        cameraGatewayClient: CameraGatewayClient = CameraGatewayClient(),
        lanAudioBroadcaster: LANAudioBroadcaster = LANAudioBroadcaster(),
        speakerAnnouncementLimiter: SpeakerAnnouncementLimiter = SpeakerAnnouncementLimiter(),
        imageGenerator: ImageGenerator = ImageGenerator(),
        imageGenerationSettings: ImageGenerationSettings? = nil,
        macScreenCaptureOverride: (@Sendable () async throws -> Data)? = nil,
        familyBriefingExternalProvider: FamilyBriefingService.ExternalNoteProvider? = nil,
        dangerousMacHandler: (@MainActor (MacDangerousOperation, String?) async throws -> String)? = nil
    ) {
        let initialDefaults: UserDefaults
        if JarvisStorage.isRunningUnitTests {
            let isolated = JarvisStorage.makeIsolatedUserDefaults(tag: "controller")
            initialDefaults = isolated.defaults
            self.isolatedDefaultsSuiteName = isolated.suiteName
        } else {
            initialDefaults = .standard
            self.isolatedDefaultsSuiteName = nil
        }
        self.fallbackDefaults = initialDefaults
        self.knowledgeVault = LocalKnowledgeVault(config: KnowledgeVaultConfig.load(from: initialDefaults))
        self.mcpRegistry = MCPRegistry(configs: MCPServerConfig.loadAll(from: initialDefaults))
        self.librarySearchRoots = librarySearchRoots.map(LibrarySearchSettings.normalizeRoots)
            ?? LibrarySearchSettings.loadRoots(from: initialDefaults)
        self.persona = persona?.normalized() ?? AssistantPersona.load(from: initialDefaults)
        self.visionSettings = visionSettings ?? LocalVisionSettings.load(from: initialDefaults)
        self.imageGenerationSettings = imageGenerationSettings ?? ImageGenerationSettings.load(from: initialDefaults)
        self.canvasDefaultMode = MacCanvasDisplayMode.load(from: initialDefaults)
        self.desktopCanvas = DesktopCanvasPanel(defaults: initialDefaults)
        let resolvedWakeConfig = wakeWordConfig ?? WakeWordConfig.load(from: initialDefaults)
        self.wakeWordConfig = resolvedWakeConfig
        self.wakeWordEngine = wakeWordEngine ?? WakeWordEngine(config: resolvedWakeConfig)
        self.cameraGatewayAddress = CameraSettings.loadGatewayAddress(from: initialDefaults)
        self.cameraBindings = CameraSettings.loadBindings(from: initialDefaults)
        self.defaultAnnouncementSpeakerEntityID = SpeakerAnnouncementSettings.loadDefaultEntityID(from: initialDefaults)
        self.announcementQuietHours = SpeakerAnnouncementSettings.loadQuietHours(from: initialDefaults)
        self.allowRemoteInLocalPreference = initialDefaults.object(forKey: DataPolicy.allowRemoteInLocalPreferenceKey) as? Bool
        self.rooms = JarvisStorage.isRunningUnitTests ? [:] : HomeSettings.rooms()
        self.roomAliases = RoomAliasStore.load(from: initialDefaults)
        self.bindings = JarvisStorage.isRunningUnitTests ? [] : HomeSettings.bindings()

        self.hub = hub
        self.media = media ?? Media.perform
        self.usesDefaultMediaHandler = (media == nil)
        self.audio = audio
        self.memoryStore = memoryStore
        self.macControl = macControl
        self.librarySearchEngine = librarySearchEngine
        self.familyTimerStore = familyTimerStore
        self.familyListStore = familyListStore
        self.familySceneStore = familySceneStore
        self.familyMemberStore = familyMemberStore
        self.auditLogStore = auditLogStore
        self.serviceSupervisor = serviceSupervisor
        self.visionRouter = visionRouter
        self.macDesktopAgent = macDesktopAgent
        self.cameraGatewayClient = cameraGatewayClient
        self.lanAudioBroadcaster = lanAudioBroadcaster
        self.speakerAnnouncementLimiter = speakerAnnouncementLimiter
        self.imageGenerator = imageGenerator
        self.macScreenCaptureOverride = macScreenCaptureOverride
        self.familyBriefingExternalProvider = familyBriefingExternalProvider
        self.dangerousMacHandler = dangerousMacHandler
        self.desktopCanvas.onSendToJarvis = { [weak self] data, title in
            guard let self else { return }
            Task { @MainActor in
                _ = await self.handle(.imageQuestion(question: "请帮我看看我在 Mac 画板上画的内容（\(title)）", jpeg: data), auditSource: .mac)
            }
        }
        self.desktopCanvas.onSyncToPhone = { [weak self] data, title in
            guard let self else { return }
            self.lastRichMediaImage = (data: data, title: title)
            self.realtimeHub.broadcastCanvasImage(data, caption: "Mac 手绘涂鸦 · \(title)")
        }
        self.desktopCanvas.onDisplayModeChanged = { [weak self] mode in
            guard let self else { return }
            if self.canvasDefaultMode != mode {
                self.canvasDefaultMode = mode
                self.configRevision &+= 1
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.familyTimerStore.setOnFire { [weak self] item, missed in
                await self?.handleTimerFired(item: item, missed: missed)
            }
        }
    }

    deinit {
        if let suite = isolatedDefaultsSuiteName {
            UserDefaults().removePersistentDomain(forName: suite)
        }
    }

    func restoreFamilyTimersOnStartup(
        expiredPolicy: FamilyTimerExpiredPolicy = .notifyMissed
    ) async {
        await familyTimerStore.setOnFire { [weak self] item, missed in
            await self?.handleTimerFired(item: item, missed: missed)
        }
        _ = try? await familyTimerStore.restoreAndSchedule(expiredPolicy: expiredPolicy)
    }

    func handleTimerFired(item: FamilyTimerItem, missed: Bool) {
        let spoken = FamilyTimerStore.formatSpokenAlert(for: item, missed: missed)
        status = spoken
        let alertTurnID = UUID()
        history.beginTurn(id: alertTurnID, request: "提醒到期 · \(item.label)", stage: spoken, activity: .acting)
        let fb = Feedback(spoken, answer: spoken)
        history.finishTurn(id: alertTurnID, feedback: fb)
        onFeedback?(fb)
        realtimeHub.notifyTimerAlert(spoken: spoken, label: item.label)
        onTimerAlert?(item, spoken, missed)
    }

    func clearHistory() {
        history = Timeline()
        conversations.removeAll()
        realtimeHub.clearContext()
    }

    let remote = Remote()
    private let shortcuts = ShortcutServer()
    var shortcutSession: ShortcutServer.Session?
    func startShortcut(_ host: String) {
        shortcutSession = nil
        do {
            try shortcuts.start(host: host) { [weak self] session, message in
                self?.shortcutID = UUID()
                self?.conversations[.shortcuts] = nil
                self?.shortcutSession = session
                self?.status = message
            } handle: { [weak self] text in
                guard let self else { return "已停止" }
                return await self.shortcutCommand(text)
            }
        } catch { status = error.localizedDescription }
    }

    func stopShortcut() {
        shortcutID = UUID()
        conversations[.shortcuts] = nil
        shortcuts.stop()
        shortcutSession = nil
        status = "快捷指令已关闭"
    }

    private(set) var brain: CloudBrain?
    private(set) var compatibleBrain: CompatibleBrain?
    private(set) var cloudVision = false
    private(set) var dataPolicy: DataPolicy = .realtime
    private(set) var allowLAN = false
    private(set) var allowRemoteInLocalPreference: Bool? = nil
    var selectedPairingMemberName: String?
    @ObservationIgnored private(set) var lastTurnUsedFastPath = false
    @ObservationIgnored private(set) var lastTurnRoute: AuditRoute = .fastPath
    @ObservationIgnored private(set) var lastTurnUsedHomeAssistant = false
    @ObservationIgnored private(set) var lastCompatibleLLMActiveAt: ContinuousClock.Instant?

    var activeModelLabel: String {
        compatibleBrain?.model ?? brain?.model.label ?? "本地模式"
    }

    var providerLabel: String {
        if let compatibleBrain { return compatibleBrain.model }
        if realtimeEnabled {
            let visualSuffix = cloudVision && brain != nil
                ? " + " + (brain!.visualModel.label.split(separator:" ").last.map(String.init) ?? "")
                : ""
            return realtimeModel.label + visualSuffix
        }
        guard let brain else { return "本地模式" }
        let suffix = brain.model == brain.visualModel || !cloudVision ? "" :
            " + " + (brain.visualModel.label.split(separator:" ").last.map(String.init) ?? "")
        return brain.model.label + suffix
    }
    private var conversations = [Channel: [String]]()
    private enum Channel { case native, shortcuts }
    private var lastTurn = [Channel:ContinuousClock.Instant]()
    private func recent(_ channel:Channel) -> [String] {
        guard let last = lastTurn[channel], last.duration(to:.now) < .seconds(120) else { return [] }
        return conversations[channel] ?? []
    }
    private var lastWasHomeQuery = false
    private func remember(_ memory:String, channel:Channel,homeQuery:Bool = false) {
        if channel == .native { lastWasHomeQuery = homeQuery }
        conversations[channel] = Array((recent(channel) + [String(memory.prefix(440))]).suffix(2))
        lastTurn[channel] = .now
    }
    private var shortcutID = UUID()
    private var restored = false
    private var userDefaults: UserDefaults?
    private var listeningEnabled = false
    private var binding = false
    private var revealNextCode = false
    private var retryAt = Date.distantPast
    var connectionStatus = "正在连接局域网"
    var screenAuthorized = false
    var accessibilityAuthorized = false
    var permissionHint = ""
    var onMovieFullScreen: ((NSRunningApplication)->Void)?
    var movieFullScreen = true {
        didSet { userDefaults?.set(movieFullScreen,forKey:"jarvis.movieFullScreen") }
    }
    private var expandThisTurn = false
    var automatic = true {
        didSet { userDefaults?.set(automatic, forKey:"jarvis.autoDesktop") }
    }

    func refreshPermissions() {
        screenAuthorized = CGPreflightScreenCaptureAccess()
        accessibilityAuthorized = AXIsProcessTrusted()
        if screenAuthorized && accessibilityAuthorized { permissionHint = "" }
    }

    func permissionSettings(screen: Bool) {
        if screen {
            _ = CGRequestScreenCaptureAccess()
        } else {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key:true] as CFDictionary)
        }
        let pane = screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        let link = URL(string:"x-apple.systempreferences:com.apple.preference.security?" + pane)!
        let opened = NSWorkspace.shared.open(link)
        permissionHint = (opened ? "" : "请手动打开系统设置 → 隐私与安全性。") +
            "如有旧条目，先点减号移除，再点加号选择 /Applications/HomeJarvis.app。授权后退出并重开。"
        refreshPermissions()
    }

    func setCloudVision(_ enabled: Bool) {
        cloudVision = enabled && brain != nil
        userDefaults?.set(enabled,forKey:"jarvis.cloudVision")
        realtimeHub.refreshSessionConfig()
    }

    func enableListener() {
        listeningEnabled = true
        retryAt = .distantPast
        maintainListener()
    }

    func maintainListener() {
        guard listeningEnabled, !binding, Date() >= retryAt else { return }
        let hosts = Self.addresses()
        if let pair = pairing {
            if hosts.contains(pair.host) { return }
            retireListener()
        }
        guard !hosts.isEmpty else { connectionStatus = "等待家庭网络"; return }
        let last = defaultsStore.string(forKey:"jarvis.listenHost")
        start(hosts.first(where: { $0 == last }) ?? hosts[0], show:false)
    }

    func resetPairing() {
        guard let host = pairing?.host else { return }
        start(host,show:true,rotate:true)
    }

    private func clearBrainSessionState() {
        generation = UUID()
        pending = nil
        job?.cancel()
        server.stop()
        watch.stop()
        conversations.removeAll()
        lastTurn.removeAll()
        lastWasHomeQuery = false
        realtimeHub.clearContext()
    }

    func applyDataPolicy(_ policy: DataPolicy, allowLAN: Bool = false) {
        self.dataPolicy = policy
        self.allowLAN = allowLAN
        Task { @MainActor in
            await mcpRegistry.updatePolicy(policy, allowLAN: allowLAN)
        }
        if !policy.allowsRealtimeCloud && (realtimeEnabled || realtimeHub.isRealtimeReady) {
            configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
        }
        if !policy.allowsCloudModels {
            if brain != nil {
                clearBrainSessionState()
                brain = nil
                cloudVision = false
                status = compatibleBrain.map { "已选择 " + $0.model } ?? "本地模式"
            }
            if let existing = compatibleBrain, !existing.endpoint.isAllowed(by: policy, allowLAN: allowLAN) {
                clearBrainSessionState()
                compatibleBrain = nil
                status = "当前数据策略已停用外部兼容模型，已切换为本地模式"
            }
        }
        let desiredRemote = effectiveRemoteHost(for: policy)
        if let pair = pairing, pair.host != "127.0.0.1", pair.remoteHost != desiredRemote {
            start(pair.host, show: false)
        }
        configRevision &+= 1
        realtimeHub.notifyModelChanged()
    }

    /// Unified bidirectional mode-switch entry shared by conversational `assistant_config`,
    /// the floating Mini Dock context menu (`QuickPalette`), and Settings (`BrainSettings`).
    /// Rejects `.realtime` without a valid OpenAI key without mutating existing state,
    /// and persists every setting so `restoreBrain()` reproduces the exact same state after restart.
    func switchDataPolicy(
        _ policy: DataPolicy,
        allowLAN: Bool? = nil,
        defaults: UserDefaults? = nil,
        compatibleStore: CompatibleSettings.CredentialStore? = nil,
        speechStore: LocalSpeechSettings.CredentialStore? = nil,
        cloudKeyLoader: ((CloudModel) -> String?)? = nil
    ) throws {
        let targetDefaults = defaults ?? defaultsStore
        let nextAllowLAN = allowLAN ?? self.allowLAN
        let targetCompatStore = compatibleStore ?? self.compatibleCredentialStore
        let targetSpeechStore = speechStore ?? self.speechCredentialStore
        let keyLoader = cloudKeyLoader ?? self.cloudKeyLoader

        switch policy {
        case .realtime:
            let openAIKey = (keyLoader(.luna) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !openAIKey.isEmpty else {
                throw Problem.message("还没有保存 OpenAI 密钥，请先在 Mac 大脑设置中填入 OpenAI 密钥后再切到实时语音模式。")
            }

            CompatibleSettings.disable(in: targetDefaults)
            compatibleBrain = nil
            BrainSettings.saveDataPolicy(.realtime, allowLAN: nextAllowLAN, to: targetDefaults)
            self.dataPolicy = .realtime
            self.allowLAN = nextAllowLAN

            let cloudBrain = resolveCloudBrainForSwitch(
                defaults: targetDefaults,
                openAIKey: openAIKey,
                keyLoader: keyLoader,
                persistSelection: true
            )
            let visionEnabled = targetDefaults.object(forKey: "jarvis.cloudVision") as? Bool ?? true
            configure(cloudBrain, vision: visionEnabled)

            let rtModel = targetDefaults.string(forKey: BrainSettings.realtimeModelPreference)
                .flatMap(RealtimeModel.init(rawValue:)) ?? realtimeModel
            let rtVoice = targetDefaults.string(forKey: BrainSettings.realtimeVoicePreference)
                .flatMap(RealtimeVoice.init(rawValue:)) ?? realtimeVoice
            targetDefaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
            targetDefaults.set(rtModel.rawValue, forKey: BrainSettings.realtimeModelPreference)
            targetDefaults.set(rtVoice.rawValue, forKey: BrainSettings.realtimeVoicePreference)
            configureRealtime(enabled: true, model: rtModel, voice: rtVoice, apiKey: openAIKey)

        case .local:
            BrainSettings.saveDataPolicy(.local, allowLAN: nextAllowLAN, to: targetDefaults)
            targetDefaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)
            self.dataPolicy = .local
            self.allowLAN = nextAllowLAN

            configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
            configure(nil, vision: false)

            if let restored = tryRestoreSavedCompatible(
                from: targetDefaults,
                store: targetCompatStore,
                policy: .local,
                allowLAN: nextAllowLAN
            ) {
                configureCompatible(restored)
            } else {
                CompatibleSettings.disable(in: targetDefaults)
            }
            restoreLocalSpeech(
                defaults: targetDefaults,
                speechStore: targetSpeechStore,
                policy: .local,
                allowLAN: nextAllowLAN
            )

        case .hybrid:
            BrainSettings.saveDataPolicy(.hybrid, allowLAN: nextAllowLAN, to: targetDefaults)
            targetDefaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)
            self.dataPolicy = .hybrid
            self.allowLAN = nextAllowLAN

            configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")

            if let existing = compatibleBrain {
                if !existing.endpoint.isAllowed(by: .hybrid, allowLAN: nextAllowLAN) {
                    clearBrainSessionState()
                    compatibleBrain = nil
                    CompatibleSettings.disable(in: targetDefaults)
                }
            }
            if compatibleBrain == nil && brain == nil {
                if let (savedModel, savedVisual) = BrainSettings.selection(targetDefaults),
                   let savedKey = keyLoader(savedModel)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !savedKey.isEmpty {
                    let effectiveVisual = (savedVisual.isGoogle == savedModel.isGoogle || !(keyLoader(savedVisual) ?? "").isEmpty)
                        ? savedVisual : savedModel.visualDefault
                    let cloudBrain = BrainSettings.brain(
                        model: savedModel,
                        visual: effectiveVisual,
                        key: savedKey,
                        loadKey: keyLoader
                    )
                    configure(cloudBrain, vision: targetDefaults.object(forKey: "jarvis.cloudVision") as? Bool ?? true)
                } else if let restored = tryRestoreSavedCompatible(
                    from: targetDefaults,
                    store: targetCompatStore,
                    policy: .hybrid,
                    allowLAN: nextAllowLAN
                ) {
                    configureCompatible(restored)
                }
            }
            restoreLocalSpeech(
                defaults: targetDefaults,
                speechStore: targetSpeechStore,
                policy: .hybrid,
                allowLAN: nextAllowLAN
            )
        }

        Task { @MainActor in
            await mcpRegistry.updatePolicy(policy, allowLAN: nextAllowLAN)
        }
        let desiredRemote = effectiveRemoteHost(for: policy)
        if let pair = pairing, pair.host != "127.0.0.1", pair.remoteHost != desiredRemote {
            start(pair.host, show: false)
        }
        configRevision &+= 1
        realtimeHub.notifyModelChanged()
    }

    private func resolveCloudBrainForSwitch(
        defaults: UserDefaults,
        openAIKey: String,
        keyLoader: (CloudModel) -> String?,
        persistSelection: Bool
    ) -> CloudBrain {
        let chosenModel: CloudModel
        let chosenVisual: CloudModel
        let chosenKey: String
        if let (savedModel, savedVisual) = BrainSettings.selection(defaults),
           let savedKey = keyLoader(savedModel)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !savedKey.isEmpty {
            chosenModel = savedModel
            let hasVisualKey = savedVisual.isGoogle == savedModel.isGoogle
                || !(keyLoader(savedVisual)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            chosenVisual = hasVisualKey ? savedVisual : savedModel.visualDefault
            chosenKey = savedKey
        } else if let existing = brain,
                  let existingKey = keyLoader(existing.model)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !existingKey.isEmpty {
            chosenModel = existing.model
            chosenVisual = existing.visualModel
            chosenKey = existingKey
        } else {
            chosenModel = .luna
            chosenVisual = CloudModel.luna.visualDefault
            chosenKey = openAIKey
        }
        if persistSelection {
            defaults.set(chosenModel.rawValue, forKey: BrainSettings.preference)
            defaults.set(chosenVisual.rawValue, forKey: BrainSettings.visualPreference)
        }
        return BrainSettings.brain(model: chosenModel, visual: chosenVisual, key: chosenKey, loadKey: keyLoader)
    }

    private func tryRestoreSavedCompatible(
        from defaults: UserDefaults,
        store: CompatibleSettings.CredentialStore,
        policy: DataPolicy,
        allowLAN: Bool
    ) -> CompatibleBrain? {
        guard let rawAddress = defaults.string(forKey: CompatibleSettings.addressPreference)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawAddress.isEmpty,
              let rawModel = defaults.string(forKey: CompatibleSettings.modelPreference)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModel.isEmpty,
              let endpoint = try? CompatibleEndpoint(rawAddress),
              endpoint.isAllowed(by: policy, allowLAN: allowLAN) else {
            return nil
        }
        defaults.set(true, forKey: CompatibleSettings.enabledPreference)
        do {
            return try CompatibleSettings.restore(
                from: defaults,
                store: store,
                policy: policy,
                allowLAN: allowLAN
            )
        } catch {
            CompatibleSettings.disable(in: defaults)
            return nil
        }
    }

    func configureLocalSpeech(
        asrMode: LocalSpeechSettings.ASRMode,
        externalASR: (any LocalASRProvider)?,
        asrEndpoint: SpeechServiceEndpoint? = nil,
        asrError: String? = nil,
        ttsMode: LocalSpeechSettings.TTSMode,
        externalTTS: (any LocalTTSProvider)?,
        ttsEndpoint: SpeechServiceEndpoint? = nil,
        ttsError: String? = nil
    ) {
        realtimeHub.localVoicePipeline.configure(
            asrMode: asrMode,
            externalASR: externalASR,
            asrEndpoint: asrEndpoint,
            asrError: asrError,
            ttsMode: ttsMode,
            externalTTS: externalTTS,
            ttsEndpoint: ttsEndpoint,
            ttsError: ttsError
        )
        realtimeHub.notifyModelChanged()
    }

    func restoreLocalSpeech(
        defaults: UserDefaults? = nil,
        speechStore: LocalSpeechSettings.CredentialStore? = nil,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil
    ) {
        let resolvedDefaults = defaults ?? defaultsStore
        let resolvedSpeechStore = speechStore ?? self.speechCredentialStore
        let effectivePolicy = policy ?? self.dataPolicy
        let effectiveAllowLAN = allowLAN ?? self.allowLAN
        let asrMode = LocalSpeechSettings.asrMode(in: resolvedDefaults)
        let ttsMode = LocalSpeechSettings.ttsMode(in: resolvedDefaults)

        var restoredASR: OpenAICompatibleASR?
        var asrError: String?
        if asrMode == .externalOpenAICompatible {
            do {
                restoredASR = try LocalSpeechSettings.restoreASR(
                    from: resolvedDefaults,
                    store: resolvedSpeechStore,
                    policy: effectivePolicy,
                    allowLAN: effectiveAllowLAN
                )
            } catch {
                asrError = error.localizedDescription
            }
        }

        var restoredTTS: OpenAICompatibleTTS?
        var ttsError: String?
        if ttsMode == .externalOpenAICompatible {
            do {
                restoredTTS = try LocalSpeechSettings.restoreTTS(
                    from: resolvedDefaults,
                    store: resolvedSpeechStore,
                    policy: effectivePolicy,
                    allowLAN: effectiveAllowLAN
                )
            } catch {
                ttsError = error.localizedDescription
            }
        }

        configureLocalSpeech(
            asrMode: asrMode,
            externalASR: restoredASR,
            asrEndpoint: restoredASR?.endpoint,
            asrError: asrError,
            ttsMode: ttsMode,
            externalTTS: restoredTTS,
            ttsEndpoint: restoredTTS?.endpoint,
            ttsError: ttsError
        )
    }

    func restoreBrain(
        defaults: UserDefaults? = nil,
        compatibleStore: CompatibleSettings.CredentialStore? = nil,
        speechStore: LocalSpeechSettings.CredentialStore? = nil,
        cloudKeyLoader: ((CloudModel) -> String?)? = nil
    ) {
        guard !restored else { return }
        restored = true
        let defaults = defaults ?? defaultsStore
        let compatibleStore = compatibleStore ?? self.compatibleCredentialStore
        let speechStore = speechStore ?? self.speechCredentialStore
        let cloudKeyLoader = cloudKeyLoader ?? self.cloudKeyLoader
        userDefaults = defaults
        self.compatibleCredentialStore = compatibleStore
        self.speechCredentialStore = speechStore
        self.cloudKeyLoader = cloudKeyLoader
        movieFullScreen = defaults.object(forKey:"jarvis.movieFullScreen") as? Bool ?? true
        automatic = defaults.object(forKey:"jarvis.autoDesktop") as? Bool ?? true
        confirmationMode = ExecutionPolicy.loadConfirmationMode(in: defaults)
        restrictToBoundTargets = ExecutionPolicy.loadRestrictToBoundTargets(in: defaults)
        persona = AssistantPersona.load(from: defaults)
        wakeWordConfig = WakeWordConfig.load(from: defaults)
        wakeWordEngine.updateConfig(wakeWordConfig)
        roomAliases = RoomAliasStore.load(from: defaults)
        librarySearchRoots = LibrarySearchSettings.loadRoots(from: defaults)
        imageGenerationSettings = ImageGenerationSettings.load(from: defaults)

        let resolvedPolicy = BrainSettings.dataPolicy(defaults, loadKey: cloudKeyLoader)
        let resolvedAllowLAN = BrainSettings.allowLAN(defaults)
        dataPolicy = resolvedPolicy
        allowLAN = resolvedAllowLAN
        allowRemoteInLocalPreference = BrainSettings.savedAllowRemoteInLocal(defaults)
        Task { @MainActor in
            await mcpRegistry.updatePolicy(resolvedPolicy, allowLAN: resolvedAllowLAN)
        }

        restoreLocalSpeech(
            defaults: defaults,
            speechStore: speechStore,
            policy: resolvedPolicy,
            allowLAN: resolvedAllowLAN
        )

        // When the user explicitly switched to `.realtime`, never let a stale `CompatibleSettings.enabled`
        // flag trap startup back in local compatible mode if an OpenAI key is available.
        // Strictly avoid touching `cloudKeyLoader` outside `.realtime` (or when realtime is explicitly disabled).
        let realtimeExplicitlyDisabled = (defaults.object(forKey: BrainSettings.realtimeEnabledPreference) as? Bool) == false
        var cachedOpenAIKey: String?
        func loadOpenAIKeyOnce() -> String {
            if let cached = cachedOpenAIKey { return cached }
            let loaded = (cloudKeyLoader(.luna) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            cachedOpenAIKey = loaded
            return loaded
        }

        let explicitRealtimePolicy = BrainSettings.savedDataPolicy(defaults) == .realtime
        let preferRealtimeOverStaleCompatible: Bool
        if explicitRealtimePolicy && !realtimeExplicitlyDisabled && CompatibleSettings.enabled(in: defaults) {
            let key = loadOpenAIKeyOnce()
            if !key.isEmpty {
                CompatibleSettings.disable(in: defaults)
                preferRealtimeOverStaleCompatible = true
            } else {
                preferRealtimeOverStaleCompatible = false
            }
        } else {
            preferRealtimeOverStaleCompatible = false
        }

        if CompatibleSettings.enabled(in: defaults) {
            desktopEnabled = defaults.object(forKey:"jarvis.desktop") as? Bool ?? false
            do {
                let service = try CompatibleSettings.restore(
                    from: defaults,
                    store: compatibleStore,
                    policy: resolvedPolicy,
                    allowLAN: resolvedAllowLAN
                )
                configureCompatible(service)
            } catch {
                clearBrainSessionState()
                brain = nil
                compatibleBrain = nil
                cloudVision = false
                realtimeEnabled = false
                realtimeHub.configure(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
                status = "兼容服务配置无效，未回落云端：" + error.localizedDescription
            }
            return
        }

        guard resolvedPolicy.allowsCloudModels else {
            desktopEnabled = defaults.object(forKey:"jarvis.desktop") as? Bool ?? false
            brain = nil
            compatibleBrain = nil
            cloudVision = false
            realtimeEnabled = false
            realtimeHub.configure(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
            return
        }

        let selection = BrainSettings.selection(defaults)
        let shouldAutoPopulateRealtimeCloud = explicitRealtimePolicy && !realtimeExplicitlyDisabled && selection == nil
        desktopEnabled = defaults.object(forKey:"jarvis.desktop") as? Bool
            ?? (selection != nil || preferRealtimeOverStaleCompatible || shouldAutoPopulateRealtimeCloud)
        if let (model,visual) = selection {
            configure(
                BrainSettings.brain(
                    model: model,
                    visual: visual,
                    key: cloudKeyLoader(model) ?? "",
                    loadKey: cloudKeyLoader
                ),
                vision: defaults.object(forKey:"jarvis.cloudVision") as? Bool ?? true
            )
        } else if shouldAutoPopulateRealtimeCloud || preferRealtimeOverStaleCompatible {
            let key = loadOpenAIKeyOnce()
            if !key.isEmpty {
                let cloudBrain = resolveCloudBrainForSwitch(
                    defaults: defaults,
                    openAIKey: key,
                    keyLoader: cloudKeyLoader,
                    persistSelection: false
                )
                configure(cloudBrain, vision: defaults.object(forKey:"jarvis.cloudVision") as? Bool ?? true)
            }
        }
        if resolvedPolicy.allowsRealtimeCloud,
           defaults === UserDefaults.standard
            || defaults.object(forKey: BrainSettings.realtimeEnabledPreference) != nil
            || explicitRealtimePolicy {
            let rt = BrainSettings.realtimeSelection(defaults, loadKey: { model in
                model == .luna ? loadOpenAIKeyOnce() : cloudKeyLoader(model)
            })
            configureRealtime(enabled: rt.enabled, model: rt.model, voice: rt.voice,
                              apiKey: rt.enabled ? loadOpenAIKeyOnce() : "")
        } else {
            configureRealtime(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
        }
    }

    func configureRealtime(enabled: Bool, model: RealtimeModel, voice: RealtimeVoice, apiKey: String) {
        let hasKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        realtimeEnabled = enabled && hasKey && compatibleBrain == nil && dataPolicy.allowsRealtimeCloud
        realtimeModel = model
        realtimeVoice = voice
        realtimeHub.configure(enabled: realtimeEnabled, model: model, voice: voice,
                              apiKey: realtimeEnabled ? apiKey : "")
    }

    func configureCompatible(_ service: CompatibleBrain) {
        clearBrainSessionState()
        brain = nil
        compatibleBrain = service
        cloudVision = false
        realtimeEnabled = false
        realtimeHub.configure(enabled: false, model: realtimeModel, voice: realtimeVoice, apiKey: "")
        status = "已选择 " + service.model
    }

    func configure(_ service: CloudBrain?, vision: Bool) {
        clearBrainSessionState()
        compatibleBrain = nil
        brain = service
        if service != nil {
            if let userDefaults, userDefaults.object(forKey:"jarvis.desktop") == nil { desktopEnabled = true }
            setCloudVision(vision)
        } else { cloudVision = false }
        status = service.map { "已选择 " + $0.model.label } ?? "本地模式"
        realtimeHub.refreshSessionConfig()
        realtimeHub.notifyModelChanged()
    }

    func shortcutCommand(_ text: String) async -> String {
        await handle(text: text, shortcut: true).message
    }

    private static func received(_ text: String) -> String {
        "Mac 收到「" + (text.isEmpty ? "（空）" : text) + "」 · "
    }
    let server = ModelServer()
    var status = "可以开始了"
    let watch = WindowWatch()
    private var focusedEarly = false
    private var previousTarget:NSRunningApplication?
    var target: NSRunningApplication? {
        didSet {
            if busy, desktopEnabled, cloudVision, let target { watch.follow(target) }
        }
    }
    var homeSettingsVisible = false
    var catalog:HomeCatalog?
    var catalogNotice = "尚未同步"
    var catalogSyncing = false
    @ObservationIgnored var catalogRevision = UUID()
    @ObservationIgnored var syncDue = Date.distantPast
    var rooms: [RoomLighting: String] = [:] {
        didSet { realtimeHub.refreshSessionConfig() }
    }
    var roomAliases: [String: [String]] = [:] {
        didSet { realtimeHub.refreshSessionConfig() }
    }
    var bindings: [HomeBinding] = [] {
        didSet { realtimeHub.refreshSessionConfig() }
    }
    var discoveredHomeBindings = [HomeBinding]() {
        didSet { realtimeHub.refreshSessionConfig() }
    }
    var confirmationMode: ExecutionConfirmationMode = .defaultMode {
        didSet {
            if let userDefaults {
                ExecutionPolicy.saveConfirmationMode(confirmationMode, in: userDefaults)
            } else if restored {
                ExecutionPolicy.saveConfirmationMode(confirmationMode, in: defaultsStore)
            }
        }
    }
    var restrictToBoundTargets: Bool = false {
        didSet {
            if let userDefaults {
                ExecutionPolicy.saveRestrictToBoundTargets(restrictToBoundTargets, in: userDefaults)
            } else if restored {
                ExecutionPolicy.saveRestrictToBoundTargets(restrictToBoundTargets, in: defaultsStore)
            }
            realtimeHub.refreshSessionConfig()
        }
    }
    var effectiveHomeBindings: [HomeBinding] {
        let catalogControls = catalog?.devices.flatMap(\.controls) ?? []
        let allDiscovered = discoveredHomeBindings + catalogControls
        return ExecutionPolicy.effectiveBindings(
            bound: bindings,
            discovered: allDiscovered,
            restrictToBoundTargets: restrictToBoundTargets
        )
    }
    struct MacDangerousApproval {
        let id = UUID()
        let expires = ContinuousClock.now + .seconds(45)
        let operation: MacDangerousOperation
        let target: String?
        let sentence: String
        let prompt: String

        var summary: String {
            if let target, !target.isEmpty {
                return "\(operation.label) · \(target)"
            }
            return operation.label
        }
    }

    struct FamilySceneApproval {
        let id = UUID()
        let expires = ContinuousClock.now + .seconds(45)
        let scene: FamilyScene
        let steps: [FamilySceneAction]
        let resolvedHome: [HomeResolvedStep]
        let sentence: String
        let prompt: String

        var summary: String {
            "情景「\(scene.name)」(\(steps.count) 步)"
        }
    }

    struct SpeakerAnnounceApproval {
        let id = UUID()
        let expires = ContinuousClock.now + .seconds(45)
        let resolved: SpeakerResolvedAnnouncement
        let sentence: String
        let prompt: String

        var summary: String {
            "音箱播报「\(resolved.targetNamesSummary)」"
        }
    }

    var hub:HomeHub?
    enum Approval {
        case desktop(Desktop.Proposal)
        case home(HomeApproval)
        case macDangerous(MacDangerousApproval)
        case familyScene(FamilySceneApproval)
        case speakerAnnounce(SpeakerAnnounceApproval)
        var id:UUID {
            switch self {
            case .desktop(let item): item.id
            case .home(let item): item.id
            case .macDangerous(let item): item.id
            case .familyScene(let item): item.id
            case .speakerAnnounce(let item): item.id
            }
        }
        var summary:String {
            switch self {
            case .desktop(let item): item.summary
            case .home(let item): item.summary
            case .macDangerous(let item): item.summary
            case .familyScene(let item): item.summary
            case .speakerAnnounce(let item): item.summary
            }
        }
    }
    var pending: Approval?
    var busy = false
    var pairing: Pairing?
    var showCode = false
    var desktopEnabled = false {
        didSet {
            if restored && (brain != nil || desktopEnabled || userDefaults?.object(forKey:"jarvis.desktop") != nil) {
                userDefaults?.set(desktopEnabled,forKey:"jarvis.desktop")
            }
            if !desktopEnabled { pending = nil; target = nil; previousTarget = nil; server.stop() }
            realtimeHub.refreshSessionConfig()
        }
    }
    private var generation = UUID()

    var remoteHost: String {
        get { defaultsStore.string(forKey: "jarvis.remoteHost") ?? "" }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultsStore.set(clean, forKey: "jarvis.remoteHost")
            configRevision &+= 1
            if let host = pairing?.host, host != "127.0.0.1" {
                start(host, show: false)
            }
        }
    }

    /// True when `.local` mode currently permits private remote-to-home fallback (either explicitly enabled,
    /// or implicitly authorized because a private Tailscale `100.64.0.0/10` / `.ts.net` address is configured
    /// without an explicit `false` override). Never permits external cloud AI models.
    var isRemoteAllowedInLocal: Bool {
        if let pref = allowRemoteInLocalPreference {
            return pref
        }
        let configured = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return !configured.isEmpty && DataPolicy.isTailscaleRemoteHost(configured)
    }

    func setAllowRemoteInLocal(_ allowed: Bool, defaults: UserDefaults? = nil) {
        let targetDefaults = defaults ?? defaultsStore
        BrainSettings.saveAllowRemoteInLocal(allowed, to: targetDefaults)
        allowRemoteInLocalPreference = allowed
        configRevision &+= 1
        if let pair = pairing, pair.host != "127.0.0.1", pair.remoteHost != effectiveRemoteHost(for: dataPolicy) {
            start(pair.host, show: false)
        }
    }

    /// Resolves the effective remote host to advertise & bind under `policy`, or `nil` if single-NIC LAN only.
    func effectiveRemoteHost(for policy: DataPolicy? = nil) -> String? {
        let activePolicy = policy ?? dataPolicy
        let configured = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !configured.isEmpty, Pairing.isValidRemoteHost(configured) else { return nil }
        guard activePolicy.allowsRemoteFallback(
            explicitPreference: allowRemoteInLocalPreference,
            remoteHost: configured
        ) else { return nil }
        return configured
    }

    func start(_ host: String, show: Bool = true, rotate: Bool = false) {
        let loopback = host == "127.0.0.1"
        guard loopback || Self.addresses().contains(host) else { return }
        do {
            let stored = loopback ? nil : try PairingStore.load()
            let fresh = stored == nil || rotate
            let key = fresh ? Remote.newKey() : stored!
            guard key.count == 32 else { throw CocoaError(.coderInvalidValue) }
            if fresh && !loopback { try PairingStore.save(key) }
            retireListener()
            binding = true
            listeningEnabled = !loopback
            let configured = defaultsStore.integer(forKey:"jarvis.listenPort")
            let port: UInt16 = (1024...65535).contains(configured) && configured != 8787 ? UInt16(configured) : 8788
            let activeRemote = loopback ? nil : effectiveRemoteHost(for: dataPolicy)
            connectionStatus = "正在连接"
            revealNextCode = revealNextCode || show
            remote.dictation = { [weak self] id,input,progress in
                guard let self else { return Feedback("已停止",warning:true) }
                self.showCode = false
                self.lastPhoneContact = Date()
                return await self.handle(.dictation(id),progress:progress,input:input)
            }
            remote.live = { [weak self] input,progress in
                guard let self else { return Feedback("已停止",warning:true) }
                self.showCode = false
                self.lastPhoneContact = Date()
                return await self.handle(.live,progress:progress,input:input)
            }
            remote.realtimeSession = { [weak self] link in
                guard let self else { return }
                await self.realtimeHub.attach(link)
            }
            try remote.start(host:host,port:loopback ? 0 : port,key:key,remoteHost:activeRemote) { [weak self] pair in
                guard let self else { return }
                self.binding = false
                self.pairing = pair
                self.showCode = self.revealNextCode && pair != nil
                if let pair {
                    self.revealNextCode = false
                    if !loopback { self.defaultsStore.set(host,forKey:"jarvis.listenHost") }
                    let suffix = pair.remoteHost != nil ? " + 远程" : ""
                    self.connectionStatus = "在线 · \(host):\(pair.port)\(suffix)"
                } else {
                    self.connectionStatus = "监听失败，正在重试"
                    self.retryAt = Date().addingTimeInterval(5)
                }
            } handle: { [weak self] request, progress in
                guard let self else { return Feedback("已停止",warning:true) }
                self.showCode = false
                self.lastPhoneContact = Date()
                if case .ping = request { return Feedback("已连接") }
                return await self.handle(request, progress:progress)
            }
        } catch {
            binding = false
            retryAt = Date().addingTimeInterval(10)
            connectionStatus = "启动失败，请检查钥匙串与监听端口"
        }
    }

    private func retireListener() {
        generation = UUID()
        conversations[.native] = nil
        realtimeHub.stopAll()
        remote.stop()
        binding = false
        pairing = nil
        lastPhoneContact = nil
        pending = nil
        showCode = false
    }

    func stop() {
        activeDesktopCancelToken?.cancel()
        activeDesktopCancelToken = nil
        listeningEnabled = false
        retireListener()
        connectionStatus = "已停止"
    }

    @ObservationIgnored private var reportEvent: ((String, Bool, JarvisActivity) -> Void)?
    @ObservationIgnored private var thoughtIndex = 0

    private func reportStep(_ text:String, _ completed:Bool = false, activity:JarvisActivity = .acting) {
        reportEvent?(text, completed, activity)
    }

    private func thinkingPhrase() -> String {
        let lines = ["我想想…", "嗯，让我想一下…", "让我想想…"]
        defer { thoughtIndex = (thoughtIndex + 1) % lines.count }
        return lines[thoughtIndex]
    }

    @ObservationIgnored private var job: Task<Feedback,Never>?

    // A replacement waits for the old task to release its input focus and tools.
    func steer(_ text:String) async {
        guard pending == nil else { return }
        if let previous = job {
            interrupt()
            let token = generation
            _ = await previous.value
            while job == previous { await Task.yield() }
            guard generation == token, job == nil else { return }
        }
        _ = await handle(text:text)
    }

    private var activeChannel: Channel?

    func cancelActiveDesktopAgent() {
        activeDesktopCancelToken?.cancel()
        activeDesktopCancelToken = nil
        if job != nil || pending != nil {
            interrupt()
        }
    }

    func interrupt(keepListening:Bool = false) {
        activeDesktopCancelToken?.cancel()
        activeDesktopCancelToken = nil
        microphone.cancel()
        if !keepListening { talk.stop() }
        guard job != nil || pending != nil else { return }
        generation = UUID()
        pending = nil
        if activeChannel == .native, let turn = history.turns.last, turn.stage != nil {
            let memory = turn.request + " → 已中断，不要继续。已做：" + turn.actions.joined(separator:"，")
            remember(memory,channel:.native)
        }
        job?.cancel()
        status = "已停止后续操作"
        history.update(Feedback(status,warning:true))
        onFeedback?(Feedback(status,warning:true))
    }

    func handle(
        _ request: Request? = nil,
        text: String = "",
        shortcut: Bool = false,
        turnID: UUID? = nil,
        progress: Remote.Progress? = nil,
        input: Remote.Voice? = nil,
        recordAudit: Bool = true,
        auditSource: AuditSource = .mac,
        onAssistantDelta: (@Sendable (String) async -> Void)? = nil
    ) async -> Feedback {
        if case .interrupt(let id) = request {
            guard activeTurn == id else { return Feedback("原任务已结束",warning:true) }
            interrupt(keepListening:true)
            return Feedback("已停止后续操作",warning:true)
        }
        if case .stop = request {
            interrupt()
            return Feedback("已停止后续操作",warning:true)
        }
        if let activeToken = activeDesktopCancelToken {
            let candidateStop: String
            if case .text(let raw) = request {
                candidateStop = raw
            } else {
                candidateStop = text
            }
            if DesktopAgentCancellationToken.isUserStopPhrase(candidateStop) {
                activeToken.cancel()
                interrupt()
                return Feedback("好的，已停止后续桌面操作。", warning: true)
            }
        }
        guard job == nil else { return Feedback("正在处理上一条指令",warning:true) }
        if case .dictation(let id) = request {
            activeTurn = id
        }
        let auditStart = ContinuousClock.now
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return Feedback("已停止",warning:true) }
            return await self.process(
                request,
                text:text,
                shortcut:shortcut,
                turnID:turnID,
                progress:progress,
                input:input,
                auditSource: auditSource,
                onAssistantDelta: onAssistantDelta
            )
        }
        job = task
        defer { job = nil; activeTurn = nil }
        let feedback = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if recordAudit && !visionAuditRecordedThisTurn && !configAuditRecordedThisTurn {
            let skipAudit: Bool
            switch request {
            case .ping, .stop, .interrupt, .realtimeSession: skipAudit = true
            default: skipAudit = false
            }
            if !skipAudit {
                let comps = auditStart.duration(to: .now).components
                let elapsedMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
                let rawSummary: String
                switch request {
                case .text(let s), .conversation(let s): rawSummary = s
                case .imageQuestion(let q, _): rawSummary = "[图片] " + q
                case .confirm: rawSummary = "确认操作"
                case .cancel: rawSummary = "取消操作"
                case .audio, .live, .dictation: rawSummary = feedback.transcript ?? "语音指令"
                case nil: rawSummary = text
                default: rawSummary = text
                }
                let route = lastTurnRoute
                let outbound = resolvedAuditOutbound(route: route, usedHomeAssistant: lastTurnUsedHomeAssistant)
                let answerSnippet = feedback.answer ?? feedback.message
                let combinedSummary = rawSummary.isEmpty ? answerSnippet : "\(rawSummary) → \(answerSnippet)"
                let isCanceled = feedback.message.contains("已停止") || feedback.message.contains("已取消")
                let actionsExecuted = feedback.actions ?? []
                let requiresAction = CompatibleResponseGuard.detectActionIntent(rawSummary, bindings: effectiveHomeBindings) != nil
                let verified = AuditLogEntry.resolveVerified(
                    actionsExecuted: actionsExecuted,
                    warning: feedback.warning == true,
                    canceled: isCanceled,
                    requiresActionExecution: requiresAction
                )
                let entry = AuditLogEntry(
                    memberName: memberName.isEmpty ? "默认成员" : memberName,
                    source: auditSource,
                    route: route,
                    outbound: outbound,
                    summary: combinedSummary,
                    actionsExecuted: actionsExecuted,
                    verified: verified,
                    latencyMs: elapsedMs,
                    canceled: isCanceled
                )
                recordAuditEntry(entry)
            }
        }
        return feedback
    }

    func resolvedAuditOutbound(route: AuditRoute, usedHomeAssistant: Bool) -> AuditOutbound {
        if dataPolicy == .local {
            return usedHomeAssistant ? .lanHomeAssistant : .none
        }
        if route == .cloud || route == .realtime {
            return .cloud
        }
        return usedHomeAssistant ? .lanHomeAssistant : .none
    }

    private func process(
        _ request: Request?,
        text: String,
        shortcut: Bool,
        turnID: UUID?,
        progress: Remote.Progress?,
        input: Remote.Voice?,
        auditSource: AuditSource = .mac,
        onAssistantDelta: (@Sendable (String) async -> Void)? = nil
    ) async -> Feedback {
        guard !busy, !shortcut || pending == nil else {
            return Feedback((shortcut ? Self.received(text) : "") + "正在处理上一条指令")
        }
        if case .conversation = request { handsFreeTurn = true }
        if case .dictation = request { handsFreeTurn = true }
        if talk.enabled && (activeTurn == nil || localTurn != activeTurn) { talk.stop() }
        defer { handsFreeTurn = false }
        func beginHistoryTurn(_ title: String) {
            if let turnID {
                history.beginTurn(id: turnID, request: title, stage: "稍等一下…", activity: .thinking)
            } else {
                history.begin(title)
            }
        }
        switch request {
        case .ping, .stop, .interrupt, .realtimeSession: return Feedback("已连接")
        case .audio, .live, .dictation: beginHistoryTurn("语音指令")
        case .text(let original), .conversation(let original): beginHistoryTurn(String(original.prefix(240)))
        case .imageQuestion(let question, _):
            let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
            beginHistoryTurn("[图片] " + (q.isEmpty ? "看图提问" : String(q.prefix(220))))
        case .confirm: beginHistoryTurn("确认这一步")
        case .cancel: beginHistoryTurn("取消这一步")
        case nil: beginHistoryTurn(String(text.prefix(240)))
        }
        let historyTurnID = history.turns.last?.id
        busy = true
        lastTurnUsedFastPath = false
        lastTurnRoute = .fastPath
        lastTurnUsedHomeAssistant = false
        visionAuditRecordedThisTurn = false
        configAuditRecordedThisTurn = false
        defer {
            if history.turns.last?.id == historyTurnID, history.turns.last?.stage != nil {
                history.update(Feedback("已停止",warning:true))
            }
            if CommandLine.arguments.contains("--device-status") {
                CloudSetup.metrics(frames:watch.frames,changes:watch.changes)
            }
            expandThisTurn = false
            focusedEarly = false
            watch.stop()
            busy = false
            reportEvent = nil
        }
        let usageBefore = UsageMeter.shared.snapshot()
        let live = LiveSpeech()
        let prior = target
        let foreground = NSWorkspace.shared.frontmostApplication

        var keepPreview = false
        defer {
            if !keepPreview {
                if live.attempted { target = prior }
                live.restore()
            }
        }
        let session = generation
        let shortSession = shortcutID
        let channel: Channel = shortcut ? .shortcuts : .native
        activeChannel = channel
        defer { activeChannel = nil }
        var phoneScene:String?
        var receipt = ""
        var transcript: String?
        var confidence: String?
        var actions = [String]()
        let provider = (shortcut && brain == nil) ? "本地模式" : activeModelLabel
        var stage = ""
        var activity = JarvisActivity.acting
        var observing: String?
        reportEvent = { [weak self] message, completed, phase in
            guard let self, self.generation == session else { return }
            stage = message
            activity = phase
            observing = self.watch.frames > 0 ? self.watch.name : nil
            if completed { actions.append(message) }
            self.status = message
            let event = Feedback(message,transcript:transcript,confidence:confidence,answer:message,
                                 actions:actions,provider:provider,inProgress:true,activity:phase,observing:observing)
            self.history.update(event)
            self.onFeedback?(event)
            progress?(event)
        }
        // Reflect window changes without interrupting reading or scrolling on every frame.
        let pulse = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(650)) } catch { return }
                guard let self, self.generation == session else { return }
                let window = self.watch.frames > 0 ? self.watch.name : nil
                if observing != window, !stage.isEmpty {
                    self.reportStep(stage,activity:activity)
                }
            }
        }
        defer { pulse.cancel() }
        if brain == nil && (compatibleBrain == nil || shortcut) { reportStep("我来看看…") }
        func reply(_ answer: String, warning: Bool = false, attachments: [MediaAttachment]? = nil) -> Feedback {
            guard generation == session else { return Feedback("已停止", warning:true) }
            let details = ([answer] + actions).joined(separator: "\n")
            status = receipt + details
            let response = Feedback(status,pending:pending?.id,transcript:transcript,confidence:confidence,
                                    answer:answer,actions:actions,provider:provider,warning:warning,
                                    usage:UsageMeter.shared.receipt(since:usageBefore),phoneScene:phoneScene,
                                    attachments: attachments)
            history.update(response)
            onFeedback?(response)
            return response
        }
        func readHomeStatuses(_ items: [HomeOperation], targets: HomeTargets?, sentence: String) async throws -> Feedback {
            guard let hub else { throw Problem.message("请在「米家」中连接 Home Assistant") }
            lastTurnUsedHomeAssistant = true
            let names = items.map { targets?.displayName($0.device) ?? $0.device.name }
            let subject = names.count > 2 ? "这几台设备" : names.joined(separator:"和")
            reportStep("我查一下" + subject + "的状态…",activity:.looking)
            let results = try await hub.readStatuses(items.map(\.device))
            guard session == generation else { return Feedback("已停止",warning:true) }
            for result in results { reportStep(result,true) }
            // Retain referents only, never HA identifiers, addresses or physical state.
            remember(sentence + " → 已查询" + items.map { $0.device.name }.joined(separator:"、"),channel:channel,homeQuery:true)
            let answers = zip(items,results).map { item, result in
                let name = targets?.displayName(item.device) ?? item.device.name
                if result == item.device.name + "已开" { return name + "开着呢。" }
                if result == item.device.name + "已关" { return name + "现在是关着的。" }
                return result + "。"
            }
            if items.count >= 3 {
                var onNames = [String]()
                var offCount = 0
                var otherDetails = [String]()
                for (item, result) in zip(items, results) {
                    let name = targets?.displayName(item.device) ?? item.device.name
                    if result == item.device.name + "已开" || result.hasPrefix(item.device.name + "已开，") {
                        onNames.append(name)
                    } else if result == item.device.name + "已关" {
                        offCount += 1
                    } else {
                        otherDetails.append(result)
                    }
                }
                if otherDetails.isEmpty {
                    if onNames.isEmpty {
                        return reply("家里的 \(items.count) 台设备目前都是关着的。")
                    }
                    if offCount == 0 {
                        return reply("\(onNames.joined(separator: "、"))目前都开着。")
                    }
                    return reply("目前\(onNames.joined(separator: "、"))开着，其余 \(offCount) 台设备都是关着的。")
                }
            }
            return reply(answers.joined())
        }
        func executeHome(_ home:HomeApproval) async throws -> Feedback {
            let activePool = effectiveHomeBindings
            guard ContinuousClock.now < home.expires, let hub,
                  home.items.allSatisfy({ activePool.contains($0.device) }) else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            lastTurnUsedHomeAssistant = true
            reportStep("我先看看设备在不在线…",activity:.looking)
            try await hub.validateBatch(home.items.map(\.device))
            var spokenReplies = [String]()
            for item in home.items {
                try Task.checkCancellation()
                guard session == generation, effectiveHomeBindings.contains(item.device), ContinuousClock.now < home.expires
                else { throw Problem.message("操作已取消，未继续执行。") }
                let phrase = item.call.action == .homeBrightness ? "我来把" : "我来"
                reportStep(phrase + item.description + "…")
                let outcome = try await hub.executeAndVerify(item)
                guard session == generation else { return Feedback("已停止",warning:true) }
                reportStep(outcome.detail, true)
                if !outcome.verified {
                    // Fail-Fast: stop immediately and never execute subsequent write steps.
                    let prefix = spokenReplies.isEmpty ? "" : spokenReplies.joined()
                    return reply(prefix + outcome.spokenReply, warning: true)
                }
                spokenReplies.append(outcome.spokenReply)
            }
            remember(home.sentence + " → " + home.summary,channel:channel)
            if home.items.count >= 3,
               let firstAction = home.items.first?.call.action,
               home.items.allSatisfy({ $0.call.action == firstAction }) {
                let preview = home.items.prefix(2).map(\.displayName).joined(separator: "、")
                switch firstAction {
                case .homeOff:
                    return reply("\(preview)等 \(home.items.count) 台设备都已经关上了。")
                case .homeOn:
                    return reply("\(preview)等 \(home.items.count) 台设备都已经打开了。")
                default:
                    return reply("\(preview)等 \(home.items.count) 台设备都已经调整好了。")
                }
            }
            return reply(spokenReplies.isEmpty ? actions.joined(separator:"，") : spokenReplies.joined())
        }
        func dispatchHomeSteps(
            _ steps: [ToolCall],
            entry: ExecutionEntry,
            targets: HomeTargets?,
            sentence: String
        ) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请使用原生遥控器") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let activePool = effectiveHomeBindings
            var displayMap = [String: String]()
            if let targets {
                for device in activePool {
                    displayMap[device.name] = targets.displayName(device)
                }
            }
            let decision = ExecutionPolicy.evaluate(
                steps,
                entry: entry,
                bindings: bindings,
                discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
                rooms: rooms,
                displayNames: displayMap,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: activeMemberRole,
                catalog: catalog,
                roomAliases: roomAliases
            )
            switch decision {
            case .deny(let message):
                return reply(message, warning: true)
            case .allow(let risk, let resolved):
                let ops = resolved.map(HomeOperation.init(resolved:))
                guard let first = ops.first else {
                    return reply("好的。")
                }
                if risk == .readOnly {
                    return try await readHomeStatuses(ops, targets: targets, sentence: sentence)
                }
                if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                    return reply("好的，先不动设备。")
                }
                if let name = first.device.phoneName {
                    guard request != nil else { return reply("请从已配对的 iPhone 发起「" + first.device.name + "」，并在手机上确认") }
                    phoneScene = name
                    return reply("待手机确认 · " + first.description + "。请核对快捷指令「" + name + "」")
                }
                guard hub != nil else { throw Problem.message("请在「米家」中连接 Home Assistant") }
                let approval = HomeApproval(items: resolved, sentence: sentence)
                return try await executeHome(approval)
            case .requireConfirmation(_, let prompt, let resolved):
                if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                    return reply("好的，先不动设备。")
                }
                let writeOps = resolved.filter { $0.call.action != .homeStatus }
                if let first = writeOps.first, let name = first.device.phoneName {
                    guard request != nil else { return reply("请从已配对的 iPhone 发起「" + first.device.name + "」，并在手机上确认") }
                    phoneScene = name
                    return reply("待手机确认 · " + first.description + "。请核对快捷指令「" + name + "」")
                }
                guard let hub else { throw Problem.message("请在「米家」中连接 Home Assistant") }
                try await hub.validateBatch(writeOps.map(\.device))
                guard session == generation else { return Feedback("已停止", warning: true) }
                let approval = HomeApproval(items: writeOps, sentence: sentence, prompt: prompt)
                present(.home(approval))
                return reply(prompt)
            }
        }
        func executeMemorySteps(_ steps: [ToolCall], sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器来管理记忆。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let memoryDecision = ExecutionPolicy.evaluate(
                steps,
                entry: .standard,
                bindings: bindings,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: activeMemberRole
            )
            if case .deny(let message) = memoryDecision {
                return reply(message, warning: true)
            }
            guard steps.count == 1, let step = steps.first, step.action.isMemory else {
                return reply("记住或忘掉事情请一次说一条。", warning: true)
            }
            let currentMember = activeMember?.memoryMemberKey ?? (memberName.isEmpty ? nil : memberName)
            switch step.action {
            case .memoryRemember:
                if ExecutionPolicy.isMemoryWriteSuppressedByUtterance(sentence) {
                    return reply("好的，这条我先不记下来。")
                }
                let scope: MemoryScope
                if let activeMember, activeMember.role.isRestricted {
                    scope = activeMember.effectiveMemoryScope()
                } else {
                    scope = MemoryScope.parse(step.scope, member: currentMember)
                }
                let saved = try await memoryStore.rememberFact(step.text, scope: scope)
                await realtimeHub.reloadExtensionContext(pushSessionUpdate: false)
                reportStep("已记住：\(saved.displayFact)", true)
                remember(sentence + " → 已记住：" + saved.displayFact, channel: channel)
                return reply("好，记住了。")
            case .memoryRecall:
                let hits = step.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? await memoryStore.list(member: currentMember)
                    : await memoryStore.search(query: step.text, member: currentMember, limit: 5)
                if hits.isEmpty {
                    let answer = "我这边暂时还没记过这个，你可以直接告诉我让我记住。"
                    remember(sentence + " → " + answer, channel: channel)
                    return reply(answer)
                }
                let summaryItems = hits.prefix(3).map(\.displayFact).joined(separator: "；")
                let spoken = hits.count == 1
                    ? "我记得，\(summaryItems)。"
                    : "我记得这些：\(summaryItems)。"
                reportStep("查到 \(hits.count) 条本机记忆", true, activity: .looking)
                remember(sentence + " → " + spoken, channel: channel)
                return reply(spoken)
            case .memoryForget:
                let removed = try await memoryStore.forget(keyOrID: step.text, member: currentMember)
                if removed {
                    await realtimeHub.reloadExtensionContext(pushSessionUpdate: false)
                    reportStep("已从本机遗忘：\(step.text)", true)
                    let answer = "好，这条我帮你在本地忘掉了。"
                    remember(sentence + " → " + answer, channel: channel)
                    return reply(answer)
                }
                let answer = "我翻了一下本机记忆，没找到相关那条。"
                remember(sentence + " → " + answer, channel: channel)
                return reply(answer)
            default:
                return reply("这个操作我暂时还办不到。", warning: true)
            }
        }
        func executeConfirmedMacDangerous(_ approval: MacDangerousApproval) async throws -> Feedback {
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            let message: String
            if let dangerousMacHandler {
                message = try await dangerousMacHandler(approval.operation, approval.target)
            } else {
                message = "出于系统安全保护，「\(approval.operation.label)」请在 Mac 本机系统菜单中手动完成。"
            }
            reportStep(message, true)
            remember(approval.sentence + " → " + message, channel: channel)
            return reply(message)
        }
        func executeMacOrLibrarySteps(_ steps: [ToolCall], entry: ExecutionEntry, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器来执行这项操作。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let decision = ExecutionPolicy.evaluate(
                steps,
                entry: entry,
                bindings: bindings,
                discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
                rooms: rooms,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: activeMemberRole
            )
            switch decision {
            case .deny(let message):
                return reply(message, warning: true)
            case .requireConfirmation(_, let prompt, _):
                if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                    return reply("好的，先不执行。")
                }
                guard let only = steps.first, let op = MacDangerousOperation(rawValue: only.text) else {
                    return reply("这个高危操作暂时无法确认。", warning: true)
                }
                let approval = MacDangerousApproval(
                    operation: op,
                    target: only.scope,
                    sentence: sentence,
                    prompt: prompt
                )
                present(.macDangerous(approval))
                return reply(prompt)
            case .allow:
                guard let only = steps.first else { return reply("好的。") }
                switch only.action {
                case .macSystemStatus:
                    let spoken = await queryMacSystemStatusSummary()
                    reportStep(spoken, true, activity: .looking)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .macOpenApp:
                    if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                        return reply("好的，先不打开应用。")
                    }
                    let spoken = try await macControl.openWhitelistedApp(only.text)
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .librarySearch:
                    let category = LibraryFileCategory.parseFilter(only.scope)
                    let outcome = librarySearchEngine.search(
                        query: only.text,
                        roots: librarySearchRoots,
                        category: category
                    )
                    let spoken = outcome.spokenSummary
                    reportStep(spoken, true, activity: .looking)
                    remember(sentence + " → " + spoken, channel: channel)
                    let isWarning: Bool
                    if case .blocked = outcome { isWarning = true } else { isWarning = false }
                    return reply(spoken, warning: isWarning)
                default:
                    return reply("这个操作我暂时还办不到。", warning: true)
                }
            }
        }
        func executeConfirmedFamilyScene(_ approval: FamilySceneApproval) async throws -> Feedback {
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            let result = await runAuthorizedFamilyScene(
                scene: approval.scene,
                steps: approval.steps,
                resolvedHome: approval.resolvedHome
            )
            for detail in result.completedDetails {
                reportStep(detail, true)
            }
            if let failed = result.failedDetail {
                reportStep(failed, true)
            }
            remember(approval.sentence + " → " + result.spokenReply, channel: channel)
            return reply(result.spokenReply, warning: !result.succeeded)
        }
        func executeFamilyUtilityOrSceneSteps(_ steps: [ToolCall], entry: ExecutionEntry, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器来使用家庭工具。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let decision = ExecutionPolicy.evaluate(
                steps,
                entry: entry,
                bindings: bindings,
                discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
                rooms: rooms,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: activeMemberRole
            )
            switch decision {
            case .deny(let message):
                return reply(message, warning: true)
            case .requireConfirmation(_, let prompt, _):
                return reply(prompt)
            case .allow:
                guard let only = steps.first else { return reply("好的。") }
                switch only.action {
                case .familyTimerAdd:
                    if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                        return reply("好的，先不设提醒。")
                    }
                    let item = try await familyTimerStore.add(label: only.text, durationSeconds: only.value)
                    let spoken = "好的，已经帮你设好「\(item.label)」提醒，\(FamilyTimerStore.formatDuration(item.durationSeconds))后叫你。"
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyTimerList:
                    let spoken = await familyTimerStore.formatActiveSummary()
                    reportStep(spoken, true, activity: .looking)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyTimerCancel:
                    let cancelled = try await familyTimerStore.cancel(labelOrID: only.text.isEmpty ? nil : only.text)
                    let spoken: String
                    if cancelled.isEmpty {
                        spoken = only.text.isEmpty ? "目前没有进行中的提醒需要取消。" : "没找到「\(only.text)」相关的提醒。"
                    } else if cancelled.count == 1, let first = cancelled.first {
                        spoken = "好的，已经取消「\(first.label)」提醒。"
                    } else {
                        spoken = "好的，已经取消了 \(cancelled.count) 个提醒。"
                    }
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyListAdd:
                    if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                        return reply("好的，先不往清单里加。")
                    }
                    let result = try await familyListStore.addItems(only.text, listName: only.scope)
                    let spoken: String
                    if result.added.isEmpty && !result.skippedDuplicates.isEmpty {
                        spoken = "\(result.skippedDuplicates.joined(separator: "、"))已经在\(result.listName)里了。"
                    } else if result.skippedDuplicates.isEmpty {
                        let names = result.added.map(\.title).joined(separator: "、")
                        spoken = "好的，已经把\(names)加到\(result.listName)里了。"
                    } else {
                        let names = result.added.map(\.title).joined(separator: "、")
                        spoken = "好的，已经把\(names)加到\(result.listName)里了，\(result.skippedDuplicates.joined(separator: "、"))原本就在里面。"
                    }
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyListRead:
                    let spoken = await familyListStore.formatSpokenList(listName: only.scope)
                    reportStep(spoken, true, activity: .looking)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyListComplete:
                    let done = try await familyListStore.complete(itemNameOrID: only.text, listName: only.scope)
                    let spoken: String
                    if done.isEmpty {
                        spoken = "清单里没找到「\(only.text)」。"
                    } else {
                        let names = done.map(\.title).joined(separator: "、")
                        spoken = "好的，已经把\(names)划掉了。"
                    }
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyListRemove:
                    let removed = try await familyListStore.remove(itemNameOrID: only.text, listName: only.scope)
                    let spoken = removed.isEmpty
                        ? "清单里没找到「\(only.text)」。"
                        : "好的，已经从清单里删掉了\(removed.map(\.title).joined(separator: "、"))。"
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyListClearCompleted:
                    let count = try await familyListStore.clearCompleted(listName: only.scope)
                    let spoken = count > 0 ? "好的，清理了 \(count) 条已完成项。" : "目前没有已完成的条目需要清理。"
                    reportStep(spoken, true)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familyBriefing:
                    let (_, spoken) = await buildFamilyBriefing()
                    reportStep(spoken, true, activity: .looking)
                    remember(sentence + " → " + spoken, channel: channel)
                    return reply(spoken)
                case .familySceneRun:
                    if ExecutionPolicy.isWriteSuppressedByUtterance(sentence) {
                        return reply("好的，先不切换情景。")
                    }
                    guard let scene = await familySceneStore.find(matching: only.text) else {
                        let spoken = "还没配置「\(only.text)」这个情景模式，你可以在 Mac 设置的「家庭工具与情景」里添加。"
                        remember(sentence + " → " + spoken, channel: channel)
                        return reply(spoken, warning: true)
                    }
                    let eval = FamilySceneRunner.evaluate(
                        scene: scene,
                        entry: entry,
                        bindings: bindings,
                        discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
                        rooms: rooms,
                        desktopEnabled: desktopEnabled,
                        confirmationMode: confirmationMode,
                        restrictToBoundTargets: restrictToBoundTargets,
                        memberRole: activeMemberRole
                    )
                    switch eval {
                    case .empty(let message), .deny(let message):
                        remember(sentence + " → " + message, channel: channel)
                        return reply(message, warning: true)
                    case .requireConfirmation(let prompt, let sceneSteps, let resolvedHome):
                        let approval = FamilySceneApproval(
                            scene: scene,
                            steps: sceneSteps,
                            resolvedHome: resolvedHome,
                            sentence: sentence,
                            prompt: prompt
                        )
                        present(.familyScene(approval))
                        return reply(prompt)
                    case .allow(let sceneSteps, let resolvedHome):
                        let result = await runAuthorizedFamilyScene(
                            scene: scene,
                            steps: sceneSteps,
                            resolvedHome: resolvedHome
                        )
                        for detail in result.completedDetails {
                            reportStep(detail, true)
                        }
                        if let failed = result.failedDetail {
                            reportStep(failed, true)
                        }
                        remember(sentence + " → " + result.spokenReply, channel: channel)
                        return reply(result.spokenReply, warning: !result.succeeded)
                    }
                default:
                    return reply("这个操作我暂时还办不到。", warning: true)
                }
            }
        }
        func executeAssistantConfigSteps(
            _ steps: [ToolCall],
            entry: ExecutionEntry,
            sentence: String
        ) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器修改设置。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            guard let only = steps.first, steps.count == 1 else {
                return reply("修改助手配置请一次说清楚一项。", warning: true)
            }
            let payload = try AssistantConfigPayload.decode(from: only.text)
            let outcome = try await performAssistantConfig(
                payload,
                entry: entry,
                sentence: sentence,
                source: request == nil ? .mac : .iphone
            )
            configAuditRecordedThisTurn = true
            if outcome.denied {
                return reply(outcome.spoken, warning: true)
            }
            reportStep(outcome.auditAction, true)
            remember(sentence + " → " + outcome.spoken, channel: channel)
            return reply(outcome.spoken)
        }
        func executeCameraLookStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器查看摄像头。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let wantPhoto = step.value == 1
            reportStep(wantPhoto ? "我来拍一下摄像头画面并发送…" : "我来看看摄像头画面…", activity: .looking)
            let outcome = try await performCameraLook(
                cameraQuery: step.scope ?? "",
                question: step.text,
                utterance: sentence,
                source: auditSource,
                sendPhoto: wantPhoto
            )
            visionAuditRecordedThisTurn = true
            lastTurnRoute = outcome.route
            guard session == generation else { return Feedback("已停止", warning: true) }
            if !outcome.warning {
                reportStep(outcome.actionLabel, true, activity: .looking)
                remember(sentence + " → " + outcome.answer, channel: channel)
            }
            let attachments = outcome.attachment.map { [$0] }
            return reply(outcome.answer, warning: outcome.warning, attachments: attachments)
        }
        func executeCameraPTZStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器控制摄像头云台。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let payload = try CameraPTZPayload.decode(from: step.text)
            reportStep("正在处理摄像头云台（\(payload.action.label)）…", activity: payload.action.isReadOnly ? .looking : .acting)
            let outcome = try await performCameraPTZ(
                payload,
                utterance: sentence,
                source: auditSource
            )
            visionAuditRecordedThisTurn = true
            guard session == generation else { return Feedback("已停止", warning: true) }
            if !outcome.warning {
                reportStep(outcome.actionLabel, true, activity: payload.action.isReadOnly ? .looking : .acting)
                remember(sentence + " → " + outcome.answer, channel: channel)
            }
            return reply(outcome.answer, warning: outcome.warning)
        }
        func executeFamilyMemberStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器管理家庭成员档案。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let payload = try FamilyMemberPayload.decode(from: step.text)
            reportStep("正在\(payload.action.label)…", activity: payload.action.isReadOnly ? .looking : .acting)
            let outcome = try await performFamilyMember(
                payload,
                utterance: sentence,
                source: auditSource
            )
            configAuditRecordedThisTurn = true
            guard session == generation else { return Feedback("已停止", warning: true) }
            if !outcome.warning {
                reportStep(outcome.actionLabel, true, activity: payload.action.isReadOnly ? .looking : .acting)
                remember(sentence + " → " + outcome.answer, channel: channel)
            }
            return reply(outcome.answer, warning: outcome.warning)
        }
        func executeRichMediaStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器发送图片或文件。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            switch step.action {
            case .sendMacScreen:
                reportStep("正在截取 Mac 屏幕并发送…", activity: .looking)
                let outcome = try await performSendMacScreen(utterance: sentence, source: auditSource)
                visionAuditRecordedThisTurn = true
                lastTurnRoute = .fastPath
                guard session == generation else { return Feedback("已停止", warning: true) }
                if !outcome.warning {
                    reportStep(outcome.actionLabel, true, activity: .looking)
                    remember(sentence + " → " + outcome.answer, channel: channel)
                }
                return reply(outcome.answer, warning: outcome.warning, attachments: outcome.attachment.map { [$0] })

            case .sendLibraryFile:
                reportStep("正在查找并打包白名单文件…", activity: .looking)
                let outcome = await performSendLibraryFile(queryOrPath: step.text, utterance: sentence, source: auditSource)
                visionAuditRecordedThisTurn = true
                lastTurnRoute = .fastPath
                guard session == generation else { return Feedback("已停止", warning: true) }
                if !outcome.warning {
                    reportStep(outcome.actionLabel, true, activity: .acting)
                    remember(sentence + " → " + outcome.answer, channel: channel)
                }
                return reply(outcome.answer, warning: outcome.warning, attachments: outcome.attachment.map { [$0] })

            case .generateImage:
                reportStep("正在为你画图，请稍候…", activity: .acting)
                let decodedScope = ImageGenerationSettings.decodeToolScope(step.scope)
                let outcome = try await performGenerateImage(
                    prompt: step.text,
                    size: decodedScope.size,
                    quality: decodedScope.quality,
                    model: decodedScope.model,
                    showOnMac: step.value == 1,
                    utterance: sentence,
                    source: auditSource
                )
                visionAuditRecordedThisTurn = true
                lastTurnRoute = outcome.route
                guard session == generation else { return Feedback("已停止", warning: true) }
                if !outcome.warning {
                    reportStep(outcome.actionLabel, true, activity: .acting)
                    remember(sentence + " → " + outcome.answer, channel: channel)
                }
                return reply(outcome.answer, warning: outcome.warning, attachments: outcome.attachment.map { [$0] })

            case .macCanvas:
                let actionKind = CanvasSketch.Action(rawValue: step.scope ?? "draw") ?? .draw
                let spec: CanvasSketch.Spec? = actionKind == .draw ? (try? CanvasSketch.Spec.decode(from: step.text)) : nil
                reportStep(actionKind == .close ? "正在关闭 Mac 悬浮画板…" : "正在更新 Mac 悬浮画板…", activity: .acting)
                let outcome = await performMacCanvas(
                    action: actionKind,
                    spec: spec,
                    utterance: sentence,
                    source: auditSource
                )
                visionAuditRecordedThisTurn = true
                lastTurnRoute = .fastPath
                guard session == generation else { return Feedback("已停止", warning: true) }
                if !outcome.warning {
                    reportStep(outcome.actionLabel, true, activity: .acting)
                    remember(sentence + " → " + outcome.answer, channel: channel)
                }
                return reply(outcome.answer, warning: outcome.warning, attachments: outcome.attachment.map { [$0] })

            default:
                return reply("这个操作我暂时还办不到。", warning: true)
            }
        }
        func executeConfirmedSpeakerAnnounce(_ approval: SpeakerAnnounceApproval) async throws -> Feedback {
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let result = try await executeApprovedSpeakerAnnouncement(approval.resolved, source: auditSource)
            configAuditRecordedThisTurn = true
            lastTurnUsedHomeAssistant = true
            reportStep(result.detail, true)
            remember(approval.sentence + " → " + result.spoken, channel: channel)
            return reply(result.spoken)
        }
        func executeSpeakerAnnounceStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或手机遥控器进行音箱播报。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let outcome = try await prepareOrPerformSpeakerAnnounce(
                message: step.text,
                targetQuery: step.scope ?? "",
                utterance: sentence,
                source: auditSource
            )
            switch outcome {
            case .denied(let message):
                configAuditRecordedThisTurn = true
                return reply(message, warning: true)
            case .needsConfirmation(let approval):
                present(.speakerAnnounce(approval))
                reportStep("待确认 · \(approval.summary)", true)
                return reply(approval.prompt)
            case .executed(let spoken, let detail):
                configAuditRecordedThisTurn = true
                lastTurnUsedHomeAssistant = true
                reportStep(detail, true)
                remember(sentence + " → " + spoken, channel: channel)
                return reply(spoken)
            }
        }
        func executeDesktopAgentStep(_ step: ToolCall, sentence: String) async throws -> Feedback {
            guard !shortcut else { throw Problem.message("请改用语音或文字直接进行多步桌面操作。") }
            try Task.checkCancellation()
            guard session == generation else { return Feedback("已停止", warning: true) }
            let cancelToken = DesktopAgentCancellationToken()
            activeDesktopCancelToken = cancelToken
            defer {
                if activeDesktopCancelToken === cancelToken {
                    activeDesktopCancelToken = nil
                }
            }
            let requestedApp = step.scope?.trimmingCharacters(in: .whitespacesAndNewlines)
            let appHint = (requestedApp?.isEmpty == false) ? requestedApp! : (MacDesktopAgent.detectRequestedApp(from: sentence) ?? "")
            let lead = appHint.isEmpty ? "好，我来帮你操作一下电脑…" : "好，我帮你打开\(appHint)处理一下…"
            reportStep(lead, activity: .looking)
            let config = DesktopAgentRunConfig(
                goal: step.text,
                requestedApp: (requestedApp?.isEmpty == false) ? requestedApp : nil,
                maxSteps: step.value > 0 ? step.value : DesktopAgentRunConfig.defaultMaxSteps,
                desktopEnabled: desktopEnabled,
                memberRole: activeMemberRole,
                memberName: memberName,
                policy: dataPolicy,
                allowLAN: allowLAN,
                localVisionSettings: visionSettings,
                cloudBrain: brain,
                cloudVisionEnabled: cloudVision,
                auditSource: auditSource,
                auditStore: auditLogStore,
                cancellationToken: cancelToken
            )
            let outcome = await macDesktopAgent.run(
                config: config,
                progress: { label, completed in
                    self.reportStep(label, completed, activity: completed ? .acting : .looking)
                },
                onVisualEvent: onDesktopAgentVisualEvent
            )
            let effectiveVideoApp: String? = {
                if let requestedApp, !requestedApp.isEmpty { return requestedApp }
                if !appHint.isEmpty { return appHint }
                return outcome.steps.last(where: { !$0.targetApp.isEmpty })?.targetApp
            }()
            recordControlledVideoApp(effectiveVideoApp)
            visionAuditRecordedThisTurn = true
            lastTurnRoute = outcome.route
            guard session == generation else { return Feedback("已停止", warning: true) }
            switch outcome.status {
            case .completed:
                var finalAnswer = outcome.summary
                if Self.isVideoPlaybackGoal(step.text) && automatic && Media.shouldExpand(sentence, enabled: movieFullScreen) {
                    if let expanded = try? await expandVideoAfterPlayback(preferredAppName: effectiveVideoApp) {
                        reportStep(expanded, true, activity: .acting)
                        if !finalAnswer.contains("全屏") {
                            finalAnswer += "，并已自动切到全屏。"
                        }
                    }
                }
                remember(sentence + " → " + finalAnswer, channel: channel)
                return reply(finalAnswer, warning: false)
            case .needsConfirmation(let reason):
                return reply("我先停下来了：\(reason)", warning: true)
            case .denied(let reason), .failed(let reason):
                return reply(reason, warning: true)
            case .cancelled:
                return reply(outcome.summary, warning: true)
            case .maxStepsReached:
                return reply(outcome.summary, warning: true)
            }
        }
        do {
            switch request {
            case .ping, .stop, .interrupt, .realtimeSession: return Feedback("已连接")
            case .cancel(let id):
                guard id == pending?.id else { throw Problem.message("确认已失效") }
                pending = nil
                conversations[channel] = nil
                status = "已取消"
            case .confirm(let id):
                if case .home(let home) = pending, home.id == id {
                    pending = nil
                    return try await executeHome(home)
                }
                if case .macDangerous(let dangerous) = pending, dangerous.id == id {
                    pending = nil
                    return try await executeConfirmedMacDangerous(dangerous)
                }
                if case .familyScene(let sceneApproval) = pending, sceneApproval.id == id {
                    pending = nil
                    return try await executeConfirmedFamilyScene(sceneApproval)
                }
                if case .speakerAnnounce(let announceApproval) = pending, announceApproval.id == id {
                    pending = nil
                    return try await executeConfirmedSpeakerAnnounce(announceApproval)
                }
                guard desktopEnabled, case .desktop(let action) = pending, id == action.id else { throw Problem.message("确认已失效") }
                pending = nil
                try await Desktop.execute(action)
                reportStep("已发出 · " + action.summary,true)
                status = "已发出动作，请核对目标窗口"
                if !action.remaining.isEmpty {
                    try await Task.sleep(for: .milliseconds(800))
                    guard generation == session else { return Feedback("已停止",warning:true) }
                    try await prepare(action.remaining)
                }
            case .imageQuestion(let question, let jpeg):
                lastRichMediaImage = (data: jpeg, title: "iPhone 涂鸦/图片")
                let wantsMacDisplay = CanvasSketchParser.isDisplayOnMacIntent(question)
                if wantsMacDisplay {
                    let decision = ExecutionPolicy.evaluateMacCanvas(
                        action: .showLast,
                        spec: nil,
                        utterance: question,
                        memberRole: activeMemberRole
                    )
                    switch decision {
                    case .deny(let reason):
                        await auditLogStore.record(AuditLogEntry(
                            memberName: memberName.isEmpty ? "默认成员" : memberName,
                            source: auditSource,
                            route: .fastPath,
                            outbound: .none,
                            summary: "[iPhone 涂鸦投屏] 拦截 · \(AuditRedactor.redact(question)) → \(reason)",
                            actionsExecuted: [],
                            verified: false
                        ))
                        visionAuditRecordedThisTurn = true
                        return reply(reason, warning: true)

                    case .allow:
                        let cleanTitle = question.trimmingCharacters(in: .whitespacesAndNewlines)
                        presentOnDesktopCanvas(imageData: jpeg, title: "iPhone 涂鸦", subtitle: cleanTitle.isEmpty ? nil : String(cleanTitle.prefix(40)))
                        let previewAtt = try? MediaAttachment.validated(
                            kind: .image,
                            filename: "iphone-sketch-\(Self.mediaFilenameTimestamp()).jpg",
                            mimeType: "image/jpeg",
                            data: jpeg,
                            caption: "iPhone 涂鸦投屏"
                        )
                        await auditLogStore.record(AuditLogEntry(
                            memberName: memberName.isEmpty ? "默认成员" : memberName,
                            source: auditSource,
                            route: .fastPath,
                            outbound: .none,
                            summary: "[iPhone 涂鸦投屏] 已显示在 Mac 悬浮画板（\(jpeg.count) B）",
                            actionsExecuted: ["Mac 悬浮画板 · iPhone 涂鸦投屏"],
                            verified: true
                        ))
                        visionAuditRecordedThisTurn = true
                        lastTurnRoute = .fastPath
                        reportStep("Mac 悬浮画板 · 已显示涂鸦", true, activity: .acting)
                        let alsoAnalyze = ["看看", "什么", "识别", "解答", "分析", "圈出", "标出", "解释", "怎么"].contains(where: question.contains)
                        if !alsoAnalyze {
                            return reply("已把你的涂鸦显示在 Mac 悬浮画板上了。", attachments: previewAtt.map { [$0] })
                        }
                    }
                }
                reportStep("我来看看这张图…", activity: .looking)
                let result = try await visionRouter.analyze(
                    question: question,
                    jpeg: jpeg,
                    scene: .phonePhoto,
                    policy: dataPolicy,
                    allowLAN: allowLAN,
                    localSettings: visionSettings,
                    cloudBrain: brain,
                    cloudVisionEnabled: cloudVision,
                    memberName: memberName,
                    auditStore: auditLogStore
                )
                visionAuditRecordedThisTurn = true
                lastTurnRoute = result.route
                guard session == generation else { return Feedback("已停止", warning: true) }
                return reply(result.answer, warning: result.warning)
            case .audio, .live, .dictation, .text, .conversation, nil:
                let activePending = pending
                var sentence = text
                let utterance: Utterance?
                switch request {
                case .live, .dictation:
                    guard let input else { return reply("缺少音频流",warning:true) }
                    reportStep("我在听…",activity:.listening)
                    if desktopEnabled, cloudVision, let app = foreground?.processIdentifier == getpid() ? target : foreground {
                        watch.follow(app)
                    }
                    let partial: Mandarin.Partial = { [weak self] line in
                        guard let self, self.generation == session, !Task.isCancelled else { return }
                        transcript = String(line.prefix(240))
                        self.reportStep("我在听…",activity:.listening)
                        guard self.automatic, self.desktopEnabled, self.brain != nil else { return }
                        live.observe(line) { [weak self] app in
                            guard let self, self.generation == session else { live.restore(); return }
                            self.target = app
                            self.reportStep("已打开" + (app.localizedName ?? "播放器"),true,activity:.preview)
                        } onFocus: { [weak self] in
                            guard let self, self.generation == session else { return }
                            self.focusedEarly = true
                            self.reportStep("腾讯视频的搜索框准备好了",true,activity:.searchReady)
                        }
                        if live.attempted && live.opened == nil && self.target != prior { self.target = prior }
                    }
                    if case .dictation = request {
                        utterance = nil
                        var last:String?
                        for try await frame in input {
                            try Task.checkCancellation()
                            guard let line = Remote.transcript(frame) else { throw CancellationError() }
                            last = line
                            await partial(line)
                        }
                        try Task.checkCancellation()
                        guard let last else { throw CancellationError() }
                        sentence = last
                    } else { utterance = try await Mandarin.hear(input,partial:partial) }
                    try Task.checkCancellation()
                    await live.seal()
                case .audio(let data):
                    reportStep("我听听…",activity:.listening)
                    receipt = "Mac 未收到可识别的原文 · "
                    utterance = try await Mandarin.hear(data)
                default: utterance = nil
                }
                if let result = utterance {
                    transcript = result.text
                    confidence = brain == nil ? result.confidenceSummary : result.cloudSummary
                    receipt = Self.received(result.text) + (confidence ?? "") + " · "
                    guard brain == nil ? result.clear : result.hasSpeech else { throw Problem.message("没有听清，请重说") }
                    sentence = result.text
                } else {
                    if case .text(let value) = request { sentence = value }
                    if case .conversation(let value) = request { sentence = value }
                    transcript = String(sentence.prefix(240))
                    receipt = Self.received(String(sentence.prefix(240)))
                }
                guard session == generation else { return Feedback("已停止",warning:true) }
                guard !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    pending = nil
                    return reply("没有听清，请重说")
                }
                guard sentence.count <= 240 else {
                    pending = nil
                    return reply("请用 240 字以内的短句")
                }
                // Handle spoken/typed confirmation or cancellation for an active pending high-risk action
                // before clearing pending and starting a new planning turn.
                if let activePending {
                    if let intent = ExecutionPolicy.parseConfirmationIntent(sentence) {
                        pending = nil
                        switch intent {
                        case .cancel:
                            conversations[channel] = nil
                            return reply("好的，已取消。")
                        case .confirm:
                            switch activePending {
                            case .home(let home):
                                return try await executeHome(home)
                            case .macDangerous(let dangerous):
                                return try await executeConfirmedMacDangerous(dangerous)
                            case .familyScene(let sceneApproval):
                                return try await executeConfirmedFamilyScene(sceneApproval)
                            case .speakerAnnounce(let announceApproval):
                                return try await executeConfirmedSpeakerAnnounce(announceApproval)
                            case .desktop(let action):
                                guard desktopEnabled else { throw Problem.message("确认已失效") }
                                try await Desktop.execute(action)
                                reportStep("已发出 · " + action.summary, true)
                                status = "已发出动作，请核对目标窗口"
                                if !action.remaining.isEmpty {
                                    try await Task.sleep(for: .milliseconds(800))
                                    guard generation == session else { return Feedback("已停止", warning: true) }
                                    try await prepare(action.remaining)
                                }
                                return reply(status)
                            }
                        }
                    }
                    // A new unrelated instruction supersedes the previous pending confirmation.
                    pending = nil
                }
                // Pre-LLM deterministic fast route for Mac canvas default display mode switches
                // (e.g. "以后画板默认用全局透明模式" / "切回卡片画板") so natural utterances work in 0ms across all brains.
                if !shortcut,
                   let canvasModeConfig = ConversationalConfigParser.parse(sentence),
                   canvasModeConfig.action == .setCanvasMode {
                    let encoded = try canvasModeConfig.encodedText()
                    let step = ToolCall(.assistantConfig, text: encoded, scope: canvasModeConfig.action.rawValue)
                    return try await executeAssistantConfigSteps([step], entry: .compatible, sentence: sentence)
                }
                // Pre-LLM deterministic fast route for offline native Mac floating canvas (`mac_canvas`):
                // closes canvas, projects last image, or renders local vector shapes/big-text cards in < 50ms!
                if !shortcut, let canvasIntent = CanvasSketchParser.parse(sentence) {
                    switch canvasIntent {
                    case .close:
                        return try await executeRichMediaStep(ToolCall(.macCanvas, scope: CanvasSketch.Action.close.rawValue), sentence: sentence)
                    case .showLastOnMac:
                        return try await executeRichMediaStep(ToolCall(.macCanvas, scope: CanvasSketch.Action.showLast.rawValue), sentence: sentence)
                    case .drawLocal(let spec, _):
                        let json = try spec.encodedJSON()
                        return try await executeRichMediaStep(ToolCall(.macCanvas, text: json, scope: CanvasSketch.Action.draw.rawValue), sentence: sentence)
                    }
                }
                // Pre-LLM deterministic fast route for explicit Mac screenshot-to-phone requests (`send_mac_screen`):
                // enforces role guardrail (`owner`/`member` only) and negation suppression before any ScreenCaptureKit call.
                if !shortcut && VisionRouter.isSendMacScreenIntent(sentence) {
                    return try await executeRichMediaStep(ToolCall(.sendMacScreen), sentence: sentence)
                }
                // Pre-LLM deterministic fast route for explicit AI image generation (`generate_image`):
                // enforces ExecutionPolicy + DataPolicy hard gates before any HTTP call.
                if !shortcut, let drawPrompt = ImageGenerator.detectDrawIntent(sentence) {
                    return try await executeRichMediaStep(ToolCall(.generateImage, text: drawPrompt), sentence: sentence)
                }
                // Pre-LLM deterministic fast route for explicit whitelisted NAS/library file delivery (`send_library_file`):
                // enforces role guardrail, path-traversal/symlink/key blocklists, and 12 MB cap.
                if !shortcut, !librarySearchRoots.isEmpty, let fileQuery = LibrarySearchEngine.detectSendFileIntent(sentence) {
                    return try await executeRichMediaStep(ToolCall(.sendLibraryFile, text: fileQuery), sentence: sentence)
                }
                if !shortcut && VisionRouter.isMacScreenInspectIntent(sentence) {
                    reportStep("我看看电脑屏幕…", activity: .looking)
                    let result = try await visionRouter.inspectMacScreen(
                        question: sentence,
                        memberRole: activeMemberRole,
                        memberName: memberName,
                        policy: dataPolicy,
                        allowLAN: allowLAN,
                        localSettings: visionSettings,
                        cloudBrain: brain,
                        cloudVisionEnabled: cloudVision,
                        auditSource: auditSource,
                        auditStore: auditLogStore
                    )
                    visionAuditRecordedThisTurn = true
                    lastTurnRoute = result.route
                    guard session == generation else { return Feedback("已停止", warning: true) }
                    if !result.warning && (result.route == .localLLM || result.route == .cloud) {
                        reportStep("\(VisionScene.macScreen.label)（\(result.provider)）", true, activity: .looking)
                    }
                    return reply(result.answer, warning: result.warning)
                }
                // Pre-LLM deterministic fast route when the user explicitly names a bound camera or asks to view/capture a camera:
                // skips fragile local tool selection and still enforces 100% of ExecutionPolicy, DataPolicy, and HA privacy gates.
                if !shortcut,
                   let explicitCameraIntent = VisionRouter.detectCameraLookIntent(sentence, bindings: cameraBindings),
                   explicitCameraIntent.isExplicitCameraMention {
                    let step = ToolCall(
                        .cameraLook,
                        value: explicitCameraIntent.sendPhoto ? 1 : 0,
                        text: explicitCameraIntent.question,
                        scope: explicitCameraIntent.cameraAlias
                    )
                    return try await executeCameraLookStep(step, sentence: sentence)
                }
                expandThisTurn = !shortcut && compatibleBrain == nil && desktopEnabled && automatic && Media.shouldExpand(sentence,enabled:movieFullScreen)
                if !shortcut, compatibleBrain == nil, desktopEnabled, cloudVision, live.opened == nil, LiveSpeech.refersToScreen(sentence),
                   let foreground, foreground.processIdentifier != getpid() {
                    guard foreground.isActive, WindowWatch.allowed(foreground) else {
                        throw Problem.message("当前窗口已切换或受保护，请重新选择窗口")
                    }
                    target = foreground
                }
                if !shortcut, let compatibleBrain {
                    guard !Self.veto(sentence) else {
                        lastTurnUsedFastPath = true
                        conversations[channel] = nil
                        if channel == .native { lastWasHomeQuery = false }
                        return reply("好的，保持不变。")
                    }
                    let previous = recent(channel)
                    let activeBindings = effectiveHomeBindings
                    let readOnlyBindings = activeBindings.filter { !$0.isScene && $0.phoneName == nil }
                    let normalizedSentence = SpokenChineseNormalizer.normalize(sentence)
                    let naturalCameraIntent = VisionRouter.detectCameraLookIntent(sentence, bindings: cameraBindings)
                    let targets = try HomeTargets(
                        normalizedSentence,
                        bindings: activeBindings,
                        rooms: rooms,
                        afterQuery: lastWasHomeQuery && !previous.isEmpty,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    if naturalCameraIntent == nil,
                       let fastMatch = CompatibleFastPath.match(
                        normalizedSentence,
                        targets: targets,
                        bindings: activeBindings,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    ) {
                        lastTurnUsedFastPath = true
                        switch fastMatch {
                        case .homeStatus(let statusSteps):
                            if case .homeStatus(let items) = try verifyCompatibleExecution(
                                statusSteps,
                                sentence: sentence,
                                session: session,
                                readOnlyBindings: readOnlyBindings,
                                allowedFixtures: statusSteps.map(\.text)
                            ) {
                                return try await readHomeStatuses(items, targets: targets, sentence: sentence)
                            }
                        case .media(let mediaStep):
                            if case .media(let mediaSteps) = try verifyCompatibleExecution(
                                [mediaStep],
                                sentence: sentence,
                                session: session,
                                readOnlyBindings: readOnlyBindings,
                                allowedFixtures: nil
                            ) {
                                let outputs = try await executeCompatibleMedia(mediaSteps, sentence: sentence, session: session)
                                guard generation == session else { return Feedback("已停止", warning: true) }
                                let fallback = "好的。"
                                let memory = sentence + " → " + (outputs.isEmpty ? fallback : outputs.joined(separator: "，"))
                                remember(memory, channel: channel)
                                if let observed = outputs.last, !observed.isEmpty {
                                    return reply(observed)
                                }
                                return reply(fallback)
                            }
                        }
                    }
                    // Pre-LLM strict deterministic fast path for unambiguous household control & whitelisted Mac app launch:
                    // 100% routed through ExecutionPolicy.evaluate + HomeHub.executeAndVerify / MacControlService.
                    if let preLLMControl = CompatibleFastPath.matchStrictPreLLMHomeControl(
                        sentence,
                        targets: targets,
                        bindings: activeBindings,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    ) {
                        lastTurnUsedFastPath = true
                        lastTurnRoute = .fastPath
                        switch preLLMControl {
                        case .control(let steps):
                            return try await dispatchHomeSteps(
                                steps,
                                entry: .compatible,
                                targets: targets,
                                sentence: sentence
                            )
                        case .unbound(let deviceName, _):
                            let honest = CompatibleResponseGuard.unboundDeviceReply(
                                deviceName: deviceName,
                                availableBindings: activeBindings
                            )
                            return reply(honest, warning: true)
                        }
                    }
                    if let preLLMApp = CompatibleFastPath.matchStrictPreLLMMacOpenApp(
                        sentence,
                        bindings: activeBindings
                    ) {
                        lastTurnUsedFastPath = true
                        lastTurnRoute = .fastPath
                        return try await executeMacOrLibrarySteps([preLLMApp], entry: .compatible, sentence: sentence)
                    }
                    let thought: String
                    if targets.statusFollowUp, let name = targets.allowedNames?.first {
                        thought = "好，我也看看" + name + "…"
                    } else {
                        thought = thinkingPhrase()
                    }
                    reportStep(thought, activity: .thinking)
                    // Always pass a deterministic, byte-stable fixture inventory when home bindings exist
                    // so llama-server / Ollama prompt KV cache stays hot across every turn (chat, query, control, app launch).
                    let stableFixtures = Self.stableCompatibleFixtures(bindings: activeBindings, rooms: rooms)
                    let currentMember = activeMember?.memoryMemberKey ?? (memberName.isEmpty ? nil : memberName)
                    let activeHub = hub
                    let actionIntent = CompatibleResponseGuard.detectActionIntent(sentence, bindings: activeBindings)
                    let shouldFetchSnapshot = !readOnlyBindings.isEmpty
                        && !ExecutionPolicy.isWriteSuppressedByUtterance(sentence)
                        && (Self.mentionsHousehold(normalizedSentence, bindings: activeBindings)
                            || actionIntent == .homeStatusQuery
                            || (lastWasHomeQuery && Self.isLikelyHomeFollowUp(normalizedSentence)))
                    async let memoryTask = memoryStore.promptContext(member: currentMember, maxItems: 6, maxChars: 360)
                    async let snapshotTask: String? = {
                        guard shouldFetchSnapshot, let activeHub else { return nil }
                        return await activeHub.fetchLiveSnapshotLine(for: activeBindings, timeoutMs: 250)
                    }()
                    let rawMemoryContext = await memoryTask
                    let memoryContext = combinedMemoryAndMemberContext(memoryContext: rawMemoryContext)
                    let liveSnapshotLine = await snapshotTask
                    let state: String
                    if let liveSnapshotLine, !liveSnapshotLine.isEmpty {
                        state = liveSnapshotLine
                    } else if let stableFixtures, !stableFixtures.isEmpty {
                        state = "已绑定家庭设备：" + stableFixtures.map { "「\($0)」" }.joined(separator: "、")
                    } else {
                        state = "支持对话与低风险媒体控制"
                    }
                    // Keep SSE streaming transport active when caller supplied `onAssistantDelta`,
                    // but mute speculative TTS deltas whenever the turn clearly requires tool execution
                    // or inspection so a hallucinated/empty-promise zero-tool reply can NEVER be spoken
                    // before our runtime guardrail verifies it.
                    let useStreamingTransport = onAssistantDelta != nil
                    let streamingDeltaHandler: (@Sendable (String) async -> Void)? = (actionIntent == nil && naturalCameraIntent == nil) ? onAssistantDelta : nil
                    lastTurnRoute = .localLLM
                    lastCompatibleLLMActiveAt = .now
                    let proposal: Plan
                    do {
                        proposal = try await planText(
                            using: compatibleBrain,
                            text: targets.current,
                            context: previous,
                            state: state,
                            mediaOnly: false,
                            fixtures: stableFixtures,
                            persona: persona,
                            memoryContext: memoryContext,
                            useStreaming: useStreamingTransport,
                            onContentDelta: streamingDeltaHandler
                        )
                    } catch {
                        if error is CancellationError { throw error }
                        try Task.checkCancellation()
                        guard generation == session else { return Feedback("已停止", warning: true) }
                        if CompatibleBrain.isConnectivityError(error) {
                            if let command = Command.parse(sentence) {
                                let verified = try verifyCompatibleExecution(
                                    [command.call],
                                    sentence: sentence,
                                    session: session,
                                    readOnlyBindings: readOnlyBindings,
                                    allowedFixtures: nil
                                )
                                if case .media(let mediaSteps) = verified {
                                    let outputs = try await executeCompatibleMedia(mediaSteps, sentence: sentence, session: session)
                                    guard generation == session else { return Feedback("已停止", warning: true) }
                                    let prefix = compatibleBrain.endpoint.isLoopback ? "本地模型暂时离线" : "模型服务暂时离线"
                                    let detail = outputs.last ?? "已经帮你调好播放了"
                                    let notice = "\(prefix)，我先直接帮你处理了：\(detail)"
                                    remember(sentence + " → " + notice, channel: channel)
                                    return reply(notice)
                                }
                            }
                            let offlineMessage = compatibleBrain.endpoint.isLoopback
                                ? "本地模型暂时离线连不上，未回落云端，请检查一下本机服务。"
                                : "模型服务暂时离线连不上，未回落云端，请检查一下服务地址和网络。"
                            throw Problem.message(offlineMessage)
                        }
                        throw error
                    }
                    try Task.checkCancellation()
                    guard generation == session else { return Feedback("已停止", warning: true) }
                    let validatedProposal = try CompatibleBrain.validateCompatiblePlan(
                        proposal,
                        allowDesktopAgent: effectiveDesktopAgentCapable
                    )
                    if validatedProposal.steps.isEmpty {
                        let plain = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        let isHonestRefusal = CompatibleResponseGuard.isExplicitHonestRefusal(plain.reply)
                        let fabricated = CompatibleResponseGuard.isFabricatedReply(plain.reply, intent: actionIntent)
                        let perfunctory = CompatibleResponseGuard.isPerfunctoryAckReply(plain.reply)

                        // Structural anti-hallucination guardrail for natural live-scene visual questions:
                        // When a bound camera covers the asked room/scene and the LLM returned zero tool calls,
                        // NEVER allow zero-capture fabricated visual descriptions (e.g. "还有人在那儿呢") to reach TTS.
                        if let camIntent = naturalCameraIntent, !isHonestRefusal {
                            let step = ToolCall(
                                .cameraLook,
                                value: camIntent.sendPhoto ? 1 : 0,
                                text: camIntent.question,
                                scope: camIntent.cameraAlias
                            )
                            return try await executeCameraLookStep(step, sentence: sentence)
                        }

                        // Structural anti-false-success guardrail:
                        // When the user expressed an explicit executable intent (control, live status query, or app launch)
                        // and the LLM returned zero tool calls, NEVER rely solely on a static lie-word list to allow
                        // unverified prose into TTS or multi-turn memory. Unless the reply is an explicit honest refusal,
                        // recover deterministically via ExecutionPolicy + verified execution, or return an honest clarification
                        // WITHOUT writing unverified text into conversation memory.
                        if let actionIntent, !isHonestRefusal {
                            switch actionIntent {
                            case .homeControl:
                                if let deterministicControl = CompatibleFastPath.parseDeterministicHomeControl(
                                    sentence,
                                    targets: targets,
                                    bindings: activeBindings,
                                    rooms: rooms,
                                    catalog: catalog,
                                    roomAliases: roomAliases
                                ) {
                                    switch deterministicControl {
                                    case .control(let steps):
                                        return try await dispatchHomeSteps(
                                            steps,
                                            entry: .compatible,
                                            targets: targets,
                                            sentence: sentence
                                        )
                                    case .unbound(let deviceName, _):
                                        let honest = CompatibleResponseGuard.unboundDeviceReply(
                                            deviceName: deviceName,
                                            availableBindings: activeBindings
                                        )
                                        return reply(honest, warning: true)
                                    }
                                }
                                let honest = CompatibleResponseGuard.interceptedReply(
                                    for: .homeControl,
                                    availableBindings: activeBindings
                                )
                                return reply(honest, warning: true)

                            case .homeStatusQuery:
                                if hub != nil && !readOnlyBindings.isEmpty {
                                    let queryTargets = Self.deterministicStatusQueryTargets(
                                        for: normalizedSentence,
                                        readOnlyBindings: readOnlyBindings,
                                        rooms: rooms,
                                        catalog: catalog,
                                        roomAliases: roomAliases
                                    )
                                    if !queryTargets.isEmpty {
                                        return try await dispatchHomeSteps(
                                            queryTargets,
                                            entry: .compatible,
                                            targets: targets,
                                            sentence: sentence
                                        )
                                    }
                                }
                                if fabricated || perfunctory {
                                    let honest = CompatibleResponseGuard.interceptedReply(
                                        for: .homeStatusQuery,
                                        availableBindings: activeBindings
                                    )
                                    return reply(honest, warning: true)
                                }

                            case .macOpenApp:
                                if let appStep = CompatibleFastPath.parseDeterministicMacOpenApp(sentence, bindings: activeBindings) {
                                    return try await executeMacOrLibrarySteps([appStep], entry: .compatible, sentence: sentence)
                                }
                                let honest = CompatibleResponseGuard.interceptedReply(
                                    for: .macOpenApp,
                                    availableBindings: activeBindings
                                )
                                return reply(honest, warning: true)

                            case .inspectRequest:
                                if fabricated || perfunctory {
                                    let honest = CompatibleResponseGuard.interceptedReply(
                                        for: .inspectRequest,
                                        availableBindings: activeBindings
                                    )
                                    return reply(honest, warning: true)
                                }
                            }
                        }

                        // Second line of defense for ALL zero-tool turns (including actionIntent == nil):
                        // NEVER speak or memorize fabricated completions or empty action promises when actionsExecuted is empty.
                        if fabricated {
                            let honest = CompatibleResponseGuard.interceptedReply(
                                for: actionIntent,
                                availableBindings: activeBindings
                            )
                            return reply(honest, warning: true)
                        }

                        remember(sentence + " → " + plain.reply, channel: channel)
                        return reply(plain.reply)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isMemory }) {
                        let checkedMemory = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeMemorySteps(checkedMemory.steps, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isMacSafe || $0.action.isLibrary || $0.action.isMacDangerous }) {
                        let checkedMac = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeMacOrLibrarySteps(checkedMac.steps, entry: .compatible, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isFamilyUtility || $0.action.isFamilyScene }) {
                        let checkedFamily = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeFamilyUtilityOrSceneSteps(checkedFamily.steps, entry: .compatible, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isAssistantConfig }) {
                        let checkedConfig = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeAssistantConfigSteps(
                            checkedConfig.steps,
                            entry: .compatible,
                            sentence: sentence
                        )
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isCameraLook }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeCameraLookStep(only, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isCameraPTZ }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeCameraPTZStep(only, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isFamilyMember }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeFamilyMemberStep(only, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isSpeakerAnnounce }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeSpeakerAnnounceStep(only, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isRichMediaDelivery }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: false)
                        return try await executeRichMediaStep(only, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.isDesktopAgent }), let only = validatedProposal.steps.first {
                        _ = try validatedProposal.checked(mediaOnly: false, desktop: desktopEnabled)
                        return try await executeDesktopAgentStep(only, sentence: sentence)
                    }
                    // Anti-misroute guardrail: when the user asks a natural visual scene/object question (e.g. "茶几上有什么")
                    // without asking about lights/appliances, intercept a mistaken `home_status` light query and route to `camera_look`.
                    if let camIntent = naturalCameraIntent,
                       !validatedProposal.steps.isEmpty,
                       validatedProposal.steps.allSatisfy({ $0.action == .homeStatus }),
                       !VisionRouter.mentionsNonCameraHomeDevice(sentence) {
                        let step = ToolCall(
                            .cameraLook,
                            value: camIntent.sendPhoto ? 1 : 0,
                            text: camIntent.question,
                            scope: camIntent.cameraAlias
                        )
                        return try await executeCameraLookStep(step, sentence: sentence)
                    }
                    if validatedProposal.steps.allSatisfy({ $0.action.household }) {
                        let resolvedPlan: Plan
                        // When a generic room phrase ("卧室灯"/"房间灯") maps to multiple fixtures in the room,
                        // prefer multi-light aggregation over single-device HomeTargets focusing so no light is missed.
                        let hasMultiFixtureRoomTarget = validatedProposal.steps.contains { step in
                            ExecutionPolicy.resolveTargets(
                                step.text,
                                in: activeBindings,
                                rooms: rooms,
                                catalog: catalog,
                                roomAliases: roomAliases
                            ).count > 1
                        }
                        if targets.focused && !hasMultiFixtureRoomTarget {
                            resolvedPlan = try CompatibleBrain.validateCompatiblePlan(
                                targets.resolve(validatedProposal)
                            ).checked(mediaOnly: false, desktop: false)
                        } else {
                            let checkedHome = try validatedProposal.checked(mediaOnly: false, desktop: false)
                            var normalizedSteps = [ToolCall]()
                            var seenTargets = Set<String>()
                            for step in checkedHome.steps {
                                let expanded = ExecutionPolicy.resolveTargets(
                                    step.text,
                                    in: activeBindings,
                                    rooms: rooms,
                                    catalog: catalog,
                                    roomAliases: roomAliases
                                )
                                if expanded.isEmpty {
                                    if seenTargets.insert(step.text).inserted {
                                        normalizedSteps.append(step)
                                    }
                                } else {
                                    for bound in expanded where seenTargets.insert(bound.name).inserted {
                                        normalizedSteps.append(ToolCall(step.action, value: step.value, text: bound.name, scope: step.scope))
                                    }
                                }
                            }
                            resolvedPlan = Plan(reply: checkedHome.reply, steps: normalizedSteps)
                        }
                        return try await dispatchHomeSteps(
                            resolvedPlan.steps,
                            entry: .compatible,
                            targets: targets,
                            sentence: sentence
                        )
                    }
                    let resolvedPlan = try validatedProposal.checked(mediaOnly: false, desktop: false)
                    switch try verifyCompatibleExecution(
                        resolvedPlan.steps,
                        sentence: sentence,
                        session: session,
                        readOnlyBindings: readOnlyBindings,
                        allowedFixtures: stableFixtures
                    ) {
                    case .homeStatus(let items):
                        return try await readHomeStatuses(items, targets: targets, sentence: sentence)
                    case .media(let mediaSteps):
                        let outputs = try await executeCompatibleMedia(mediaSteps, sentence: sentence, session: session)
                        guard generation == session else { return Feedback("已停止", warning: true) }
                        let memory = sentence + " → " + (outputs.isEmpty ? resolvedPlan.reply : outputs.joined(separator: "，"))
                        remember(memory, channel: channel)
                        if let action = mediaSteps.last?.action, let observed = outputs.last {
                            switch action {
                            case .play, .pause, .seek, .nextTrack, .previousTrack:
                                if action == .play || observed.hasPrefix("已") { return reply(observed) }
                            case .systemVolume, .adjustSystemVolume, .muteSystem, .unmuteSystem:
                                return reply(observed)
                            default: break
                            }
                        }
                        return reply(resolvedPlan.reply)
                    }
                }
                if let brain {
                    guard !Self.veto(sentence) else {
                        conversations[channel] = nil
                        return reply("好的，保持不变。")
                    }
                    let previous = recent(channel)
                    var state = "全局媒体键，播放状态未知"
                    if !shortcut && desktopEnabled { state += " · 目标应用 " + (target?.localizedName ?? "未选择") }
                    let activeBindings = effectiveHomeBindings
                    let targets = shortcut ? nil : try HomeTargets(sentence,bindings:activeBindings,rooms:rooms,
                        afterQuery:lastWasHomeQuery && !previous.isEmpty)
                    let thought: String
                    if let targets, targets.statusFollowUp, let name = targets.allowedNames?.first {
                        thought = "好，我也看看" + name + "…"
                    } else if let opened = live.opened?.localizedName {
                        thought = opened + "打开了，让我想想…"
                    } else {
                        thought = thinkingPhrase()
                    }
                    reportStep(thought,activity:.thinking)
                    // Keep the home inventory out of a standalone film search.
                    if let targets, !(sentence.contains("腾讯视频") && sentence.contains("搜") &&
                        !["灯","开关","场景","模式","家电","米家"].contains(where:sentence.contains) &&
                        !bindings.contains(where:{sentence.contains($0.name)})) {
                        state = targets.focused ? targets.context : state + targets.context
                    }
                    if let opened = live.opened { state += " · 已提前打开" + (opened.localizedName ?? "播放器") + "，仍需返回完整动作" }
                    let currentMember = activeMember?.memoryMemberKey ?? (memberName.isEmpty ? nil : memberName)
                    let rawMemoryContext = shortcut ? "" : await memoryStore.promptContext(member: currentMember, maxItems: 10, maxChars: 600)
                    let memoryContext = shortcut ? "" : combinedMemoryAndMemberContext(memoryContext: rawMemoryContext)
                    let naturalCameraIntent = shortcut ? nil : VisionRouter.detectCameraLookIntent(sentence, bindings: cameraBindings)
                    lastTurnRoute = .cloud
                    // Hybrid SSE streaming fast path: for pure conversational Q&A when a voice pipeline
                    // supplied `onAssistantDelta`, stream cloud text chunks directly into LocalTTS clause buffer;
                    // any tool-capable utterance or streaming error seamlessly falls back to `planText(...)`.
                    if let onAssistantDelta, !shortcut, naturalCameraIntent == nil,
                       CloudBrain.isLikelyPureConversational(sentence, bindings: activeBindings) {
                        if let streamed = try? await brain.streamConversationalReply(
                            sentence,
                            context: previous,
                            state: state,
                            persona: persona,
                            memoryContext: memoryContext,
                            onDelta: onAssistantDelta
                        ), !streamed.isEmpty {
                            guard generation == session else { return Feedback("已停止", warning: true) }
                            remember(sentence + " → " + streamed, channel: channel)
                            return reply(streamed)
                        }
                    }
                    let proposal = try await planText(using: brain, text: targets?.current ?? sentence,
                                                      context: previous, state: state,
                                                      mediaOnly: shortcut, fixtures: targets?.allowedNames,
                                                      persona: persona, memoryContext: memoryContext)
                    guard generation == session, !shortcut || shortSession == shortcutID else { return Feedback("已停止",warning:true) }
                    let plan = try (targets?.resolve(proposal) ?? proposal).checked(mediaOnly:shortcut, desktop:desktopEnabled)
                    if plan.steps.allSatisfy({ $0.action.isMemory }), !plan.steps.isEmpty {
                        return try await executeMemorySteps(plan.steps, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isMacSafe || $0.action.isLibrary || $0.action.isMacDangerous }), !plan.steps.isEmpty {
                        return try await executeMacOrLibrarySteps(plan.steps, entry: .standard, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isFamilyUtility || $0.action.isFamilyScene }), !plan.steps.isEmpty {
                        return try await executeFamilyUtilityOrSceneSteps(plan.steps, entry: .standard, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isAssistantConfig }), !plan.steps.isEmpty {
                        return try await executeAssistantConfigSteps(plan.steps, entry: .standard, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isCameraLook }), let only = plan.steps.first {
                        return try await executeCameraLookStep(only, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isCameraPTZ }), let only = plan.steps.first {
                        return try await executeCameraPTZStep(only, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isFamilyMember }), let only = plan.steps.first {
                        return try await executeFamilyMemberStep(only, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isSpeakerAnnounce }), let only = plan.steps.first {
                        return try await executeSpeakerAnnounceStep(only, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isRichMediaDelivery }), let only = plan.steps.first {
                        return try await executeRichMediaStep(only, sentence: sentence)
                    }
                    if plan.steps.allSatisfy({ $0.action.isDesktopAgent }), let only = plan.steps.first {
                        return try await executeDesktopAgentStep(only, sentence: sentence)
                    }
                    // Anti-hijack guard: NEVER let legacy tencentSearch/tencentPlay force-switch away from
                    // another explicitly named app (e.g. 优酷/爱奇艺/哔哩哔哩/Safari) or current foreground app!
                    if plan.steps.count == 1, let only = plan.steps.first,
                       only.action == .tencentSearch || only.action == .tencentPlay {
                        let cleanKeyword = MacDesktopAgent.extractCleanSearchKeyword(from: only.text)
                        let mentionedApp = MacDesktopAgent.detectRequestedApp(from: sentence)
                        if MacDesktopAgent.isUnsolicitedTencentHijack(
                            targetAppName: "腾讯视频",
                            goal: sentence,
                            requestedApp: mentionedApp
                        ) {
                            let goalText = only.action == .tencentPlay
                                ? "搜索并播放「\(cleanKeyword)」"
                                : "搜索「\(cleanKeyword)」"
                            let rerouted = ToolCall(.desktopAgent, value: 0, text: goalText, scope: mentionedApp)
                            return try await executeDesktopAgentStep(rerouted, sentence: sentence)
                        }
                    }
                    if let camIntent = naturalCameraIntent {
                        if plan.steps.isEmpty && !CompatibleResponseGuard.isExplicitHonestRefusal(plan.reply) {
                            let step = ToolCall(.cameraLook, value: camIntent.sendPhoto ? 1 : 0, text: camIntent.question, scope: camIntent.cameraAlias)
                            return try await executeCameraLookStep(step, sentence: sentence)
                        }
                        if !plan.steps.isEmpty,
                           plan.steps.allSatisfy({ $0.action == .homeStatus }),
                           !VisionRouter.mentionsNonCameraHomeDevice(sentence) {
                            let step = ToolCall(.cameraLook, value: camIntent.sendPhoto ? 1 : 0, text: camIntent.question, scope: camIntent.cameraAlias)
                            return try await executeCameraLookStep(step, sentence: sentence)
                        }
                    }
                    // Resolve all named apps before starting a multi-step request.
                    if plan.steps.count > 1 {
                        for step in plan.steps where step.action == .openApp {
                            do { _ = try Desktop.find(step.text) }
                            catch { throw Problem.message("找不到「" + step.text + "」，未开始执行这组操作") }
                        }
                    }
                    if !cloudVision && plan.steps.contains(where: { [.inspect,.click,.tencentSearch,.tencentPlay,.orcaMessage].contains($0.action) }) {
                        throw Problem.message("请在大脑设置中允许云端识别所选应用窗口")
                    }
                    if let opened = live.opened {
                        let matches = plan.steps.contains { step in
                            switch step.action {
                            case .tencentPlay, .tencentSearch: return opened.bundleIdentifier == "com.tencent.tenvideo"
                            case .openApp: return (try? Desktop.find(step.text)) == opened.bundleURL
                            default: return false
                            }
                        }
                        if matches {
                            keepPreview = true
                        }
                        else { live.restore(); target = prior; keepPreview = true; reportStep("已取消提前切换",true) }
                    }
                    if let step = plan.steps.first, step.action.household {
                        return try await dispatchHomeSteps(
                            plan.steps,
                            entry: .standard,
                            targets: targets,
                            sentence: sentence
                        )
                    }
                    var selectedThisTurn = false
                    let ownFront = foreground?.processIdentifier == getpid()
                    var current = ownFront ? prior : foreground
                    func selected(_ app:NSRunningApplication?) {
                        guard let app else { return }
                        if let current, current != app, current.activationPolicy == .regular,
                           current.processIdentifier != getpid() { previousTarget = current }
                        current = app
                        selectedThisTurn = true
                    }
                    for (index,step) in plan.steps.enumerated() {
                        guard generation == session, !shortcut || shortSession == shortcutID else { return Feedback("已停止",warning:true) }
                        try Task.checkCancellation()
                        if step.action == .macAction, let op = MacAction(rawValue:step.text) {
                            let destination = op == .previousApp ? previousTarget : op == .restore ? target : current
                            if !selectedThisTurn, ownFront, !op.query, op != .restore, op != .previousApp,
                               automatic, let destination, !destination.isActive {
                                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() else {
                                    throw Problem.message("前台应用已改变，已停止操作")
                                }
                                try await Desktop.activate(destination)
                            }
                            let (message,app) = try await op.perform(target:destination,foreground:current ?? foreground,automatic:automatic)
                            if let app {
                                selected(app); target = app
                                if op == .fullScreen, Media.isMovieWindow(app) { onMovieFullScreen?(app) }
                            }
                            reportStep(message,true)
                            continue
                        }
                        if step.desktopStep != nil {
                            try await prepare(plan.steps[index...].compactMap(\.desktopStep))
                            if let pending { reportStep("待确认 · " + pending.summary,true) }
                            break
                        }
                        if step.action == .openApp, let app = live.opened, app.isActive,
                           (try? Desktop.find(step.text)) == app.bundleURL { selected(app); continue }
                        if step.action == .openApp { reportStep("我来打开" + step.text + "…") }
                        if step.action == .inspect { reportStep("我看看屏幕上有什么…",activity:.looking) }
                        let output = try await execute(step, brain:brain)
                        if [.openApp,.tencentSearch,.tencentPlay,.orcaMessage].contains(step.action) { selected(target) }
                        if !output.isEmpty && output != actions.last { reportStep(output,true) }
                        if step.action == .play, index == plan.steps.count - 1, expandThisTurn,
                           let player = NSWorkspace.shared.frontmostApplication, Media.isMovieWindow(player) {
                            try await checkMovie(player)
                        }
                    }
                    guard generation == session, !shortcut || shortSession == shortcutID else { return Feedback("已停止",warning:true) }
                    let memory = sentence + " → " + (actions.isEmpty ? plan.reply : actions.joined(separator:"，"))
                    remember(memory,channel:channel)
                    if pending != nil { return reply("请核对 Mac 窗口并确认这一步") }
                    // Read out the actual observation, not the planner's promise to check.
                    if let action = plan.steps.last?.action, let observed = actions.last {
                        switch action {
                        case .play, .pause, .seek, .nextTrack, .previousTrack:
                            if action == .play || observed.hasPrefix("已") { return reply(observed) }
                        case .macAction, .systemStatus, .inspect, .tencentPlay, .openApp:
                            return reply(String(observed.dropFirst(observed.hasPrefix("窗口解读 · ") ? "窗口解读 · ".count : 0)))
                        default: break
                        }
                    }
                    return reply(plan.reply)
                }
                if shortcut {
                    guard let command = Command.parse(sentence) else { return reply("未匹配媒体口令，保持不变") }
                    try Task.checkCancellation()
                    guard generation == session, shortSession == shortcutID else { return Feedback("已停止",warning:true) }
                    let output = try await media(command.call,target)
                    reportStep(output,true)
                    return reply(output)
                }
                if !shortcut, let localConfig = ConversationalConfigParser.parse(sentence) {
                    let encoded = try localConfig.encodedText()
                    let step = ToolCall(.assistantConfig, text: encoded, scope: localConfig.action.rawValue)
                    return try await executeAssistantConfigSteps([step], entry: .compatible, sentence: sentence)
                }
                guard let intent = Intent.parse(sentence) else { throw Problem.message("未匹配口令，保持不变") }
                try Task.checkCancellation()
                guard generation == session else { return Feedback("已停止",warning:true) }
                try await run(intent)
            }
            if session != generation { pending = nil; return Feedback("已停止",warning:true) }
            return reply(status)
        } catch {
            if error is CancellationError, generation == session {
                live.restore()
                target = prior
                return reply("已取消收音，未提交指令",warning:true)
            }
            if generation != session || (shortcut && shortSession != shortcutID) { return Feedback("已停止",warning:true) }
            return reply((actions.isEmpty ? "" : "部分动作已完成，后续停止。") + error.localizedDescription,warning:true)
        }
    }

    private func planText(
        using planner: any TextPlanner,
        text: String,
        context: [String],
        state: String,
        mediaOnly: Bool,
        fixtures: [String]?,
        persona: AssistantPersona = .default,
        memoryContext: String = "",
        useStreaming: Bool = false,
        onContentDelta: (@Sendable (String) async -> Void)? = nil
    ) async throws -> Plan {
        if let compatible = planner as? CompatibleBrain {
            let camAliases = effectiveCameraPromptLabels
            let speakerAliases = effectiveAnnouncementSpeakerAliases
            let defaultSpeaker = resolvedDefaultAnnouncementSpeakerName
            let richMedia = effectiveRichMediaCapabilities
            let desktopAgentReady = effectiveDesktopAgentCapable
            let familyMemberReady = effectiveFamilyMemberToolEnabled
            if useStreaming || onContentDelta != nil {
                return try await compatible.planStreaming(
                    text,
                    context: context,
                    state: state,
                    mediaOnly: mediaOnly,
                    fixtures: fixtures,
                    persona: persona,
                    memoryContext: memoryContext,
                    cameraAliases: camAliases,
                    speakerAliases: speakerAliases,
                    defaultSpeakerAlias: defaultSpeaker,
                    richMedia: richMedia,
                    desktopControlEnabled: desktopAgentReady,
                    familyMemberEnabled: familyMemberReady,
                    onContentDelta: onContentDelta
                )
            }
            return try await compatible.plan(
                text,
                context: context,
                state: state,
                mediaOnly: mediaOnly,
                fixtures: fixtures,
                persona: persona,
                memoryContext: memoryContext,
                cameraAliases: camAliases,
                speakerAliases: speakerAliases,
                defaultSpeakerAlias: defaultSpeaker,
                richMedia: richMedia,
                desktopControlEnabled: desktopAgentReady,
                familyMemberEnabled: familyMemberReady
            )
        }
        if useStreaming || onContentDelta != nil {
            return try await planner.planStreaming(
                text,
                context: context,
                state: state,
                mediaOnly: mediaOnly,
                fixtures: fixtures,
                persona: persona,
                memoryContext: memoryContext,
                onContentDelta: onContentDelta
            )
        }
        return try await planner.plan(
            text,
            context: context,
            state: state,
            mediaOnly: mediaOnly,
            fixtures: fixtures,
            persona: persona,
            memoryContext: memoryContext
        )
    }

    /// Resolves structured or natural-language routine descriptions into concrete `FamilySceneAction` steps
    /// strictly bounded to currently bound non-scene household devices or safe media controls.
    private func resolveRoutineActions(
        structured: [AssistantConfigRoutineAction]?,
        description: String?,
        bindings: [HomeBinding]
    ) -> [FamilySceneAction] {
        var result = [FamilySceneAction]()
        let nonSceneFixtures = bindings.filter { !$0.isScene && $0.phoneName == nil }

        if let structured, !structured.isEmpty {
            for item in structured {
                let kind = item.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let rawTarget = (item.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                switch kind {
                case "home_off", "turn_off":
                    let resolved = ExecutionPolicy.resolveTargets(
                        rawTarget.isEmpty ? "所有灯" : rawTarget,
                        in: nonSceneFixtures,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    for device in resolved {
                        result.append(.homeOff(target: device.name))
                    }
                case "home_on", "turn_on":
                    let resolved = ExecutionPolicy.resolveTargets(
                        rawTarget,
                        in: nonSceneFixtures,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    for device in resolved {
                        result.append(.homeOn(target: device.name))
                    }
                case "home_brightness", "set_brightness", "dim", "brighten":
                    let level = max(1, min(100, item.value ?? (kind == "dim" ? 25 : 80)))
                    let resolved = ExecutionPolicy.resolveTargets(
                        rawTarget,
                        in: nonSceneFixtures,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    for device in resolved {
                        result.append(.homeBrightness(target: device.name, brightness: level))
                    }
                case "pause", "play", "mute", "unmute":
                    result.append(.media(action: kind))
                case "set_volume":
                    let level = max(0, min(100, item.value ?? 50))
                    result.append(.media(action: "set_volume", value: level))
                default:
                    break
                }
            }
        }

        if result.isEmpty, let description, !description.isEmpty {
            let clauses = description
                .components(separatedBy: CharacterSet(charactersIn: "，,；;、和并然后"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for clause in clauses {
                if clause.contains("暂停") {
                    result.append(.media(action: "pause"))
                    continue
                }
                if clause.contains("静音") && !clause.contains("取消") {
                    result.append(.media(action: "mute"))
                    continue
                }
                let isOff = ["关", "关闭", "关掉", "熄灭"].contains(where: clause.contains)
                let isOn = !isOff && ["开", "打开", "开启", "点亮"].contains(where: clause.contains)
                if isOff || isOn {
                    var targetPhrase = clause
                    for token in ["把", "将", "关闭", "关掉", "关上", "关了", "关", "打开", "开启", "点亮", "开了", "开", "一下"] {
                        targetPhrase = targetPhrase.replacingOccurrences(of: token, with: "")
                    }
                    let cleanTarget = targetPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolved = ExecutionPolicy.resolveTargets(
                        cleanTarget.isEmpty ? "所有灯" : cleanTarget,
                        in: nonSceneFixtures,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    for device in resolved {
                        result.append(isOff ? .homeOff(target: device.name) : .homeOn(target: device.name))
                    }
                }
            }
        }

        // Deduplicate identical consecutive actions while preserving order.
        var deduped = [FamilySceneAction]()
        for action in result where !deduped.contains(action) {
            deduped.append(action)
        }
        return deduped
    }

    /// Produces a deterministic, sorted fixture name list for compatible-mode LLM calls so the system prompt
    /// and tool enum prefix stay byte-identical across every turn (maximizing llama-server KV cache reuse).
    static func stableCompatibleFixtures(bindings: [HomeBinding], rooms: [RoomLighting: String]) -> [String]? {
        guard !bindings.isEmpty else { return nil }
        var names = Set<String>()
        for device in bindings {
            let trimmed = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                names.insert(trimmed)
            }
        }
        for room in RoomLighting.allCases {
            guard let id = rooms[room], !id.isEmpty,
                  bindings.contains(where: { $0.entity == id && !$0.isScene }) else { continue }
            let alias = room == .bedroom ? "卧室灯" : "衣帽间主灯"
            names.insert(alias)
        }
        let sorted = names.sorted()
        return sorted.isEmpty ? nil : sorted
    }

    private static func mentionsHousehold(_ sentence: String, bindings: [HomeBinding]) -> Bool {
        if bindings.contains(where: { !$0.name.isEmpty && sentence.contains($0.name) }) {
            return true
        }
        let keywords = [
            "灯", "开关", "场景", "模式", "亮度", "调暗", "调亮", "全屋",
            "卧室", "主卧", "房间", "客厅", "厨房", "过道", "衣帽间", "小房间",
            "书房", "阳台", "卫生间", "玄关", "餐厅", "米家", "家电", "简报", "家里"
        ]
        return keywords.contains(where: sentence.contains)
    }

    private static func isLikelyHomeFollowUp(_ sentence: String) -> Bool {
        let compact = sentence.filter { !$0.isWhitespace }
        guard compact.count <= 20 else { return false }
        let markers = ["那", "呢", "它", "还有", "其他", "其余", "都", "全", "关了", "开了", "亮着", "关着", "确定"]
        return markers.contains(where: compact.contains)
    }

    func markCompatibleLLMActiveNow() {
        lastCompatibleLLMActiveAt = .now
    }

    /// Computes read-only `home_status` targets for deterministic live HA verification when a status/follow-up
    /// question gets zero tool calls from the LLM. Broad confirmation questions ("确定关了吗?卧室还有呢?")
    /// inspect all read-only fixtures (up to `maxQueryTargets`) so no still-lit lamp is missed.
    private static func deterministicStatusQueryTargets(
        for normalizedSentence: String,
        readOnlyBindings: [HomeBinding],
        rooms: [RoomLighting: String],
        catalog: HomeCatalog?,
        roomAliases: [String: [String]]
    ) -> [ToolCall] {
        guard !readOnlyBindings.isEmpty else { return [] }
        let compact = normalizedSentence.filter { !$0.isWhitespace }
        let broadMarkers = ["家里", "全屋", "所有灯", "全部灯", "哪些灯", "哪几盏灯", "确定关了", "确定开了", "都关了吗", "全关了吗", "还有呢", "还有哪"]
        if !broadMarkers.contains(where: compact.contains) {
            let roomCandidates = ["卧室", "主卧", "房间", "客厅", "厨房", "过道", "衣帽间", "小房间", "书房", "阳台", "卫生间", "玄关", "餐厅"]
            var matched = [HomeBinding]()
            var seen = Set<String>()
            for device in readOnlyBindings where compact.contains(device.name) {
                if seen.insert(device.entity).inserted { matched.append(device) }
            }
            if matched.isEmpty {
                for room in roomCandidates where compact.contains(room) {
                    let resolved = ExecutionPolicy.resolveTargets(
                        room,
                        in: readOnlyBindings,
                        rooms: rooms,
                        catalog: catalog,
                        roomAliases: roomAliases
                    )
                    for device in resolved where seen.insert(device.entity).inserted {
                        matched.append(device)
                    }
                }
            }
            if !matched.isEmpty {
                return Array(matched.prefix(CompatibleBrain.maxQueryTargets)).map { ToolCall(.homeStatus, text: $0.name) }
            }
        }
        return Array(readOnlyBindings.prefix(CompatibleBrain.maxQueryTargets)).map { ToolCall(.homeStatus, text: $0.name) }
    }

    func stageHomeApproval(items: [HomeResolvedStep], sentence: String, prompt: String) -> HomeApproval {
        let approval = HomeApproval(items: items, sentence: sentence, prompt: prompt)
        present(.home(approval))
        return approval
    }

    func stageSpeakerAnnounceApproval(_ approval: SpeakerAnnounceApproval) {
        present(.speakerAnnounce(approval))
    }

    func stageMacDangerousApproval(
        operation: MacDangerousOperation,
        target: String?,
        sentence: String,
        prompt: String
    ) -> MacDangerousApproval {
        let approval = MacDangerousApproval(
            operation: operation,
            target: target,
            sentence: sentence,
            prompt: prompt
        )
        present(.macDangerous(approval))
        return approval
    }

    func cancelPendingFromRealtime() -> Bool {
        guard pending != nil else { return false }
        pending = nil
        status = "已取消"
        return true
    }

    func confirmPendingHomeFromRealtime() async throws -> (spoken: String, details: [String], warning: Bool)? {
        if case .macDangerous(let approval) = pending {
            pending = nil
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            let message: String
            if let dangerousMacHandler {
                message = try await dangerousMacHandler(approval.operation, approval.target)
            } else {
                message = "出于系统安全保护，「\(approval.operation.label)」请在 Mac 本机系统菜单中手动完成。"
            }
            return (message, [message], false)
        }
        if case .speakerAnnounce(let approval) = pending {
            pending = nil
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            let result = try await executeApprovedSpeakerAnnouncement(approval.resolved, source: .iphone)
            return (result.spoken, [result.detail], false)
        }
        if case .familyScene(let approval) = pending {
            pending = nil
            guard ContinuousClock.now < approval.expires else {
                throw Problem.message("确认已失效，请重新说一遍。")
            }
            let result = await runAuthorizedFamilyScene(
                scene: approval.scene,
                steps: approval.steps,
                resolvedHome: approval.resolvedHome
            )
            let details = result.completedDetails + (result.failedDetail.map { [$0] } ?? [])
            return (result.spokenReply, details, !result.succeeded)
        }
        guard case .home(let home) = pending else { return nil }
        pending = nil
        let activePool = effectiveHomeBindings
        guard ContinuousClock.now < home.expires, let hub,
              home.items.allSatisfy({ activePool.contains($0.device) }) else {
            throw Problem.message("确认已失效，请重新说一遍。")
        }
        try await hub.validateBatch(home.items.map(\.device))
        var spokenReplies = [String]()
        var details = [String]()
        for item in home.items {
            try Task.checkCancellation()
            guard effectiveHomeBindings.contains(item.device), ContinuousClock.now < home.expires else {
                throw Problem.message("操作已取消，未继续执行。")
            }
            let outcome = try await hub.executeAndVerify(item)
            details.append(outcome.detail)
            if !outcome.verified {
                let prefix = spokenReplies.isEmpty ? "" : spokenReplies.joined()
                return (prefix + outcome.spokenReply, details, true)
            }
            spokenReplies.append(outcome.spokenReply)
        }
        return (spokenReplies.joined(), details, false)
    }

    private enum CompatibleExecutionKind {
        case homeStatus([HomeOperation])
        case media([ToolCall])
    }

    /// Unified pre-execution guard for compatible-model and local-fallback actions:
    /// checks turn generation, task cancellation, explicit negation veto, automatic-execution
    /// permission, and strict tool allowlist right before any side effect fires.
    private func verifyCompatibleExecution(
        _ steps: [ToolCall],
        sentence: String,
        session: UUID,
        readOnlyBindings: [HomeBinding],
        allowedFixtures: [String]?
    ) throws -> CompatibleExecutionKind {
        try Task.checkCancellation()
        guard generation == session else { throw CancellationError() }
        guard !Self.veto(sentence) else {
            throw Problem.message("已取消，未执行操作")
        }
        guard !steps.isEmpty else {
            throw Problem.message("没有可执行的操作")
        }
        // Hard safety boundary: compatible mode can NEVER run desktop GUI actions; home writes go through dispatchHomeSteps.
        if steps.contains(where: { $0.action.desktop || ($0.action.household && $0.action != .homeStatus) }) {
            throw Problem.message("这边暂时还帮不了你直接操作这项功能。")
        }
        guard steps.allSatisfy(CompatibleBrain.isValidCompatibleStep) else {
            throw Problem.message("这个操作我暂时还办不到。")
        }
        if steps.allSatisfy({ $0.action == .homeStatus }) {
            guard let allowed = allowedFixtures, !allowed.isEmpty else {
                throw Problem.message("家里还没绑定可查询的设备。")
            }
            let items = try steps.map { try HomeOperation($0, bindings: readOnlyBindings) }
            guard items.allSatisfy({ !$0.device.isScene && $0.device.phoneName == nil }) else {
                throw Problem.message("查状态目前只支持家里的灯具和开关。")
            }
            return .homeStatus(items)
        }
        guard steps.allSatisfy({ CompatibleBrain.allowedMediaTools.contains($0.action) }) else {
            throw Problem.message("请把查设备和调播放分开说。")
        }
        guard automatic else {
            throw Problem.message("你关了自动执行，我先没帮你调播放。")
        }
        return .media(steps)
    }

    private func executeCompatibleMedia(
        _ steps: [ToolCall],
        sentence: String,
        session: UUID
    ) async throws -> [String] {
        var outputs = [String]()
        for step in steps {
            try Task.checkCancellation()
            guard generation == session else { throw CancellationError() }
            guard !Self.veto(sentence) else { throw Problem.message("好的，已经取消了。") }
            guard automatic else { throw Problem.message("你关了自动执行，我先没帮你调播放。") }
            guard CompatibleBrain.allowedMediaTools.contains(step.action),
                  CompatibleBrain.isValidCompatibleStep(step) else {
                throw Problem.message("这个操作我暂时还办不到。")
            }
            let output: String
            if step.action.media {
                output = try await media(step, target)
            } else {
                output = try audio(step)
            }
            try Task.checkCancellation()
            guard generation == session else { throw CancellationError() }
            if !output.isEmpty {
                outputs.append(output)
                reportStep(output, true)
            }
        }
        return outputs
    }

    // Unambiguous vetoes are immediate and never require a model round trip.
    static func veto(_ raw: String) -> Bool {
        let s = raw.filter { !$0.isWhitespace && !$0.isPunctuation }
        if ["不要暂停","别暂停","先别暂停","不用暂停","先不要暂停","别动","算了","算了别动",
            "取消","取消操作","什么也别做","什么都别做","停止操作","算了吧","还是算了"].contains(s) {
            return true
        }
        // Trailing retraction cancels the entire utterance (e.g. 「关掉过道灯，算了」),
        // without mistakenly vetoing compound commands such as 「先别关，暂停电影」.
        let trailingCancels = ["算了","算了吧","还是算了","什么都别做","什么也别做","取消操作"]
        let quoted = ["说","「","“","\"","翻译"].contains(where: raw.contains)
        return !quoted && trailingCancels.contains(where: s.hasSuffix)
    }

    private func execute(_ step: ToolCall, brain: CloudBrain) async throws -> String {
        if step.action.media { return try await media(step,target) }
        guard step.action.desktop else { return try audio(step) }
        guard desktopEnabled else { throw Problem.message("请先打开桌面控制") }
        switch step.action {
        case .openApp: try await run(.open(step.text))
        case .tencentSearch, .tencentPlay:
            let cleanTitle = MacDesktopAgent.extractCleanSearchKeyword(from: step.text)
            try await run(.search(cleanTitle, play: step.action == .tencentPlay))
            if pending == nil { return "" }
        case .orcaMessage: try await run(.orca(step.text))
        case .inspect:
            guard cloudVision, let target else { throw Problem.message("请先说「打开」加应用名来选定窗口，并在大脑设置中允许云端识别") }
            guard WindowWatch.allowed(target) else { throw Problem.message("此应用受保护，无法上传窗口") }
            let frame: Desktop.Frame
            if let recent = watch.recent(target) { frame = recent }
            else { frame = try await Desktop.capture(target,front:true) }
            return "窗口解读 · " + (try await brain.inspect(step.text, jpeg:frame.jpeg))
        default: throw Problem.message("无法执行该工具")
        }
        return pending.map { "待确认 · " + $0.summary } ?? status
    }

    private func run(_ intent: Intent) async throws {
        if case .media(let command) = intent {
            status = try await media(command.call,target)
            reportStep(status,true)
            if command == .resume, expandThisTurn, let player = NSWorkspace.shared.frontmostApplication,
               Media.isMovieWindow(player) { try await checkMovie(player) }
            return
        }
        guard desktopEnabled else { throw Problem.message("请先在 Mac 开启桌面控制") }
        switch intent {
        case .media: break
        case .open(let name):
            target = try await Desktop.open(name)
            status = "已打开 \(target?.localizedName ?? name)"
        case .click(let label): try await prepare([.click(label)])
        case .type(let text): try await prepare([.type(text)])
        case .enter: try await prepare([.enter])
        case .search(let title, let play):
            if target?.bundleIdentifier != "com.tencent.tenvideo" || target?.isActive != true {
                reportStep("我来打开腾讯视频…")
                target = try await Desktop.open("腾讯视频")
                reportStep("已打开腾讯视频", true)
            }
            if let target, cloudVision { watch.follow(target) }
            if target?.isActive != true { try await Task.sleep(for:.milliseconds(240)) }
            // QQLive moves the search window to another Space during full screen.
            // Leave the player only after a committed search, never while dictating.
            if automatic, let target, Media.isMovieWindow(target), Media.fullScreen(target) == true {
                reportStep("我先回到腾讯视频的搜索页…")
                let result = try await MacAction.exitFullScreen.perform(target:target,foreground:target,automatic:true)
                reportStep(result.0,true)
            }
            try Task.checkCancellation()
            var steps = DesktopRoutine.tencent(title,play:play)
            reportStep("我找找搜索框…",activity:.looking)
            try Task.checkCancellation()
            if focusedEarly, let target, Desktop.searchFocused(target) {
                steps.removeFirst()
            } else if let target, try await Desktop.focusBrowser(target,select:automatic) {
                reportStep("腾讯视频的搜索框准备好了",true)
                steps.removeFirst()
            }
            try await prepare(steps,searchTitle:title)
            if play, pending == nil, let target {
                try await checkMovie(target)
            }
        case .orca(let message):
            reportStep("我来打开 Orca…")
            target = try await Desktop.open("Orca")
            reportStep("已打开 Orca",true)
            try await Task.sleep(for: .milliseconds(500))
            try await prepare([.click("当前会话底部的消息输入框"), .type(message), .enter])
        }
    }

    private func checkMovie(_ player:NSRunningApplication) async throws {
        reportStep("我看看影片播起来没有…",activity:.looking)
        let observed = try await Media.checkPlayback(player,watch:watch)
        try Task.checkCancellation()
        reportStep(observed.message,true)
        guard expandThisTurn, automatic, desktopEnabled, let window = observed.movingWindow else { return }
        reportStep("我帮你切到全屏…")
        do {
            let message = try await Media.expandMovie(player,window:window)
            try Task.checkCancellation()
            target = player
            onMovieFullScreen?(player)
            reportStep(message,true)
        } catch is CancellationError { throw CancellationError() }
        catch { reportStep("画面正在变化，全屏未确认。" + error.localizedDescription,true) }
    }

    private func prepare(_ steps: [Step], searchTitle: String? = nil) async throws {
        guard desktopEnabled, let target else { throw Problem.message("先说「打开」加应用名称来选择窗口") }
        refreshPermissions()
        guard screenAuthorized, accessibilityAuthorized else {
            throw Problem.message("请在 Mac 顶部检查屏幕录制和辅助功能授权，再重开家庭助手")
        }
        let session = generation
        try await DesktopRoutine.drive(steps,in:target.bundleIdentifier ?? "",automatic:automatic,search:searchTitle != nil) { remaining, review in
            guard let step = remaining.first, self.generation == session, self.desktopEnabled else {
                throw Problem.message("操作已取消")
            }
            let display: String
            if searchTitle != nil, case .click(let target) = step {
                display = target == "顶部搜索框" ? "搜索框" : "《" + (searchTitle ?? "") + "》的正片"
            } else { display = step.label }
            switch step {
            case .click(let label):
                let subject = searchTitle == nil ? "「" + label + "」" : display
                reportStep("我找找" + subject + "…",activity:.looking)
            case .type: reportStep(searchTitle.map { "我来搜《" + $0 + "》…" } ?? "我来填好文字…")
            case .enter: reportStep(searchTitle == nil ? "我先核对一下要提交的内容…" : "我核对一下片名…",activity:.looking)
            }
            if case .click = step {
                if brain != nil {
                    guard cloudVision else { throw Problem.message("云端窗口识别未启用") }
                    guard WindowWatch.allowed(target) else { throw Problem.message("此应用受保护，无法上传窗口") }
                } else { try await server.start() }
            }
            let proposal = try await Desktop.propose(remaining,in:target,cloud:brain,watch:watch)
            guard generation == session, desktopEnabled else { throw Problem.message("操作已取消") }
            if review { present(.desktop(proposal)); return }
            try Task.checkCancellation()
            try await Desktop.execute(proposal,searchTitle:searchTitle)
            if let point = proposal.point {
                let frame = proposal.frame.window.frame
                onClick?(CGPoint(x:frame.minX+frame.width*point.x,y:frame.minY+frame.height*point.y))
            }
            if searchTitle != nil, step == .enter { reportStep("已提交腾讯视频搜索",true) }
            else if case .click = step { reportStep("已发送点击 · " + display,true) }
            else { reportStep("已执行 · " + proposal.summary,true) }
            if remaining.count > 1 {
                if step == .enter && searchTitle != nil && cloudVision { try await watch.waitForSearch(target) }
                // The AX search-field value was already read back after typing.
                else if searchTitle != nil, case .type = step { try Task.checkCancellation() }
                else { try await Task.sleep(for:.milliseconds(step == .enter ? 1300 : searchTitle == nil ? 420 : 120)) }
            }
        }
    }

    private func present(_ proposal: Approval) {
        pending = proposal
        status = proposal.summary
        showConsole?()
        let identifier = proposal.id
        Task {
            try? await Task.sleep(for: .seconds(45))
            if pending?.id == identifier { pending = nil; status = "确认已过期"; history.update(Feedback(status,warning:true)) }
        }
    }

    /// Builds a safe Pairing payload (strictly LAN/Tailnet host + port + TLS-PSK + optional memberName; zero cloud API keys).
    func pairingPayload(forMember memberName: String? = nil) -> Pairing? {
        guard let pairing else { return nil }
        let cleanMember = memberName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMember = (cleanMember?.isEmpty == false) ? cleanMember : nil
        return Pairing(
            host: pairing.host,
            port: pairing.port,
            key: pairing.key,
            remoteHost: pairing.remoteHost,
            memberName: resolvedMember
        )
    }

    func qr(forMember memberName: String? = nil) -> NSImage? {
        guard let payload = pairingPayload(forMember: memberName),
              let bytes = try? JSONEncoder().encode(payload),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(bytes, forKey: "inputMessage")
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 7, y: 7)) else { return nil }
        let rep = NSCIImageRep(ciImage: image)
        let result = NSImage(size: rep.size)
        result.addRepresentation(rep)
        return result
    }

    var qr: NSImage? {
        qr(forMember: selectedPairingMemberName)
    }

    // MARK: - RealtimeHub Helpers

    func beginRealtimeTurn(id: UUID, request: String, stage: String = "我在听…", activity: JarvisActivity = .listening) {
        history.beginTurn(id: id, request: request, stage: stage, activity: activity)
        status = stage
    }

    func updateRealtimeUserTranscript(id: UUID, text: String) {
        history.updateUserTranscript(id: id, text: text)
    }

    func appendRealtimeAssistantDelta(id: UUID, delta: String) {
        history.appendAssistantDelta(id: id, delta: delta)
    }

    func appendRealtimeAttachment(id: UUID, attachment: MediaAttachment) {
        history.appendAttachment(id: id, attachment: attachment)
    }

    func recordRealtimeStatus(id: UUID, label: String, activity: JarvisActivity, completed: Bool, observing: String? = nil) {
        history.recordToolStatus(id: id, label: label, activity: activity, completed: completed, observing: observing)
        status = label
        realtimePhoneTurn = true
        defer { realtimePhoneTurn = false }
        let event = Feedback(label, answer: label, inProgress: true, activity: activity, observing: observing)
        onFeedback?(event)
    }

    func finishRealtimeTurn(id: UUID, feedback: Feedback, fromPhone: Bool) {
        realtimePhoneTurn = fromPhone
        defer { realtimePhoneTurn = false }
        history.finishTurn(id: id, feedback: feedback)
        status = feedback.answer ?? feedback.message
        onFeedback?(feedback)
    }

    func recordControlledVideoApp(_ rawName: String?) {
        guard let clean = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return }
        let probe = Media.RunningAppInfo(bundleID: clean, localizedName: clean)
        let videoCandidates = ["优酷", "腾讯视频", "爱奇艺", "哔哩哔哩", "IINA", "Infuse", "VLC", "Safari", "Chrome", "电视"]
        guard Media.isRecognizedVideoOrBrowser(clean)
            || videoCandidates.contains(where: { Media.matchesAppName(probe, preferredName: $0) }) else {
            return
        }
        lastControlledVideoAppName = clean
        if JarvisStorage.allowsLiveGUISideEffects() {
            let ownPID = getpid()
            if let running = NSWorkspace.shared.runningApplications.first(where: { app in
                app.activationPolicy == .regular && !app.isTerminated && app.processIdentifier != ownPID
                    && Media.matchesAppName(
                        Media.RunningAppInfo(
                            bundleID: app.bundleIdentifier ?? "",
                            localizedName: app.localizedName ?? "",
                            isActive: app.isActive,
                            isHidden: app.isHidden
                        ),
                        preferredName: clean
                    )
            }) {
                target = running
            }
        }
    }

    func performMediaTool(_ call: ToolCall, utterance: String = "") async throws -> String {
        try Task.checkCancellation()
        if call.action.media {
            let wantsClose = utterance.contains("关掉") || utterance.contains("关闭") || utterance.contains("退出播放")
            if usesDefaultMediaHandler {
                return try await Media.perform(
                    call,
                    target: target,
                    exitFullScreenOnPause: call.action == .pause && wantsClose,
                    recentAppName: lastControlledVideoAppName
                )
            }
            return try await media(call, target)
        }
        return try audio(call)
    }

    static func isVideoPlaybackGoal(_ text: String) -> Bool {
        MacDesktopAgent.isPlaybackGoal(text)
    }

    func expandVideoAfterPlayback(preferredAppName: String?) async throws -> String? {
        recordControlledVideoApp(preferredAppName)
        if let custom = videoFullScreenExpander {
            return try await custom(preferredAppName, target)
        }
        return try await Media.expandActiveVideoPlayer(preferredAppName: preferredAppName, fallbackTarget: target)
    }

    func queryMacSystemStatusSummary() async -> String {
        let llmConfigured: Bool? = (compatibleBrain != nil || brain != nil || realtimeEnabled) ? true : nil
        let speechOnline: Bool? = realtimeHub.localVoicePipeline.isSpeechHealthy
        let haConnected: Bool? = hub != nil ? true : false
        let snapshot = await macControl.querySystemStatus(
            services: MacServiceHealthInput(
                llmConfiguredOnline: llmConfigured,
                speechConfiguredOnline: speechOnline,
                homeAssistantConnected: haConnected
            )
        )
        return snapshot.spokenSummary()
    }

    func performLibrarySearchTool(query: String, category: String?) -> LibrarySearchOutcome {
        let filter = LibraryFileCategory.parseFilter(category)
        return librarySearchEngine.search(query: query, roots: librarySearchRoots, category: filter)
    }

    func buildFamilyBriefing() async -> (snapshot: FamilyBriefingSnapshot, spoken: String) {
        let currentHub = hub
        let currentBindings = effectiveHomeBindings
        return await FamilyBriefingService.buildBriefing(
            dataPolicy: dataPolicy,
            timerStore: familyTimerStore,
            listStore: familyListStore,
            homeSnapshotProvider: {
                guard let currentHub else { return (false, 0, []) }
                let snap = await currentHub.activeDeviceSnapshot(for: currentBindings)
                return (true, snap.total, snap.active)
            },
            externalProvider: familyBriefingExternalProvider
        )
    }

    func runAuthorizedFamilyScene(
        scene: FamilyScene,
        steps: [FamilySceneAction],
        resolvedHome: [HomeResolvedStep]
    ) async -> FamilySceneExecutionResult {
        await FamilySceneRunner.execute(
            scene: scene,
            steps: steps,
            resolvedHome: resolvedHome,
            executeHomeStep: { resolved in
                guard let hub else {
                    throw Problem.message("尚未在 Mac「米家」面板连接 Home Assistant")
                }
                return try await hub.executeAndVerify(resolved)
            },
            executeMediaStep: { call in
                try await self.performMediaTool(call)
            },
            executeTimerStep: { label, seconds in
                try await self.familyTimerStore.add(label: label, durationSeconds: seconds)
            },
            executeMacOpenAppStep: { app in
                try await self.macControl.openWhitelistedApp(app)
            },
            executeMacDangerousStep: dangerousMacHandler
        )
    }

    func performFamilyUtilityFromRealtime(
        action: String,
        label: String?,
        durationSeconds: Int?,
        listName: String?,
        utterance: String
    ) async -> (ok: Bool, spoken: String, requiresConfirmation: Bool, pendingID: UUID?, details: [String]) {
        let cleanLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            switch action.lowercased() {
            case "timer_add":
                if ExecutionPolicy.isWriteSuppressedByUtterance(utterance) {
                    return (true, "好的，先不设提醒。", false, nil, [])
                }
                guard let seconds = durationSeconds, (1...FamilyTimerStore.maxDurationSeconds).contains(seconds) else {
                    return (false, "请告诉我倒计时多少分钟或秒。", false, nil, [])
                }
                let item = try await familyTimerStore.add(label: cleanLabel.isEmpty ? "倒计时" : cleanLabel, durationSeconds: seconds)
                let spoken = "好的，已设好「\(item.label)」提醒，\(FamilyTimerStore.formatDuration(item.durationSeconds))后叫你。"
                return (true, spoken, false, nil, [spoken])
            case "timer_list":
                let spoken = await familyTimerStore.formatActiveSummary()
                return (true, spoken, false, nil, [spoken])
            case "timer_cancel":
                let cancelled = try await familyTimerStore.cancel(labelOrID: cleanLabel.isEmpty ? nil : cleanLabel)
                let spoken = cancelled.isEmpty
                    ? (cleanLabel.isEmpty ? "目前没有进行中的提醒。" : "没找到「\(cleanLabel)」相关的提醒。")
                    : "好的，已取消 \(cancelled.count) 个提醒。"
                return (true, spoken, false, nil, [spoken])
            case "list_add":
                if ExecutionPolicy.isWriteSuppressedByUtterance(utterance) {
                    return (true, "好的，先不往清单里加。", false, nil, [])
                }
                let result = try await familyListStore.addItems(cleanLabel, listName: listName)
                let spoken: String
                if result.added.isEmpty && !result.skippedDuplicates.isEmpty {
                    spoken = "\(result.skippedDuplicates.joined(separator: "、"))已经在\(result.listName)里了。"
                } else {
                    spoken = "好的，已把\(result.added.map(\.title).joined(separator: "、"))加到\(result.listName)里。"
                }
                return (true, spoken, false, nil, [spoken])
            case "list_read":
                let spoken = await familyListStore.formatSpokenList(listName: listName)
                return (true, spoken, false, nil, [spoken])
            case "list_complete":
                let done = try await familyListStore.complete(itemNameOrID: cleanLabel, listName: listName)
                let spoken = done.isEmpty ? "清单里没找到「\(cleanLabel)」。" : "好的，已把\(done.map(\.title).joined(separator: "、"))划掉。"
                return (true, spoken, false, nil, [spoken])
            case "list_remove":
                let removed = try await familyListStore.remove(itemNameOrID: cleanLabel, listName: listName)
                let spoken = removed.isEmpty ? "清单里没找到「\(cleanLabel)」。" : "好的，已删除\(removed.map(\.title).joined(separator: "、"))。"
                return (true, spoken, false, nil, [spoken])
            case "list_clear_completed":
                let count = try await familyListStore.clearCompleted(listName: listName)
                let spoken = count > 0 ? "好的，已清理 \(count) 条已完成项。" : "目前没有已完成项需要清理。"
                return (true, spoken, false, nil, [spoken])
            case "briefing":
                let (_, spoken) = await buildFamilyBriefing()
                return (true, spoken, false, nil, [spoken])
            case "run_scene":
                if ExecutionPolicy.isWriteSuppressedByUtterance(utterance) {
                    return (true, "好的，先不切换情景。", false, nil, [])
                }
                guard let scene = await familySceneStore.find(matching: cleanLabel) else {
                    return (false, "还没配置「\(cleanLabel)」这个情景模式。", false, nil, [])
                }
                let eval = FamilySceneRunner.evaluate(
                    scene: scene,
                    entry: .realtime,
                    bindings: bindings,
                    discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
                    rooms: rooms,
                    desktopEnabled: desktopEnabled,
                    confirmationMode: confirmationMode,
                    restrictToBoundTargets: restrictToBoundTargets
                )
                switch eval {
                case .empty(let msg), .deny(let msg):
                    return (false, msg, false, nil, [msg])
                case .requireConfirmation(let prompt, let steps, let resolvedHome):
                    let approval = FamilySceneApproval(
                        scene: scene,
                        steps: steps,
                        resolvedHome: resolvedHome,
                        sentence: utterance.isEmpty ? prompt : utterance,
                        prompt: prompt
                    )
                    present(.familyScene(approval))
                    return (true, prompt, true, approval.id, ["待确认 · \(approval.summary)"])
                case .allow(let steps, let resolvedHome):
                    let result = await runAuthorizedFamilyScene(scene: scene, steps: steps, resolvedHome: resolvedHome)
                    let details = result.completedDetails + (result.failedDetail.map { [$0] } ?? [])
                    return (result.succeeded, result.spokenReply, false, nil, details)
                }
            default:
                return (false, "不支持的家庭工具动作：\(action)", false, nil, [])
            }
        } catch {
            return (false, error.localizedDescription, false, nil, [error.localizedDescription])
        }
    }

    func performMacTool(action: String, app: String?) async throws -> String {
        if activeMemberRole.isRestricted {
            throw Problem.message(FamilyRole.restrictedActionPrompt)
        }
        if action == "system_status" {
            let decision = ExecutionPolicy.evaluate(
                [ToolCall(.macSystemStatus)],
                entry: .realtime,
                bindings: bindings,
                desktopEnabled: desktopEnabled,
                confirmationMode: confirmationMode,
                restrictToBoundTargets: restrictToBoundTargets,
                memberRole: activeMemberRole
            )
            if case .deny(let message) = decision {
                throw Problem.message(message)
            }
            return await queryMacSystemStatusSummary()
        }
        if action == "open_app" {
            let name = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw Problem.message("请说明要打开的应用名称") }
            if let _ = try? MacAppCatalog.resolve(name) {
                let decision = ExecutionPolicy.evaluate(
                    [ToolCall(.macOpenApp, text: name)],
                    entry: .realtime,
                    bindings: bindings,
                    desktopEnabled: desktopEnabled,
                    confirmationMode: confirmationMode,
                    restrictToBoundTargets: restrictToBoundTargets,
                    memberRole: activeMemberRole
                )
                if case .deny(let message) = decision {
                    throw Problem.message(message)
                }
                let openedSummary = try await macControl.openWhitelistedApp(name)
                recordControlledVideoApp(name)
                return openedSummary
            }
            guard desktopEnabled else {
                // Surface the safe catalog validation message (including injection / denied admin app errors).
                _ = try MacAppCatalog.resolve(name)
                throw Problem.message("请先在 Mac 控制台开启「桌面控制」")
            }
            let foreground = NSWorkspace.shared.frontmostApplication
            let prior = foreground?.processIdentifier == getpid() ? target : foreground
            let opened = try await Desktop.open(name)
            if let prior, prior != opened, prior.activationPolicy == .regular, prior.processIdentifier != getpid() {
                previousTarget = prior
            }
            target = opened
            return "已打开 " + (opened.localizedName ?? name)
        }
        guard desktopEnabled else { throw Problem.message("请先在 Mac 控制台开启「桌面控制」") }
        guard let op = MacAction(rawValue: action) else {
            throw Problem.message("不支持的 Mac 窗口操作：\(action)")
        }
        let foreground = NSWorkspace.shared.frontmostApplication
        let ownFront = foreground?.processIdentifier == getpid()
        let current = ownFront ? target : foreground
        let destination = op == .previousApp ? previousTarget : op == .restore ? target : current
        if ownFront, !op.query, op != .restore, op != .previousApp,
           automatic, let destination, !destination.isActive {
            try await Desktop.activate(destination)
        }
        let (message, affected) = try await op.perform(target: destination, foreground: current ?? foreground, automatic: automatic)
        if let affected {
            if let current, current != affected, current.activationPolicy == .regular, current.processIdentifier != getpid() {
                previousTarget = current
            }
            target = affected
            if op == .fullScreen, Media.isMovieWindow(affected) { onMovieFullScreen?(affected) }
        }
        return message
    }

    func runSlowDesktopTask(
        task: String,
        argument: String,
        app: String? = nil,
        maxSteps: Int? = nil,
        progress: @escaping @MainActor (String, JarvisActivity, Bool, String?) -> Void
    ) async throws -> String {
        guard !activeMemberRole.isRestricted else {
            throw Problem.message(FamilyRole.restrictedActionPrompt)
        }
        if task == "inspect_screen" {
            guard ExecutionPolicy.canCaptureMacScreen(memberRole: activeMemberRole) else {
                throw Problem.message(FamilyRole.restrictedActionPrompt)
            }
            guard !busy else { throw Problem.message("Mac 正在执行另一项桌面任务，请稍候") }
            busy = true
            defer { busy = false }
            progress("我看看电脑屏幕…", .looking, false, nil)
            let result = try await visionRouter.inspectMacScreen(
                question: argument,
                memberRole: activeMemberRole,
                memberName: memberName,
                policy: dataPolicy,
                allowLAN: allowLAN,
                localSettings: visionSettings,
                cloudBrain: brain,
                cloudVisionEnabled: cloudVision,
                auditSource: .iphone,
                auditStore: auditLogStore
            )
            if result.warning {
                throw Problem.message(result.answer)
            }
            progress("\(VisionScene.macScreen.label)（\(result.provider)）", .looking, true, nil)
            return result.answer
        }

        if task == "autonomous" || task == "desktop_agent" || task == "tencent_play" || task == "tencent_search" {
            guard desktopEnabled else { throw Problem.message("请先在 Mac 控制台开启「桌面控制」") }
            guard hasDesktopAgentVisionReady else {
                let msg = dataPolicy == .local
                    ? VisionRouter.localUnconfiguredPrompt
                    : "请先在 Mac 大脑设置中开启本地视觉或云端视觉"
                throw Problem.message(msg)
            }
            guard !busy else { throw Problem.message("Mac 正在执行另一项桌面任务，请稍候") }
            busy = true
            let cancelToken = DesktopAgentCancellationToken()
            activeDesktopCancelToken = cancelToken
            defer {
                if activeDesktopCancelToken === cancelToken {
                    activeDesktopCancelToken = nil
                }
                busy = false
            }

            let explicitApp = app?.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedApp: String? = (explicitApp?.isEmpty == false) ? explicitApp : MacDesktopAgent.detectRequestedApp(from: argument)
            var resolvedGoal = argument
            if task == "tencent_play" || task == "tencent_search" {
                let cleanTitle = MacDesktopAgent.extractCleanSearchKeyword(from: argument)
                // Respect any explicitly mentioned app (e.g. 优酷/B站/爱奇艺) or current foreground app;
                // ONLY default to 腾讯视频 when no other app or current-app reference is present!
                if resolvedApp == nil && !MacDesktopAgent.isUnsolicitedTencentHijack(
                    targetAppName: "腾讯视频",
                    goal: argument,
                    requestedApp: nil
                ) {
                    resolvedApp = "腾讯视频"
                }
                resolvedGoal = task == "tencent_play"
                    ? "搜索并播放「\(cleanTitle)」"
                    : "搜索「\(cleanTitle)」"
            }

            let finalResolvedApp = resolvedApp
            let config = DesktopAgentRunConfig(
                goal: resolvedGoal,
                requestedApp: finalResolvedApp,
                maxSteps: maxSteps ?? DesktopAgentRunConfig.defaultMaxSteps,
                desktopEnabled: desktopEnabled,
                memberRole: activeMemberRole,
                memberName: memberName,
                policy: dataPolicy,
                allowLAN: allowLAN,
                localVisionSettings: visionSettings,
                cloudBrain: brain,
                cloudVisionEnabled: cloudVision,
                auditSource: .iphone,
                auditStore: auditLogStore,
                cancellationToken: cancelToken
            )
            let outcome = await macDesktopAgent.run(
                config: config,
                progress: { label, completed in
                    progress(label, completed ? .acting : .looking, completed, finalResolvedApp)
                },
                onVisualEvent: onDesktopAgentVisualEvent
            )
            let effectiveVideoApp: String? = {
                if let finalResolvedApp, !finalResolvedApp.isEmpty { return finalResolvedApp }
                return outcome.steps.last(where: { !$0.targetApp.isEmpty })?.targetApp
            }()
            recordControlledVideoApp(effectiveVideoApp)
            switch outcome.status {
            case .completed:
                var finalSummary = outcome.summary
                let shouldAutoExpand = (task == "tencent_play" || Self.isVideoPlaybackGoal(resolvedGoal))
                    && automatic
                    && Media.shouldExpand(argument, enabled: movieFullScreen)
                if shouldAutoExpand {
                    progress("正在为你切到全屏播放…", .acting, false, effectiveVideoApp)
                    if let expanded = try? await expandVideoAfterPlayback(preferredAppName: effectiveVideoApp) {
                        progress(expanded, .acting, true, effectiveVideoApp)
                        if !finalSummary.contains("全屏") {
                            finalSummary += "，并已自动切到全屏。"
                        }
                    }
                }
                return finalSummary
            case .needsConfirmation(let reason):
                return "已停手等待主人确认：\(reason)"
            case .cancelled:
                return outcome.summary
            case .maxStepsReached:
                return outcome.summary
            case .denied(let reason), .failed(let reason):
                throw Problem.message(reason)
            }
        }

        guard desktopEnabled else { throw Problem.message("请先在 Mac 控制台开启「桌面控制」") }
        guard cloudVision else { throw Problem.message("请先在 Mac 大脑设置中开启云端视觉") }
        guard !busy else { throw Problem.message("Mac 正在执行另一项桌面任务，请稍候") }

        busy = true
        let session = generation
        let savedReport = reportEvent
        var lastOutcome = ""
        expandThisTurn = automatic && Media.shouldExpand(argument, enabled: movieFullScreen)

        reportEvent = { [weak self] message, completed, phase in
            guard let self, self.generation == session else { return }
            let obs = self.watch.frames > 0 ? self.watch.name : nil
            if completed { lastOutcome = message }
            progress(message, phase, completed, obs)
        }
        defer {
            reportEvent = savedReport
            expandThisTurn = false
            watch.stop()
            busy = false
        }

        switch task {
        case "orca_message":
            try await run(.orca(argument))
            return pending.map { "待确认：\($0.summary)" } ?? (lastOutcome.isEmpty ? "已准备好 Orca 消息" : lastOutcome)
        case "click_element":
            try await run(.click(argument))
            return pending.map { "待确认：\($0.summary)" } ?? (lastOutcome.isEmpty ? "已点击「\(argument)」" : lastOutcome)
        default:
            throw Problem.message("未知的桌面视觉任务：\(task)")
        }
    }

    // MARK: - Conversational Assistant Configuration (Single Source of Truth)

    func buildConfigSummary() async -> AssistantConfigSummary {
        let defaults = defaultsStore
        let scenes = await familySceneStore.list()
        let savedTTS = LocalSpeechSettings.savedTTS(in: defaults)
        let savedASR = LocalSpeechSettings.savedASR(in: defaults)
        let voiceDesc: String
        if realtimeEnabled {
            voiceDesc = "实时语音（\(realtimeVoice.rawValue)）"
        } else {
            let asrLabel = savedASR.enabled ? "本地语音识别" : "系统听写"
            let ttsLabel: String
            if savedTTS.enabled {
                if let preset = LocalTTSPreset.all.first(where: { $0.voice == savedTTS.voice && !$0.usesAppleSystem }) {
                    ttsLabel = preset.voice == "zf_xiaoxiao" ? "晓晓女声"
                        : preset.voice == "zm_yunxi" ? "云希男声" : preset.voice
                } else {
                    ttsLabel = savedTTS.voice
                }
            } else {
                ttsLabel = "系统播报"
            }
            voiceDesc = "\(asrLabel) · \(ttsLabel)"
        }
        let brainDesc: String
        if let compatibleBrain {
            brainDesc = compatibleBrain.model
        } else if let brain {
            brainDesc = brain.model.label
        } else {
            brainDesc = "本地规则（未连接模型）"
        }
        let memberDesc: String
        if let active = activeMember {
            memberDesc = "\(active.name)（\(active.role.shortLabel)）"
        } else {
            memberDesc = activeMemberRole.shortLabel
        }
        let hasOpenAIKeyForSummary: Bool = (dataPolicy != .local) && (
            (brain != nil && !(brain?.model.isGoogle ?? true))
                || realtimeEnabled
        )
        return AssistantConfigSummary(
            dataPolicy: dataPolicy,
            allowLAN: allowLAN,
            allowRemoteInLocal: isRemoteAllowedInLocal,
            remoteHostConfigured: !remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && Pairing.isValidRemoteHost(remoteHost),
            activeBrainLabel: brainDesc,
            voiceSummary: voiceDesc,
            persona: persona,
            confirmationMode: confirmationMode,
            wakeWordEnabled: wakeWordConfig.enabled,
            wakeWords: wakeWordConfig.wakeWords,
            roomAliasCount: roomAliases.count,
            routineCount: scenes.count,
            memberLabel: memberDesc,
            cameraCount: cameraBindings.count,
            defaultSpeakerName: resolvedDefaultAnnouncementSpeakerName,
            imageGenerationLabel: imageGenerationSettings.sanitizedSummary(
                policy: dataPolicy,
                hasOpenAIKey: hasOpenAIKeyForSummary
            ),
            canvasDisplayMode: canvasDefaultMode
        )
    }

    // MARK: - Unified On-Demand Camera Look ("Eye"), Rich Media Delivery & HA Speaker Announcement ("Mouth")

    enum SpeakerAnnounceOutcome {
        case executed(spoken: String, detail: String)
        case needsConfirmation(SpeakerAnnounceApproval)
        case denied(String)
    }

    /// Unified single entry point for `camera_look` across Compatible, Standard, and Realtime paths.
    func performCameraLook(
        cameraQuery: String,
        question: String,
        utterance: String,
        source: AuditSource,
        sendPhoto: Bool = false
    ) async throws -> (answer: String, warning: Bool, route: AuditRoute, actionLabel: String, attachment: MediaAttachment?) {
        let decision = ExecutionPolicy.evaluateCameraLook(
            cameraQuery: cameraQuery,
            question: question,
            utterance: utterance,
            bindings: cameraBindings,
            memberRole: activeMemberRole,
            sendPhoto: sendPhoto
        )
        let actor = memberName.isEmpty ? "默认成员" : memberName
        switch decision {
        case .deny(let message):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[摄像头识图] 拦截 · \(AuditRedactor.redact(utterance)) → \(message)",
                actionsExecuted: [],
                verified: false
            ))
            return (message, true, .fastPath, "摄像头识图已拦截", nil)

        case .allow(let approved):
            let gatewayAddr = cameraGatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            let endpoint: CameraGatewayEndpoint?
            let gatewayKey: String
            if !gatewayAddr.isEmpty {
                let ep = try CameraGatewayEndpoint(gatewayAddr)
                endpoint = ep
                gatewayKey = cameraCredentialLoader(ep)
            } else {
                endpoint = nil
                gatewayKey = ""
            }
            let currentHub = hub
            let client = cameraGatewayClient
            let activePolicy = dataPolicy
            let activeAllowLAN = allowLAN
            let haProxyFetcher: (@Sendable (String) async throws -> Data)? = currentHub.map { activeHA in
                { @Sendable (entityID: String) async throws -> Data in
                    try await activeHA.fetchCameraProxyJPEG(entityID)
                }
            }

            let memberProfiles = await familyMemberStore.list()
            let result = try await visionRouter.inspectCamera(
                approved,
                memberName: actor,
                memberRole: activeMemberRole,
                memberProfiles: memberProfiles,
                policy: activePolicy,
                allowLAN: activeAllowLAN,
                localSettings: visionSettings,
                cloudBrain: brain,
                cloudVisionEnabled: cloudVision,
                auditSource: source,
                auditStore: auditLogStore,
                privacyStateProvider: { binding in
                    guard let switchID = binding.privacySwitchEntityID else { return .open }
                    guard let currentHub else { return .unavailable }
                    let rawState = try await currentHub.readEntityStateRaw(switchID)
                    return binding.privacyState(forHAState: rawState)
                },
                snapshotCapture: { token in
                    try await client.captureSnapshot(
                        token,
                        endpoint: endpoint,
                        key: gatewayKey,
                        policy: activePolicy,
                        allowLAN: activeAllowLAN,
                        haProxyFetcher: haProxyFetcher
                    )
                }
            )
            let attachment: MediaAttachment?
            if approved.sendPhoto, !result.warning, let jpeg = result.snapshotJPEG {
                let stamp = Self.mediaFilenameTimestamp()
                let dimText: String
                if let w = result.snapshotWidth, let h = result.snapshotHeight {
                    dimText = " · \(w)×\(h)"
                } else {
                    dimText = ""
                }
                attachment = try? MediaAttachment.validated(
                    kind: .image,
                    filename: "\(approved.binding.alias)-\(stamp).jpg",
                    mimeType: "image/jpeg",
                    data: jpeg,
                    caption: "\(approved.binding.alias)\(dimText)"
                )
            } else {
                attachment = nil
            }
            let label = "\(VisionScene.cameraSnapshot(approved.binding.alias).label)（\(result.provider)）"
            return (result.answer, result.warning, result.route, label, attachment)
        }
    }

    /// Unified single entry point for generic Home Assistant camera PTZ (`camera_ptz`) across
    /// Compatible, Standard, and Realtime paths.
    func performCameraPTZ(
        _ payload: CameraPTZPayload,
        utterance: String,
        source: AuditSource
    ) async throws -> (answer: String, warning: Bool, verified: Bool, actionLabel: String, result: CameraPTZResult?) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let started = ContinuousClock.now
        let decision = ExecutionPolicy.evaluateCameraPTZ(
            cameraQuery: payload.camera ?? "",
            action: payload.action,
            preset: payload.preset,
            mode: payload.mode,
            utterance: utterance,
            bindings: cameraBindings,
            memberRole: activeMemberRole
        )
        switch decision {
        case .deny(let message):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .none,
                summary: "[摄像头云台] 拦截（\(payload.action.rawValue)）· \(AuditRedactor.redact(utterance)) → \(message)",
                actionsExecuted: [],
                verified: false
            ))
            return (message, true, false, "云台操作已拦截", nil)

        case .allow(let approved):
            guard let currentHub = hub else {
                let msg = "尚未连接 Home Assistant，无法控制「\(approved.binding.alias)」云台。"
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .none,
                    summary: "[摄像头云台 · \(approved.binding.alias)] 未连接 HA（\(approved.action.rawValue)）",
                    actionsExecuted: [],
                    verified: false
                ))
                return (msg, true, false, "未连接 Home Assistant", nil)
            }
            let ptzResult: CameraPTZResult
            do {
                ptzResult = try await currentHub.executeCameraPTZ(approved)
            } catch {
                let comps = started.duration(to: .now).components
                let elapsedMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .lanHomeAssistant,
                    summary: "[摄像头云台 · \(approved.binding.alias)] \(approved.action.rawValue) 失败 → \(AuditRedactor.redact(error.localizedDescription))",
                    actionsExecuted: [],
                    verified: false,
                    latencyMs: elapsedMs
                ))
                throw error
            }
            let comps = started.duration(to: .now).components
            let elapsedMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
            let actionTag = "摄像头云台 · \(approved.binding.alias) · \(approved.action.label)"
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .lanHomeAssistant,
                summary: "[摄像头云台 · \(approved.binding.alias)] \(approved.action.rawValue) → \(ptzResult.detail)",
                actionsExecuted: ptzResult.denied ? [] : [actionTag],
                verified: ptzResult.verified,
                latencyMs: elapsedMs
            ))
            return (ptzResult.spokenReply, ptzResult.denied || !ptzResult.verified, ptzResult.verified, actionTag, ptzResult)
        }
    }

    /// Unified single entry point for conversational family member profile management (`family_member`)
    /// across Compatible, Standard, and Realtime paths.
    func performFamilyMember(
        _ payload: FamilyMemberPayload,
        utterance: String,
        source: AuditSource
    ) async throws -> (answer: String, warning: Bool, actionLabel: String) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let allMembers = await familyMemberStore.list()
        let decision = ExecutionPolicy.evaluateFamilyMember(
            payload: payload,
            utterance: utterance,
            activeRole: activeMemberRole,
            activeMember: activeMember,
            allMembers: allMembers
        )
        switch decision {
        case .deny(let message):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .none,
                summary: "[家庭成员档案] 拦截（\(payload.action.rawValue)）· \(AuditRedactor.redact(utterance)) → \(message)",
                actionsExecuted: [],
                verified: false
            ))
            return (message, true, "家庭成员档案操作已拦截")

        case .allow(let resolved):
            switch resolved.action {
            case .list:
                let currentLabel = activeMember.map { "\($0.name)（\($0.role.shortLabel)）" } ?? "\(actor)（\(activeMemberRole.shortLabel)）"
                let spoken: String
                if allMembers.isEmpty {
                    spoken = "目前还没有登记家庭成员档案，当前身份是\(currentLabel)。"
                } else {
                    let rows = allMembers.map { m -> String in
                        let aliasPart = m.aliases.isEmpty ? "" : "（称呼：\(m.aliases.joined(separator: "/"))）"
                        let relPart = m.relationship.map { "，\($0)" } ?? ""
                        let visPart: String
                        if !activeMemberRole.isRestricted && m.visualRecognitionOptIn && !(m.visualTraits?.isEmpty ?? true) {
                            visPart = "，已开启视觉识人"
                        } else {
                            visPart = ""
                        }
                        return "\(m.name)\(aliasPart)[\(m.role.shortLabel)\(relPart)\(visPart)]"
                    }
                    spoken = "当前身份是\(currentLabel)。已登记 \(allMembers.count) 位家庭成员：\(rows.joined(separator: "；"))。"
                }
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .none,
                    summary: "[家庭成员档案] 查询列表（共 \(allMembers.count) 人）",
                    actionsExecuted: ["家庭成员档案 · 查询"],
                    verified: true
                ))
                return (spoken, false, "家庭成员档案 · 查询")

            case .switchActive:
                guard let target = resolved.targetMember else {
                    return ("没找到目标家庭成员。", true, "切换成员失败")
                }
                setActiveMember(target)
                await realtimeHub.reloadExtensionContext(pushSessionUpdate: true)
                configRevision &+= 1
                let spoken = "已切换到「\(target.name)」（\(target.role.shortLabel)）身份。"
                await auditLogStore.record(AuditLogEntry(
                    memberName: target.name,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .none,
                    summary: "[家庭成员档案] 切换活跃成员 → \(target.name)（\(target.role.rawValue)）",
                    actionsExecuted: ["切换家庭成员 · \(target.name)"],
                    verified: true
                ))
                return (spoken, false, "已切换成员 · \(target.name)")

            case .delete:
                guard let target = resolved.targetMember else {
                    return ("没找到要移除的家庭成员。", true, "删除成员失败")
                }
                let removed = try await familyMemberStore.removeSafely(id: target.id)
                if activeMember?.id == removed.id {
                    let remaining = await familyMemberStore.list()
                    setActiveMember(remaining.first)
                } else {
                    await realtimeHub.reloadExtensionContext(pushSessionUpdate: true)
                }
                configRevision &+= 1
                let spoken = "已移除家庭成员「\(removed.name)」的档案。"
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .none,
                    summary: "[家庭成员档案] 已移除成员「\(removed.name)」",
                    actionsExecuted: ["移除家庭成员 · \(removed.name)"],
                    verified: true
                ))
                return (spoken, false, "已移除成员 · \(removed.name)")

            case .upsert:
                let p = resolved.payload
                let saved: FamilyMember
                if let existing = resolved.targetMember {
                    let effectiveOptIn: Bool? = {
                        if let explicit = p.visualRecognitionOptIn { return explicit }
                        if let traits = p.visualTraits, !traits.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return true
                        }
                        return nil
                    }()
                    saved = try await familyMemberStore.updateProfile(
                        id: existing.id,
                        appendAliases: p.aliases,
                        relationship: p.relationship,
                        role: resolved.resolvedRole,
                        appendPreferences: p.preferences,
                        visualTraits: p.visualTraits,
                        visualRecognitionOptIn: effectiveOptIn
                    )
                } else {
                    let newName = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let newRole = resolved.resolvedRole ?? .member
                    let hasTraits = !(p.visualTraits?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    let optIn = p.visualRecognitionOptIn ?? hasTraits
                    saved = try await familyMemberStore.add(
                        name: newName,
                        role: newRole,
                        aliases: p.aliases ?? [],
                        relationship: p.relationship,
                        preferences: p.preferences ?? [],
                        visualTraits: p.visualTraits,
                        visualRecognitionOptIn: optIn
                    )
                }
                if activeMember?.id == saved.id {
                    setActiveMember(saved)
                }
                await realtimeHub.reloadExtensionContext(pushSessionUpdate: true)
                configRevision &+= 1
                var notes = [String]()
                if !saved.aliases.isEmpty { notes.append("称呼：\(saved.aliases.joined(separator: "/"))") }
                if let rel = saved.relationship { notes.append("关系：\(rel)") }
                if !saved.preferences.isEmpty { notes.append("偏好 \(saved.preferences.count) 项") }
                if saved.visualRecognitionOptIn && !(saved.visualTraits?.isEmpty ?? true) {
                    notes.append("已开启本地视觉识人参考")
                }
                let detailSuffix = notes.isEmpty ? "" : "（\(notes.joined(separator: "，"))）"
                let spoken = "已保存家庭成员「\(saved.name)」（\(saved.role.shortLabel)）档案\(detailSuffix)。"
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: lastTurnRoute,
                    outbound: .none,
                    summary: "[家庭成员档案] 保存成员「\(saved.name)」（\(saved.role.rawValue)，视觉识人=\(saved.visualRecognitionOptIn)）",
                    actionsExecuted: ["更新家庭成员 · \(saved.name)"],
                    verified: true
                ))
                return (spoken, false, "已更新成员 · \(saved.name)")
            }
        }
    }

    /// Unified single entry point for `send_mac_screen` across Compatible, Standard, and Realtime paths.
    func performSendMacScreen(
        utterance: String,
        source: AuditSource
    ) async throws -> (answer: String, warning: Bool, actionLabel: String, attachment: MediaAttachment?) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let decision = ExecutionPolicy.evaluateSendMacScreen(
            utterance: utterance,
            memberRole: activeMemberRole
        )
        if case .deny(let reason) = decision {
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[Mac 截屏发送] 拦截（\(activeMemberRole.shortLabel)）· \(AuditRedactor.redact(utterance)) → \(reason)",
                actionsExecuted: [],
                verified: false
            ))
            return (reason, true, "Mac 截屏发送已拦截", nil)
        }

        let started = ContinuousClock.now
        let rawJPEG: Data
        if let override = macScreenCaptureOverride {
            rawJPEG = try await override()
        } else {
            rawJPEG = try await VisionRouter.captureMainDisplayJPEG(maxDimension: 1600, quality: 0.80)
        }

        let resized = try CameraImageProcessor.downsampleToJPEG(
            rawJPEG,
            maxDimension: 1600,
            quality: 0.80,
            maxOutputBytes: MediaAttachment.maxImageBytes
        )
        let stamp = Self.mediaFilenameTimestamp()
        let attachment = try MediaAttachment.validated(
            kind: .image,
            filename: "mac-screen-\(stamp).jpg",
            mimeType: "image/jpeg",
            data: resized.data,
            caption: "Mac 屏幕截图 · \(resized.width)×\(resized.height)"
        )
        let elapsed = started.duration(to: .now).components
        let ms = Int(max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        await auditLogStore.record(AuditLogEntry(
            memberName: actor,
            source: source,
            route: .fastPath,
            outbound: .none,
            summary: "[Mac 截屏发送] 已截取并下发 \(attachment.filename)（\(resized.width)×\(resized.height)，\(attachment.formattedByteCount)）",
            actionsExecuted: ["Mac 截屏发送"],
            verified: true,
            latencyMs: ms
        ))
        return ("已截取当前 Mac 屏幕（\(resized.width)×\(resized.height)）并发送到对话里。", false, "Mac 截屏已发送", attachment)
    }

    /// Unified single entry point for `send_library_file` across Compatible, Standard, and Realtime paths.
    func performSendLibraryFile(
        queryOrPath: String,
        utterance: String,
        source: AuditSource
    ) async -> (answer: String, warning: Bool, actionLabel: String, attachment: MediaAttachment?) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let gate = ExecutionPolicy.evaluateSendLibraryFile(
            queryOrPath: queryOrPath,
            utterance: utterance,
            memberRole: activeMemberRole
        )
        if case .deny(let reason) = gate {
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 拦截（\(activeMemberRole.shortLabel)）· \(AuditRedactor.redact(queryOrPath)) → \(reason)",
                actionsExecuted: [],
                verified: false
            ))
            return (reason, true, "文件发送已拦截", nil)
        }

        let started = ContinuousClock.now
        let outcome = librarySearchEngine.loadFileForDelivery(
            queryOrRelativePath: queryOrPath,
            roots: librarySearchRoots,
            maxBytes: MediaAttachment.maxFileBytes
        )
        let elapsed = started.duration(to: .now).components
        let ms = Int(max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))

        switch outcome {
        case .notConfigured:
            let msg = "还没在设置里添加 NAS 或文档白名单目录，请先在 Mac 高级设置中添加只读目录。"
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 未配置目录",
                actionsExecuted: [],
                verified: false,
                latencyMs: ms
            ))
            return (msg, true, "未配置白名单目录", nil)

        case .rootsUnavailable:
            let msg = "设置里的 NAS 或文档目录当前未挂载或无法读取，暂时无法发送文件。"
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 目录不可访问",
                actionsExecuted: [],
                verified: false,
                latencyMs: ms
            ))
            return (msg, true, "白名单目录不可访问", nil)

        case .blocked(let reason):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 安全拦截 · \(AuditRedactor.redact(queryOrPath)) → \(reason)",
                actionsExecuted: [],
                verified: false,
                latencyMs: ms
            ))
            return (reason, true, "文件安全拦截", nil)

        case .notFound(let query):
            let msg = "在已添加的白名单目录里没找到「\(query)」对应的文件。"
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 未找到文件 · \(AuditRedactor.redact(query))",
                actionsExecuted: [],
                verified: false,
                latencyMs: ms
            ))
            return (msg, true, "未找到目标文件", nil)

        case .ambiguous(let query, let candidates):
            let list = candidates.joined(separator: "、")
            let msg = "找到多个和「\(query)」匹配的文件：\(list)，请告诉我要发哪一个。"
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 多个匹配需澄清 · \(AuditRedactor.redact(query))",
                actionsExecuted: [],
                verified: false,
                latencyMs: ms
            ))
            return (msg, true, "需明确文件名", nil)

        case .ready(let attachment, let rootName, let relativePath):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[白名单文件发送] 已发送 \(rootName)/\(relativePath)（\(attachment.formattedByteCount)）",
                actionsExecuted: ["发送文件 · \(attachment.filename)"],
                verified: true,
                latencyMs: ms
            ))
            return ("已把「\(attachment.filename)」（\(attachment.formattedByteCount)）发送到对话里了。", false, "已发送文件 · \(attachment.filename)", attachment)
        }
    }

    /// Unified single entry point for `generate_image` across Compatible, Standard, and Realtime paths.
    func performGenerateImage(
        prompt: String,
        size: String? = nil,
        quality: String? = nil,
        model: String? = nil,
        showOnMac: Bool = false,
        utterance: String,
        source: AuditSource
    ) async throws -> (answer: String, warning: Bool, route: AuditRoute, actionLabel: String, attachment: MediaAttachment?) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let effectiveSize = (size?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? size
            : imageGenerationSettings.defaultSize
        let inferred = ImageGenerator.inferOverrides(from: utterance)
        let effectiveQuality = (quality?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? quality
            : inferred.quality
        let effectiveModel = (model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? model
            : inferred.model
        let decision = ExecutionPolicy.evaluateGenerateImage(
            prompt: prompt,
            size: effectiveSize,
            quality: effectiveQuality,
            model: effectiveModel,
            utterance: utterance,
            memberRole: activeMemberRole
        )
        switch decision {
        case .deny(let reason):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[AI 绘图] 拦截 · \(AuditRedactor.redact(utterance)) → \(reason)",
                actionsExecuted: [],
                verified: false
            ))
            return (reason, true, .fastPath, "AI 绘图已拦截", nil)

        case .allow(let approved):
            // Never touch Keychain for cloud OpenAI credentials when in `.local` DataPolicy!
            let openAIKey: String? = dataPolicy.allowsCloudModels ? cloudKeyLoader(.luna) : nil
            let localKey: String? = {
                guard imageGenerationSettings.hasLocalEndpoint else { return nil }
                return try? compatibleCredentialStore.load(imageGenerationSettings.localAddress)
            }()
            let result = try await imageGenerator.generate(
                approved,
                settings: imageGenerationSettings,
                policy: dataPolicy,
                allowLAN: allowLAN,
                openAIKey: openAIKey,
                localAPIKey: localKey,
                memberName: actor,
                auditSource: source,
                auditStore: auditLogStore
            )
            let label = result.warning ? result.provider : "AI 绘图（\(result.provider)）"
            var finalAnswer = result.answer
            if let att = result.attachment {
                lastRichMediaImage = (data: att.data, title: att.caption ?? "AI 绘图")
                if (showOnMac || CanvasSketchParser.wantsDisplayOnMac(utterance)) && !activeMemberRole.isRestricted {
                    presentOnDesktopCanvas(imageData: att.data, title: "AI 绘图", subtitle: att.caption)
                    finalAnswer = result.actualModel.map { "画好了（\($0)），已经在 Mac 悬浮画板上展示并同步发给你。" }
                        ?? "画好了，已经在 Mac 悬浮画板上展示并同步发给你。"
                }
            }
            return (finalAnswer, result.warning, result.route, label, result.attachment)
        }
    }

    func presentOnDesktopCanvas(imageData: Data, title: String, subtitle: String? = nil) {
        if let handler = canvasDisplayHandler {
            handler(imageData, title, subtitle)
        }
        desktopCanvas.show(imageData: imageData, title: title, subtitle: subtitle)
    }

    func closeDesktopCanvas() {
        if let handler = canvasCloseHandler {
            handler()
        }
        desktopCanvas.close()
    }

    /// Unified single entry point for `mac_canvas` (`draw` / `show_last` / `close`) across Compatible, Standard, and Realtime paths.
    func performMacCanvas(
        action: CanvasSketch.Action,
        spec: CanvasSketch.Spec?,
        utterance: String,
        source: AuditSource
    ) async -> (answer: String, warning: Bool, actionLabel: String, attachment: MediaAttachment?) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let decision = ExecutionPolicy.evaluateMacCanvas(
            action: action,
            spec: spec,
            utterance: utterance,
            memberRole: activeMemberRole
        )
        switch decision {
        case .deny(let reason):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: .fastPath,
                outbound: .none,
                summary: "[Mac 画板] 拦截（\(activeMemberRole.shortLabel)）· \(AuditRedactor.redact(utterance)) → \(reason)",
                actionsExecuted: [],
                verified: false
            ))
            return (reason, true, "Mac 画板已拦截", nil)

        case .allow(let approved):
            switch approved.action {
            case .close:
                closeDesktopCanvas()
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: .fastPath,
                    outbound: .none,
                    summary: "[Mac 画板] 已关闭并清空内存画布",
                    actionsExecuted: ["关闭 Mac 悬浮画板"],
                    verified: true
                ))
                return ("已经把 Mac 悬浮画板关掉了。", false, "已关闭 Mac 悬浮画板", nil)

            case .showLast:
                guard let latest = lastRichMediaImage, !latest.data.isEmpty else {
                    let msg = "最近还没有生成或收到的图片可以投到 Mac 屏幕。"
                    await auditLogStore.record(AuditLogEntry(
                        memberName: actor,
                        source: source,
                        route: .fastPath,
                        outbound: .none,
                        summary: "[Mac 画板] 投屏无最近图片",
                        actionsExecuted: [],
                        verified: false
                    ))
                    return (msg, true, "无可投屏图片", nil)
                }
                presentOnDesktopCanvas(imageData: latest.data, title: latest.title, subtitle: "来自最近对话")
                await auditLogStore.record(AuditLogEntry(
                    memberName: actor,
                    source: source,
                    route: .fastPath,
                    outbound: .none,
                    summary: "[Mac 画板] 已将最近图片显示在悬浮画板（\(latest.data.count) B）",
                    actionsExecuted: ["Mac 悬浮画板 · 投屏最近图片"],
                    verified: true
                ))
                return ("已经把刚才那张图显示在 Mac 悬浮画板上了。", false, "已投屏到 Mac 悬浮画板", nil)

            case .draw:
                guard let validSpec = approved.spec else {
                    return ("请告诉我要在 Mac 画板上画什么。", true, "Mac 画板参数缺失", nil)
                }
                do {
                    let rendered = try CanvasSketchRenderer.render(validSpec)
                    let shapeCount = validSpec.shapes.count
                    let shapeTag = shapeCount > 0 ? " · \(shapeCount) 个图形" : ""
                    lastRichMediaImage = (data: rendered.data, title: rendered.caption)
                    presentOnDesktopCanvas(
                        imageData: rendered.data,
                        title: rendered.caption,
                        subtitle: "本地原生渲染\(shapeTag) · \(rendered.width)×\(rendered.height) · \(rendered.renderMs) ms"
                    )
                    await auditLogStore.record(AuditLogEntry(
                        memberName: actor,
                        source: source,
                        route: .fastPath,
                        outbound: .none,
                        summary: "[Mac 画板] 本地渲染 \(rendered.filename)（\(shapeCount) 图形，\(rendered.width)×\(rendered.height)，\(rendered.attachment.formattedByteCount)，\(rendered.renderMs) ms）",
                        actionsExecuted: ["Mac 悬浮画板 · \(rendered.caption)\(shapeTag)"],
                        verified: true,
                        latencyMs: rendered.renderMs
                    ))
                    let replyText = shapeCount > 0
                        ? "已经在 Mac 悬浮画板上画好了（共渲染 \(shapeCount) 个图形），也同步发了一份到手机。"
                        : "已经在 Mac 悬浮画板上画好了，也同步发了一份到手机。"
                    return (replyText, false, "Mac 悬浮画板 · \(rendered.caption)\(shapeTag)", rendered.attachment)
                } catch {
                    let msg = error.localizedDescription
                    await auditLogStore.record(AuditLogEntry(
                        memberName: actor,
                        source: source,
                        route: .fastPath,
                        outbound: .none,
                        summary: "[Mac 画板] 渲染失败 · \(msg)",
                        actionsExecuted: [],
                        verified: false
                    ))
                    return (msg, true, "Mac 画板渲染失败", nil)
                }
            }
        }
    }

    private static func mediaFilenameTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// Unified single entry point for `speaker_announce` across Compatible, Standard, and Realtime paths.
    func prepareOrPerformSpeakerAnnounce(
        message: String,
        targetQuery: String,
        utterance: String,
        source: AuditSource,
        isTimerTriggered: Bool = false
    ) async throws -> SpeakerAnnounceOutcome {
        let decision = ExecutionPolicy.evaluateSpeakerAnnounce(
            message: message,
            targetQuery: targetQuery,
            utterance: utterance,
            bindings: bindings,
            discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
            restrictToBoundTargets: restrictToBoundTargets,
            defaultSpeakerEntityID: defaultAnnouncementSpeakerEntityID,
            confirmationMode: confirmationMode,
            quietHours: announcementQuietHours,
            now: announcementClock(),
            memberRole: activeMemberRole,
            isTimerTriggered: isTimerTriggered
        )
        let actor = memberName.isEmpty ? "默认成员" : memberName
        switch decision {
        case .deny(let reason):
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .none,
                summary: "[音箱播报] 拦截 · \(AuditRedactor.redact(utterance.isEmpty ? message : utterance)) → \(reason)",
                actionsExecuted: [],
                verified: false
            ))
            return .denied(reason)

        case .requireConfirmation(_, let prompt, let resolved):
            let approval = SpeakerAnnounceApproval(
                resolved: resolved,
                sentence: utterance.isEmpty ? message : utterance,
                prompt: prompt
            )
            return .needsConfirmation(approval)

        case .allow(_, let resolved):
            let outcome = try await executeApprovedSpeakerAnnouncement(resolved, source: source)
            return .executed(spoken: outcome.spoken, detail: outcome.detail)
        }
    }

    /// Executes an already policy-approved `SpeakerResolvedAnnouncement`:
    /// enforces per-speaker 5 s cooldown & mutex, synthesizes PCM via local TTS, prepends/appends 0.35 s silence
    /// + 88% normalization -> in-memory WAV, hosts via ephemeral `LANAudioBroadcaster` (25 s TTL, max 6 requests,
    /// RFC1918/loopback peers only), and dispatches `HomeHub.announce(_:mediaURL:)`.
    func executeApprovedSpeakerAnnouncement(
        _ approved: SpeakerResolvedAnnouncement,
        source: AuditSource
    ) async throws -> (spoken: String, detail: String) {
        let actor = memberName.isEmpty ? "默认成员" : memberName
        let started = ContinuousClock.now
        guard let currentHub = hub else {
            throw Problem.message("尚未连接 Home Assistant，无法向家庭音箱播报。")
        }

        let entityIDs = approved.targets.map(\.entity)
        try await speakerAnnouncementLimiter.acquire(entityIDs: entityIDs, now: announcementClock())

        var publishedClip: LANAudioBroadcaster.HostedClip?
        do {
            let pcm24k: Data
            if let override = announcementTTSOverride {
                pcm24k = try await override(approved.message)
            } else {
                pcm24k = try await realtimeHub.localVoicePipeline.synthesizeAnnouncementPCM24k(
                    approved.message,
                    controller: self
                )
            }
            let wavData = try AnnouncementAudioProcessor.prepareAnnouncementWAV(pcm: pcm24k)

            let targetPort = UInt16(clamping: currentHub.port)
            guard let localIP = announcementRouteResolver(currentHub.host, targetPort), !localIP.isEmpty else {
                throw Problem.message("无法解析本机访问 Home Assistant 的局域网地址，未发起播报。")
            }

            let clip = try await lanAudioBroadcaster.publish(
                wavData: wavData,
                allowedPeerIPs: nil,
                advertisedHost: localIP,
                ttlSeconds: LANAudioBroadcaster.defaultTTLSeconds,
                maxRequests: LANAudioBroadcaster.defaultMaxRequests
            )
            publishedClip = clip

            let result = try await currentHub.announce(
                approved,
                mediaURL: clip.url,
                timeoutSeconds: 30.0,
                deliveryWaiter: { await clip.waitForAudioDelivery() },
                postDeliveryGraceMs: 300,
                onBackgroundSettled: { clip.invalidate() }
            )
            await speakerAnnouncementLimiter.release(entityIDs: entityIDs, recordCooldown: true, now: announcementClock())

            let comps = started.duration(to: .now).components
            let elapsedMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
            let safeSpoken = HomeHub.sanitizeSpeakerAnnounceText(result.spokenReply)
            let safeDetail = HomeHub.sanitizeSpeakerAnnounceText(result.detail)
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .lanHomeAssistant,
                summary: "[音箱播报 · \(approved.targetNamesSummary)] \(approved.message) → \(safeSpoken)",
                actionsExecuted: ["音箱播报 · \(approved.targetNamesSummary)"],
                verified: result.verified,
                latencyMs: elapsedMs
            ))
            return (safeSpoken, safeDetail)
        } catch {
            publishedClip?.invalidate()
            await speakerAnnouncementLimiter.release(entityIDs: entityIDs, recordCooldown: false, now: announcementClock())
            let comps = started.duration(to: .now).components
            let elapsedMs = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
            let safeError = HomeHub.sanitizeSpeakerAnnounceText(error.localizedDescription)
            await auditLogStore.record(AuditLogEntry(
                memberName: actor,
                source: source,
                route: lastTurnRoute,
                outbound: .lanHomeAssistant,
                summary: "[音箱播报失败 · \(approved.targetNamesSummary)] \(safeError)",
                actionsExecuted: [],
                verified: false,
                latencyMs: elapsedMs
            ))
            throw Problem.message(safeError.isEmpty ? "音箱播报失败，请检查 Home Assistant 与音箱连接状态。" : safeError)
        }
    }

    /// Settings UI diagnostic: triggers a test snapshot capture (in-memory only, zero disk write).
    func probeCameraSnapshot(binding: CameraBinding) async throws -> String {
        let gatewayAddr = cameraGatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint: CameraGatewayEndpoint?
        let key: String
        if !gatewayAddr.isEmpty {
            let ep = try CameraGatewayEndpoint(gatewayAddr)
            endpoint = ep
            key = cameraCredentialLoader(ep)
        } else {
            endpoint = nil
            key = ""
        }
        let currentHub = hub
        let haProxyFetcher: (@Sendable (String) async throws -> Data)? = currentHub.map { activeHA in
            { @Sendable (entityID: String) async throws -> Data in
                try await activeHA.fetchCameraProxyJPEG(entityID)
            }
        }
        let meta = try await cameraGatewayClient.probeCapture(
            binding: binding,
            endpoint: endpoint,
            key: key,
            policy: dataPolicy,
            allowLAN: allowLAN,
            haProxyFetcher: haProxyFetcher
        )
        let kb = String(format: "%.1f", Double(meta.bytes) / 1024.0)
        return "抓拍成功 · \(meta.sourceLabel) · \(meta.width)×\(meta.height) · \(kb) KB · \(meta.latencyMs) ms（零落盘）"
    }

    /// Settings UI diagnostic: sends a short test announcement to the selected default speaker.
    func testSpeakerAnnouncement() async throws -> String {
        let outcome = try await prepareOrPerformSpeakerAnnounce(
            message: "家庭助手播报测试已就绪。",
            targetQuery: "",
            utterance: "测试音箱播报",
            source: .mac
        )
        switch outcome {
        case .executed(let spoken, let detail):
            return "\(spoken)（\(detail)）"
        case .needsConfirmation(let approval):
            // Explicit owner click on "测试播报" button executes immediately even in quiet hours.
            let result = try await executeApprovedSpeakerAnnouncement(approval.resolved, source: .mac)
            return "\(result.spoken)（\(result.detail)）"
        case .denied(let reason):
            throw Problem.message(reason)
        }
    }

    func performAssistantConfig(
        _ payload: AssistantConfigPayload,
        entry: ExecutionEntry,
        sentence: String,
        source: AuditSource = .mac,
        speechStore: LocalSpeechSettings.CredentialStore = .keychain
    ) async throws -> (spoken: String, auditAction: String, denied: Bool) {
        let encoded = try payload.encodedText()
        let step = ToolCall(.assistantConfig, text: encoded, scope: payload.action.rawValue)
        let decision = ExecutionPolicy.evaluate(
            [step],
            entry: entry,
            bindings: bindings,
            discoveredBindings: discoveredHomeBindings + (catalog?.devices.flatMap(\.controls) ?? []),
            rooms: rooms,
            desktopEnabled: desktopEnabled,
            confirmationMode: confirmationMode,
            restrictToBoundTargets: restrictToBoundTargets,
            memberRole: activeMemberRole,
            catalog: catalog,
            roomAliases: roomAliases
        )
        let actorName = memberName.isEmpty ? "默认成员" : memberName
        let route = lastTurnRoute
        let auditOutbound = resolvedAuditOutbound(route: route, usedHomeAssistant: false)

        switch decision {
        case .deny(let message):
            await auditLogStore.record(AuditLogEntry(
                memberName: actorName,
                source: source,
                route: route,
                outbound: auditOutbound,
                summary: "权限拦截 · \(AssistantConfigSummary.redactSensitive(sentence)) → \(message)",
                actionsExecuted: ["assistant_config 拦截"],
                verified: false
            ))
            return (message, "assistant_config 拦截", true)

        case .requireConfirmation(_, let prompt, _):
            return (prompt, "assistant_config 待确认", true)

        case .allow:
            let defaults = defaultsStore
            let (spoken, auditAction): (String, String) = try await {
                switch payload.action {
                case .getSummary:
                    let summary = await buildConfigSummary().formattedSummary()
                    return (summary, "get_summary")

                case .setPersona:
                    var next = persona
                    var changes = [String]()
                    if let title = payload.userTitle, !title.isEmpty {
                        next.userTitle = title
                        changes.append("称呼改为「\(title)」")
                    }
                    if let name = payload.assistantName, !name.isEmpty {
                        next.assistantName = name
                        changes.append("助手名字改为「\(name)」")
                    }
                    if let style = AssistantConfigPayload.parsePersonaStyle(payload.style) {
                        next.style = style
                        changes.append("口吻改为「\(style.label)」")
                    }
                    if let trait = payload.customTrait, !trait.isEmpty {
                        next.customTrait = trait
                        changes.append("补充性格「\(trait)」")
                    }
                    guard !changes.isEmpty else {
                        throw Problem.message("没听清要怎么调整称呼、名字或风格，麻烦再说一遍。")
                    }
                    updatePersona(next, defaults: defaults)
                    let detail = changes.joined(separator: "，")
                    return ("已把\(detail)，现在生效。", "set_persona: \(detail)")

                case .manageMember:
                    let parsedRole = AssistantConfigPayload.parseFamilyRole(payload.role) ?? .member
                    let targetName = payload.memberName ?? activeMember?.name ?? (memberName.isEmpty ? "家庭成员" : memberName)
                    let deviceID: String? = payload.bindCurrentDevice == true
                        ? (Host.current().localizedName ?? "当前设备")
                        : nil
                    let saved: FamilyMember
                    if var existing = await familyMemberStore.find(name: targetName) {
                        if payload.role != nil { existing.role = parsedRole }
                        if let deviceID { existing.deviceIdentifier = deviceID }
                        saved = try await familyMemberStore.upsert(existing)
                    } else {
                        saved = try await familyMemberStore.add(
                            name: targetName,
                            role: parsedRole,
                            deviceIdentifier: deviceID
                        )
                    }
                    if payload.bindCurrentDevice == true {
                        setActiveMember(saved)
                    }
                    configRevision &+= 1
                    let bindNote = payload.bindCurrentDevice == true ? "，并已设为当前设备成员" : ""
                    let detail = "成员「\(saved.name)」(\(saved.role.label))\(bindNote)"
                    return ("好的，已经记下\(detail)。", "manage_member: \(detail)")

                case .bindRoomAlias:
                    guard let rawRoom = payload.room else {
                        throw Problem.message("请告诉我要归属到哪个房间。")
                    }
                    let roomKey = RoomAliasStore.canonicalRoomKey(rawRoom)
                    guard !roomKey.isEmpty else {
                        throw Problem.message("没听清房间名称，麻烦再说一遍。")
                    }
                    var requestedNames = [String]()
                    if let single = payload.deviceName, !single.isEmpty { requestedNames.append(single) }
                    if let multi = payload.deviceNames { requestedNames.append(contentsOf: multi) }
                    guard !requestedNames.isEmpty else {
                        throw Problem.message("请告诉我要把哪台设备算作「\(roomKey)」的灯。")
                    }
                    let pool = effectiveHomeBindings
                    var verifiedNames = [String]()
                    var verifiedBindings = [HomeBinding]()
                    for name in requestedNames {
                        guard let resolved = ExecutionPolicy.resolveBinding(name, in: pool, rooms: rooms),
                              !resolved.isScene else {
                            throw Problem.message("家里还没找到「\(name)」这台已绑定设备，暂时无法归类。")
                        }
                        if !verifiedNames.contains(resolved.name) {
                            verifiedNames.append(resolved.name)
                            verifiedBindings.append(resolved)
                        }
                    }
                    let updated: [String: [String]]
                    let actionVerb: String
                    if payload.aliasMode?.lowercased() == "remove" {
                        updated = RoomAliasStore.remove(room: roomKey, deviceNames: verifiedNames, in: defaults)
                        actionVerb = "移出"
                    } else {
                        updated = RoomAliasStore.add(room: roomKey, deviceNames: verifiedNames, in: defaults)
                        actionVerb = "归到"
                        if roomKey == "卧室", (rooms[.bedroom] ?? "").isEmpty, let first = verifiedBindings.first {
                            rooms[.bedroom] = first.entity
                            defaults.set(first.entity, forKey: RoomLighting.bedroom.preference)
                        } else if roomKey == "衣帽间", (rooms[.dressing] ?? "").isEmpty, let first = verifiedBindings.first {
                            rooms[.dressing] = first.entity
                            defaults.set(first.entity, forKey: RoomLighting.dressing.preference)
                        }
                    }
                    roomAliases = updated
                    configRevision &+= 1
                    let joined = verifiedNames.joined(separator: "、")
                    return ("好的，已经把「\(joined)」\(actionVerb)\(roomKey)灯里了。", "bind_room_alias: \(joined) -> \(roomKey)")

                case .setPolicy:
                    let requestedPolicy = payload.dataPolicy.flatMap(AssistantConfigPayload.parseDataPolicy)
                    if payload.dataPolicy != nil && requestedPolicy == nil {
                        throw Problem.message("运行模式支持仅本地、混合或实时语音模式，请再说一遍。")
                    }
                    let requestedConfirm = payload.confirmationMode.flatMap(AssistantConfigPayload.parseConfirmationMode)
                    if payload.confirmationMode != nil && requestedConfirm == nil {
                        throw Problem.message("确认模式支持直接执行、仅高风险确认或严格确认，请再说一遍。")
                    }
                    let relaxing = AssistantConfigPayload.isPolicyRelaxation(
                        currentPolicy: dataPolicy,
                        requestedPolicy: requestedPolicy,
                        currentAllowLAN: allowLAN,
                        requestedAllowLAN: payload.allowLAN,
                        currentAllowRemoteInLocal: isRemoteAllowedInLocal,
                        requestedAllowRemoteInLocal: payload.allowRemoteInLocal,
                        currentConfirm: confirmationMode,
                        requestedConfirm: requestedConfirm
                    )
                    if relaxing && !AssistantConfigPayload.hasExplicitRelaxationIntent(sentence) {
                        await auditLogStore.record(AuditLogEntry(
                            memberName: actorName,
                            source: source,
                            route: route,
                            outbound: auditOutbound,
                            summary: "策略放宽意图不明确拦截 · \(AssistantConfigSummary.redactSensitive(sentence))",
                            actionsExecuted: ["assistant_config 策略放宽拦截"],
                            verified: false
                        ))
                        throw Problem.message("放宽出网或安全确认策略需要明确说明切换指令，这次我先保持原设置。")
                    }

                    var changes = [String]()
                    if let allowRemote = payload.allowRemoteInLocal {
                        if allowRemote {
                            var autoFilledTailscale = false
                            if remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               let detectedTS = tailscaleAddressProvider().first,
                               Pairing.isValidRemoteHost(detectedTS) {
                                defaults.set(detectedTS, forKey: "jarvis.remoteHost")
                                autoFilledTailscale = true
                            }
                            setAllowRemoteInLocal(true, defaults: defaults)
                            if autoFilledTailscale {
                                changes.append("允许 Tailscale 远程连回家（已自动填入本机 Tailscale 地址，仍零云端大模型出网；请手机重新扫码生效）")
                            } else if !remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                changes.append("允许 Tailscale 远程连回家（仍零云端大模型出网；请手机重新扫码生效）")
                            } else {
                                changes.append("允许仅本地模式下的远程连回家（未检测到本机 Tailscale 地址，请在 Mac 连接面板手动填入后重扫码）")
                            }
                        } else {
                            setAllowRemoteInLocal(false, defaults: defaults)
                            changes.append("关闭仅本地模式下的远程连回家（仅监听局域网）")
                        }
                    }
                    if requestedPolicy != nil || payload.allowLAN != nil {
                        let nextPolicy = requestedPolicy ?? dataPolicy
                        let nextAllowLAN = payload.allowLAN ?? allowLAN
                        try switchDataPolicy(
                            nextPolicy,
                            allowLAN: nextAllowLAN,
                            defaults: defaults,
                            speechStore: speechStore
                        )
                        if let requestedPolicy {
                            let label: String = switch requestedPolicy {
                            case .local: "仅本地模式"
                            case .hybrid: "混合模式"
                            case .realtime: "实时语音模式"
                            }
                            changes.append("运行模式切到「\(label)」")
                        }
                        if let allowLAN = payload.allowLAN {
                            changes.append(allowLAN ? "允许局域网服务" : "关闭局域网服务")
                        }
                    }
                    if let mode = requestedConfirm {
                        confirmationMode = mode
                        ExecutionPolicy.saveConfirmationMode(mode, in: defaults)
                        configRevision &+= 1
                        changes.append("确认模式改为「\(mode.label)」")
                    }
                    if payload.wakeWordEnabled != nil || !(payload.wakeWords?.isEmpty ?? true) {
                        var nextWake = wakeWordConfig
                        if let enabled = payload.wakeWordEnabled {
                            nextWake.enabled = enabled
                            changes.append(enabled ? "开启离线唤醒词" : "关闭离线唤醒词")
                        }
                        if let words = payload.wakeWords, !words.isEmpty {
                            nextWake = WakeWordConfig(
                                enabled: nextWake.enabled,
                                wakeWords: words,
                                vadEnergyThreshold: nextWake.vadEnergyThreshold,
                                silenceTailMs: nextWake.silenceTailMs,
                                minSpeechMs: nextWake.minSpeechMs,
                                maxSpeechMs: nextWake.maxSpeechMs,
                                commandTimeoutSeconds: nextWake.commandTimeoutSeconds,
                                playbackCooldownMs: nextWake.playbackCooldownMs
                            )
                            changes.append("唤醒词设为「\(words.joined(separator: "、"))」")
                        }
                        updateWakeWordConfig(nextWake, defaults: defaults)
                    }
                    guard !changes.isEmpty else {
                        throw Problem.message("没听清要调整哪项运行、安全或唤醒策略，麻烦再说一遍。")
                    }
                    let detail = changes.joined(separator: "，")
                    let tag = relaxing ? "set_policy(relaxed)" : "set_policy"
                    return ("好的，已将\(detail)，现在生效。", "\(tag): \(detail)")

                case .setVoice:
                    var changes = [String]()
                    if let rawPreset = payload.voicePreset {
                        if let preset = AssistantConfigPayload.parseVoicePreset(rawPreset) {
                            if preset.usesAppleSystem {
                                LocalSpeechSettings.setTTSMode(.appleSystem, in: defaults)
                                restoreLocalSpeech(defaults: defaults, speechStore: speechStore, policy: dataPolicy, allowLAN: allowLAN)
                                changes.append("语音播报切换为系统语音")
                            } else {
                                _ = try LocalSpeechSettings.saveTTS(
                                    mode: .externalOpenAICompatible,
                                    address: preset.address,
                                    model: preset.model,
                                    voice: preset.voice,
                                    speed: preset.speed,
                                    responseFormat: preset.responseFormat,
                                    enteredKey: "",
                                    in: defaults,
                                    store: speechStore,
                                    policy: dataPolicy,
                                    allowLAN: allowLAN
                                )
                                restoreLocalSpeech(defaults: defaults, speechStore: speechStore, policy: dataPolicy, allowLAN: allowLAN)
                                let shortName = preset.voice == "zf_xiaoxiao" ? "晓晓女声"
                                    : preset.voice == "zm_yunxi" ? "云希男声" : preset.voice
                                changes.append("播报音色切换为「\(shortName)」")
                            }
                        } else if let rtVoice = AssistantConfigPayload.parseRealtimeVoice(rawPreset) {
                            realtimeVoice = rtVoice
                            defaults.set(rtVoice.rawValue, forKey: BrainSettings.realtimeVoicePreference)
                            if realtimeEnabled {
                                realtimeHub.voice = rtVoice
                                realtimeHub.refreshSessionConfig()
                            }
                            changes.append("实时语音音色切换为「\(rtVoice.rawValue)」")
                        } else {
                            throw Problem.message("暂不支持这个音色预设，可以说「换成晓晓女声」「换成云希男声」或「换成系统语音」。")
                        }
                    }
                    if let ttsEnabled = payload.ttsEnabled {
                        defaults.set(ttsEnabled, forKey: "jarvis.tts")
                        changes.append(ttsEnabled ? "开启本机朗读" : "关闭本机朗读")
                    }
                    guard !changes.isEmpty else {
                        throw Problem.message("请告诉我要切换哪种音色或是否开启朗读。")
                    }
                    configRevision &+= 1
                    let detail = changes.joined(separator: "，")
                    return ("好的，已将\(detail)，现在生效。", "set_voice: \(detail)")

                case .saveRoutine:
                    guard let rawName = payload.routineName, !rawName.isEmpty else {
                        throw Problem.message("请告诉我要保存的情景名称。")
                    }
                    let sceneActions = resolveRoutineActions(
                        structured: payload.routineActions,
                        description: payload.description,
                        bindings: effectiveHomeBindings
                    )
                    guard !sceneActions.isEmpty else {
                        throw Problem.message("没能识别「\(rawName)」情景对应的设备或媒体动作，请说清楚具体要开关哪些灯。")
                    }
                    let existing = await familySceneStore.find(matching: rawName)
                    let triggers = payload.triggers ?? existing?.triggers ?? [rawName]
                    let scene = FamilyScene(
                        id: existing?.id ?? UUID().uuidString,
                        name: existing?.name ?? rawName,
                        triggers: triggers,
                        actions: sceneActions,
                        isPresetSkeleton: false
                    )
                    let saved = try await familySceneStore.upsert(scene)
                    configRevision &+= 1
                    let summary = "情景「\(saved.name)」(\(saved.actions.count)步)"
                    return ("好的，已经把「\(saved.name)」情景更新为 \(saved.actions.count) 个动作。", "save_routine: \(summary)")

                case .manageCamera:
                    guard let rawCam = payload.cameraName, !rawCam.isEmpty,
                          let privacy = payload.privacyZone else {
                        throw Problem.message("请告诉我要设置哪台摄像头的隐私区状态。")
                    }
                    guard let matched = CameraSettings.findBinding(rawCam, in: cameraBindings),
                          let idx = cameraBindings.firstIndex(where: { $0.id == matched.id }) else {
                        throw Problem.message("还没有配置「\(rawCam)」这台摄像头。")
                    }
                    var updated = cameraBindings
                    updated[idx].privacyZone = privacy
                    updateCameraBindings(updated, defaults: defaults)
                    let stateText = privacy ? "设为隐私区" : "取消隐私区"
                    return ("好的，已经把「\(matched.alias)」\(stateText)。", "manage_camera: \(matched.alias) privacyZone=\(privacy)")

                case .setAnnouncementSpeaker:
                    guard let rawSpeaker = payload.speakerName, !rawSpeaker.isEmpty else {
                        throw Problem.message("请告诉我要把哪台音箱设为默认播报音箱。")
                    }
                    let resolution = ExecutionPolicy.resolveAnnouncementSpeakers(
                        targetQuery: rawSpeaker,
                        in: effectiveHomeBindings,
                        defaultEntityID: defaultAnnouncementSpeakerEntityID
                    )
                    if let err = resolution.error {
                        throw Problem.message(err)
                    }
                    guard resolution.targets.count == 1, let chosen = resolution.targets.first else {
                        throw Problem.message("请指定一台具体的音箱作为默认播报音箱。")
                    }
                    updateDefaultAnnouncementSpeaker(chosen.entity, defaults: defaults)
                    return ("好的，已将「\(chosen.name)」设为默认播报音箱。", "set_announcement_speaker: \(chosen.name)")

                case .setImageConfig:
                    var updated = imageGenerationSettings
                    var changes = [String]()
                    if let rawModel = payload.imageModel?.trimmingCharacters(in: .whitespacesAndNewlines), !rawModel.isEmpty {
                        if ImageGenerationSettings.isRetiredCloudModel(rawModel) {
                            throw Problem.message("生图模型「\(rawModel)」已下线，请改用 gpt-image-2.6-flare、gpt-image-2.6-sunburst 或 gpt-image-2。")
                        }
                        let resolvedModel = ImageGenerationSettings.resolveCloudModelAlias(rawModel)
                        guard resolvedModel.count <= 64,
                              !resolvedModel.contains(where: \.isWhitespace) else {
                            throw Problem.message("生图模型名称格式无效，支持 gpt-image-2.6-flare、gpt-image-2.6-sunburst、gpt-image-2 等模型。")
                        }
                        updated.cloudModel = resolvedModel
                        changes.append("生图模型改为「\(resolvedModel)」")
                    }
                    if let rawQuality = payload.imageQuality?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuality.isEmpty {
                        guard let resolvedQuality = ImageGenerationSettings.parseQuality(rawQuality) else {
                            throw Problem.message("生图画质仅支持 low、medium、high 或 auto。")
                        }
                        updated.defaultQuality = resolvedQuality
                        changes.append("默认画质改为 \(resolvedQuality)")
                    }
                    if let rawSize = payload.imageSize?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawSize.isEmpty {
                        guard ImageGenerationSettings.supportedSizes.contains(rawSize) else {
                            throw Problem.message("生图尺寸仅支持 1024x1024、1536x1024、1024x1536 或 auto。")
                        }
                        updated.defaultSize = rawSize
                        changes.append("默认尺寸改为 \(rawSize)")
                    }
                    guard !changes.isEmpty else {
                        throw Problem.message("请告诉我要修改哪个生图模型、画质档位或默认尺寸。")
                    }
                    updateImageGenerationSettings(updated, defaults: defaults)
                    let desc = changes.joined(separator: "，")
                    return ("好的，已将\(desc)，下次生图即刻生效。", "set_image_config: \(desc)")

                case .setCanvasMode:
                    guard let mode = MacCanvasDisplayMode.parse(payload.canvasMode) else {
                        throw Problem.message("Mac 画板支持「卡片画板」或「全局透明叠加」两种模式，请再说一遍。")
                    }
                    updateCanvasDefaultMode(mode, defaults: defaults)
                    return (
                        "好的，已将 Mac 画板默认模式切换为「\(mode.label)」，以后打开画板将自动使用该模式。",
                        "set_canvas_mode: \(mode.rawValue)"
                    )
                }
            }()

            await auditLogStore.record(AuditLogEntry(
                memberName: actorName,
                source: source,
                route: route,
                outbound: auditOutbound,
                summary: "\(AssistantConfigSummary.redactSensitive(sentence)) → \(AssistantConfigSummary.redactSensitive(spoken))",
                actionsExecuted: [auditAction],
                verified: true
            ))
            return (spoken, auditAction, false)
        }
    }

    /// Unified conversational settings entry for the Settings top command bar.
    /// Runs offline deterministic parsing first, then falls back to the active LLM restricted strictly to `assistant_config`.
    func applyConversationalConfig(
        _ rawText: String,
        source: AuditSource = .mac,
        speechStore: LocalSpeechSettings.CredentialStore? = nil
    ) async -> (ok: Bool, reply: String) {
        let resolvedSpeechStore = speechStore ?? self.speechCredentialStore
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return (false, "告诉我你想查看或修改哪项设置吧。")
        }
        guard text.count <= 200 else {
            return (false, "指令有点长，可以拆成一句简短的设置要求。")
        }

        if let directPayload = ConversationalConfigParser.parse(text) {
            lastTurnRoute = .fastPath
            do {
                let result = try await performAssistantConfig(
                    directPayload,
                    entry: .compatible,
                    sentence: text,
                    source: source,
                    speechStore: resolvedSpeechStore
                )
                return (!result.denied, result.spoken)
            } catch {
                return (false, error.localizedDescription)
            }
        }

        if let compatibleBrain {
            lastTurnRoute = .localLLM
            do {
                let plan = try await compatibleBrain.plan(
                    text,
                    context: [],
                    state: "用户正在设置页管理助手配置，仅使用 assistant_config 工具或用中文回答配置问题。",
                    mediaOnly: false,
                    fixtures: nil,
                    persona: persona,
                    memoryContext: ""
                )
                if plan.steps.count == 1, let only = plan.steps.first, only.action == .assistantConfig {
                    let payload = try AssistantConfigPayload.decode(from: only.text)
                    let result = try await performAssistantConfig(
                        payload,
                        entry: .compatible,
                        sentence: text,
                        source: source,
                        speechStore: resolvedSpeechStore
                    )
                    return (!result.denied, result.spoken)
                }
                if plan.steps.isEmpty {
                    return (true, AssistantConfigSummary.redactSensitive(plan.reply))
                }
                return (false, "这里仅用于调整设置，控制设备请回到主对话窗口。")
            } catch {
                return (false, error.localizedDescription)
            }
        }

        if let brain {
            lastTurnRoute = .cloud
            do {
                let plan = try await brain.plan(
                    text,
                    context: [],
                    state: "用户正在设置页管理助手配置，仅使用 assistantConfig 工具或用中文回答配置问题。",
                    mediaOnly: false,
                    fixtures: nil,
                    persona: persona,
                    memoryContext: ""
                )
                if plan.steps.count == 1, let only = plan.steps.first, only.action == .assistantConfig {
                    let payload = try AssistantConfigPayload.decode(from: only.text)
                    let result = try await performAssistantConfig(
                        payload,
                        entry: .standard,
                        sentence: text,
                        source: source,
                        speechStore: resolvedSpeechStore
                    )
                    return (!result.denied, result.spoken)
                }
                if plan.steps.isEmpty {
                    return (true, AssistantConfigSummary.redactSensitive(plan.reply))
                }
                return (false, "这里仅用于调整设置，控制设备请回到主对话窗口。")
            } catch {
                return (false, error.localizedDescription)
            }
        }

        return (false, "还没明白这项设置，试试「查看当前配置」「切到仅本地」「换成温柔管家」或「关闭唤醒词」。")
    }

    static func addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var hosts = [String]()
        var node = head
        while let current = node {
            let info = current.pointee
            node = info.ifa_next
            guard String(cString: info.ifa_name).hasPrefix("en"), let address = info.ifa_addr,
                  address.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: 64)
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, 64, nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let host = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if Pairing.isLAN(host) {
                hosts.append(host)
            }
        }
        return hosts
    }

    /// Auto-detects Tailscale CGNAT IPv4 addresses (100.64.0.0/10) on local utun interfaces.
    static func tailscaleAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var hosts = [String]()
        var node = head
        while let current = node {
            let info = current.pointee
            node = info.ifa_next
            guard let address = info.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: 64)
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, 64, nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if Pairing.isTailscaleIPv4(host), !hosts.contains(host) {
                hosts.append(host)
            }
        }
        return hosts
    }
}
