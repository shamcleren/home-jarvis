import Foundation
import Security
import JarvisCore

/// Preferences and per-endpoint Keychain storage for local / OpenAI-compatible ASR & TTS services.
/// Keeps Apple on-device Mandarin ASR and Apple system TTS as selectable fallback modes.
enum LocalSpeechSettings {
    enum ASRMode: String, CaseIterable, Codable, Sendable {
        case appleOnDevice = "apple_on_device"
        case externalOpenAICompatible = "external_openai_compatible"

        var label: String {
            switch self {
            case .appleOnDevice: "Apple 设备端普通话"
            case .externalOpenAICompatible: "外部 OpenAI 兼容 ASR"
            }
        }
    }

    enum TTSMode: String, CaseIterable, Codable, Sendable {
        case appleSystem = "apple_system"
        case externalOpenAICompatible = "external_openai_compatible"

        var label: String {
            switch self {
            case .appleSystem: "Apple 系统播报"
            case .externalOpenAICompatible: "外部 OpenAI 兼容 TTS"
            }
        }
    }

    // MARK: - Defaults & Preference Keys

    static let defaultASRAddress = "http://127.0.0.1:8080/v1"
    static let defaultASRModel = "whisper-1"
    static let defaultASRLanguage = "zh"

    static let defaultTTSAddress = "http://127.0.0.1:8880/v1"
    static let defaultTTSModel = "kokoro"
    static let defaultTTSVoice = "zf_xiaobei"
    static let defaultTTSSpeed: Double = 1.0
    static let defaultTTSFormat: OpenAICompatibleTTS.ResponseFormat = .pcm

    static let asrModePreference = "jarvis.localSpeech.asr.mode"
    static let asrAddressPreference = "jarvis.localSpeech.asr.address"
    static let asrModelPreference = "jarvis.localSpeech.asr.model"
    static let asrHasKeyPreference = "jarvis.localSpeech.asr.hasKey"

    static let ttsModePreference = "jarvis.localSpeech.tts.mode"
    static let ttsAddressPreference = "jarvis.localSpeech.tts.address"
    static let ttsModelPreference = "jarvis.localSpeech.tts.model"
    static let ttsVoicePreference = "jarvis.localSpeech.tts.voice"
    static let ttsSpeedPreference = "jarvis.localSpeech.tts.speed"
    static let ttsFormatPreference = "jarvis.localSpeech.tts.format"
    static let ttsHasKeyPreference = "jarvis.localSpeech.tts.hasKey"

    // MARK: - Saved Snapshots

    struct SavedASR: Equatable, Sendable {
        let mode: ASRMode
        let address: String
        let model: String
        let hasKey: Bool

        var enabled: Bool { mode == .externalOpenAICompatible }
    }

    struct SavedTTS: Equatable, Sendable {
        let mode: TTSMode
        let address: String
        let model: String
        let voice: String
        let speed: Double
        let responseFormat: OpenAICompatibleTTS.ResponseFormat
        let hasKey: Bool

        var enabled: Bool { mode == .externalOpenAICompatible }
    }

    // MARK: - UI Drafts

    struct ASRDraft: Equatable, Sendable {
        var mode: ASRMode
        var address: String
        var model: String
        var key: String = ""
        var clearSavedKey: Bool = false

        init(from saved: SavedASR) {
            self.mode = saved.mode
            self.address = saved.address
            self.model = saved.model
        }

        init(
            mode: ASRMode = .externalOpenAICompatible,
            address: String = LocalSpeechSettings.defaultASRAddress,
            model: String = LocalSpeechSettings.defaultASRModel,
            key: String = "",
            clearSavedKey: Bool = false
        ) {
            self.mode = mode
            self.address = address
            self.model = model
            self.key = key
            self.clearSavedKey = clearSavedKey
        }

        mutating func updateAddress(_ next: String) {
            guard next != address else { return }
            address = next
            key = ""
            clearSavedKey = false
        }

        mutating func updateKey(_ next: String) {
            key = next
            if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clearSavedKey = false
            }
        }

        mutating func markClearSavedKey() {
            key = ""
            clearSavedKey = true
        }

        mutating func undoClearSavedKey() {
            clearSavedKey = false
        }
    }

    struct TTSDraft: Equatable, Sendable {
        var mode: TTSMode
        var address: String
        var model: String
        var voice: String
        var speed: Double
        var responseFormat: OpenAICompatibleTTS.ResponseFormat
        var key: String = ""
        var clearSavedKey: Bool = false

        init(from saved: SavedTTS) {
            self.mode = saved.mode
            self.address = saved.address
            self.model = saved.model
            self.voice = saved.voice
            self.speed = saved.speed
            self.responseFormat = saved.responseFormat
        }

        init(
            mode: TTSMode = .externalOpenAICompatible,
            address: String = LocalSpeechSettings.defaultTTSAddress,
            model: String = LocalSpeechSettings.defaultTTSModel,
            voice: String = LocalSpeechSettings.defaultTTSVoice,
            speed: Double = LocalSpeechSettings.defaultTTSSpeed,
            responseFormat: OpenAICompatibleTTS.ResponseFormat = LocalSpeechSettings.defaultTTSFormat,
            key: String = "",
            clearSavedKey: Bool = false
        ) {
            self.mode = mode
            self.address = address
            self.model = model
            self.voice = voice
            self.speed = speed
            self.responseFormat = responseFormat
            self.key = key
            self.clearSavedKey = clearSavedKey
        }

        mutating func updateAddress(_ next: String) {
            guard next != address else { return }
            address = next
            key = ""
            clearSavedKey = false
        }

        mutating func updateKey(_ next: String) {
            key = next
            if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clearSavedKey = false
            }
        }

        mutating func markClearSavedKey() {
            key = ""
            clearSavedKey = true
        }

        mutating func undoClearSavedKey() {
            clearSavedKey = false
        }

        mutating func applyPreset(_ preset: LocalTTSPreset) {
            if preset.usesAppleSystem {
                mode = .appleSystem
                return
            }
            mode = .externalOpenAICompatible
            updateAddress(preset.address)
            model = preset.model
            voice = preset.voice
            responseFormat = preset.responseFormat
            speed = preset.speed
        }
    }

    // MARK: - Prepared Payloads

    struct PreparedASR: Sendable {
        let provider: OpenAICompatibleASR
        let keychainService: String
        let keyToPersist: String?
        let shouldDeleteKey: Bool
        let hasKey: Bool
    }

    struct PreparedTTS: Sendable {
        let provider: OpenAICompatibleTTS
        let keychainService: String
        let keyToPersist: String?
        let shouldDeleteKey: Bool
        let hasKey: Bool
    }

    // MARK: - Injectable Credential Store

    struct CredentialStore: Sendable {
        let load: @Sendable (String) throws -> String?
        let save: @Sendable (String, String) throws -> Void
        let delete: @Sendable (String) throws -> Void

        static let keychain = CredentialStore(
            load: { service in
                var query = LocalSpeechSettings.query(service)
                query[kSecReturnData as String] = true
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess else {
                    throw Problem.message("语音服务钥匙串读取失败（\(status)）")
                }
                guard let data = item as? Data,
                      let key = String(data: data, encoding: .utf8),
                      !key.isEmpty else {
                    return nil
                }
                return key
            },
            save: { key, service in
                let base = LocalSpeechSettings.query(service)
                let attrs = [kSecValueData as String: Data(key.utf8)]
                var code = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
                if code == errSecItemNotFound {
                    var new = base
                    new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    new[kSecValueData as String] = Data(key.utf8)
                    code = SecItemAdd(new as CFDictionary, nil)
                }
                guard code == errSecSuccess else {
                    throw Problem.message("语音服务钥匙串写入失败（\(code)）")
                }
            },
            delete: { service in
                let code = SecItemDelete(LocalSpeechSettings.query(service) as CFDictionary)
                guard code == errSecSuccess || code == errSecItemNotFound else {
                    throw Problem.message("语音服务钥匙串删除失败（\(code)）")
                }
            }
        )
    }

    static func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: "HomeJarvis",
         kSecAttrService as String: service]
    }

    static func asrKeychainService(for endpoint: SpeechServiceEndpoint) -> String {
        endpoint.keychainService(role: "asr")
    }

    static func ttsKeychainService(for endpoint: SpeechServiceEndpoint) -> String {
        endpoint.keychainService(role: "tts")
    }

    // MARK: - ASR Preferences & Credential Lifecycle

    static func asrMode(in defaults: UserDefaults) -> ASRMode {
        guard let raw = defaults.string(forKey: asrModePreference),
              let mode = ASRMode(rawValue: raw) else {
            return .appleOnDevice
        }
        return mode
    }

    static func setASRMode(_ mode: ASRMode, in defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: asrModePreference)
    }

    static func savedASR(in defaults: UserDefaults) -> SavedASR {
        let rawAddress = defaults.string(forKey: asrAddressPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawModel = defaults.string(forKey: asrModelPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SavedASR(
            mode: asrMode(in: defaults),
            address: rawAddress.isEmpty ? defaultASRAddress : rawAddress,
            model: rawModel.isEmpty ? defaultASRModel : rawModel,
            hasKey: defaults.bool(forKey: asrHasKeyPreference)
        )
    }

    static func hasSavedASRKey(for address: String, in defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: asrHasKeyPreference),
              let storedAddress = defaults.string(forKey: asrAddressPreference),
              let stored = try? SpeechServiceEndpoint(storedAddress),
              let current = try? SpeechServiceEndpoint(address) else {
            return false
        }
        return stored == current
    }

    static func savedDataPolicy(in defaults: UserDefaults) -> DataPolicy? {
        defaults.string(forKey: DataPolicy.preferenceKey).flatMap(DataPolicy.init(rawValue:))
    }

    static func allowLAN(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: DataPolicy.allowLANPreferenceKey)
    }

    static func prepareASR(
        address: String,
        model: String,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> PreparedASR {
        let endpoint = try SpeechServiceEndpoint(address)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        let service = asrKeychainService(for: endpoint)
        let trimmedKey = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedKey.isEmpty {
            let provider = try OpenAICompatibleASR(
                endpoint: endpoint,
                model: model,
                key: trimmedKey,
                language: defaultASRLanguage,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return PreparedASR(
                provider: provider,
                keychainService: service,
                keyToPersist: trimmedKey,
                shouldDeleteKey: false,
                hasKey: true
            )
        }

        let reuseEndpointKey = hasSavedASRKey(for: endpoint.baseURL.absoluteString, in: defaults)
        if reuseEndpointKey && !clearSavedKey {
            guard let stored = try store.load(service), !stored.isEmpty else {
                throw Problem.message("此 ASR 地址已保存的 API Key 不存在，请重新输入或清除密钥后改用无密钥模式")
            }
            let provider = try OpenAICompatibleASR(
                endpoint: endpoint,
                model: model,
                key: stored,
                language: defaultASRLanguage,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return PreparedASR(
                provider: provider,
                keychainService: service,
                keyToPersist: nil,
                shouldDeleteKey: false,
                hasKey: true
            )
        }

        // Keyless path: never touches Keychain or reuses another endpoint's key.
        let provider = try OpenAICompatibleASR(
            endpoint: endpoint,
            model: model,
            key: "",
            language: defaultASRLanguage,
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
        return PreparedASR(
            provider: provider,
            keychainService: service,
            keyToPersist: nil,
            shouldDeleteKey: reuseEndpointKey && clearSavedKey,
            hasKey: false
        )
    }

    @discardableResult
    static func saveASR(
        mode: ASRMode = .externalOpenAICompatible,
        address: String,
        model: String,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> OpenAICompatibleASR {
        let prepared = try prepareASR(
            address: address,
            model: model,
            enteredKey: enteredKey,
            clearSavedKey: clearSavedKey,
            in: defaults,
            store: store,
            policy: policy,
            allowLAN: allowLAN,
            transport: transport
        )
        if let key = prepared.keyToPersist {
            try store.save(key, prepared.keychainService)
        } else if prepared.shouldDeleteKey {
            try store.delete(prepared.keychainService)
        }
        defaults.set(mode.rawValue, forKey: asrModePreference)
        defaults.set(prepared.provider.endpoint.baseURL.absoluteString, forKey: asrAddressPreference)
        defaults.set(prepared.provider.model, forKey: asrModelPreference)
        defaults.set(prepared.hasKey, forKey: asrHasKeyPreference)
        return prepared.provider
    }

    /// Returns `nil` when Apple on-device ASR is selected. Throws if external ASR is selected with invalid/missing configuration.
    static func restoreASR(
        from defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> OpenAICompatibleASR? {
        guard asrMode(in: defaults) == .externalOpenAICompatible else {
            return nil
        }
        guard let rawAddress = defaults.string(forKey: asrAddressPreference),
              !rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("外部语音识别地址缺失，请在语音设置中重新配置")
        }
        let endpoint = try SpeechServiceEndpoint(rawAddress)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        guard let model = defaults.string(forKey: asrModelPreference),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("外部语音识别模型名缺失，请在语音设置中重新配置")
        }
        let key: String
        if defaults.bool(forKey: asrHasKeyPreference) {
            let service = asrKeychainService(for: endpoint)
            guard let stored = try store.load(service), !stored.isEmpty else {
                throw Problem.message("外部语音识别已保存的 API Key 不可用，请在语音设置中重新配置")
            }
            key = stored
        } else {
            key = ""
        }
        return try OpenAICompatibleASR(
            endpoint: endpoint,
            model: model,
            key: key,
            language: defaultASRLanguage,
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
    }

    // MARK: - TTS Preferences & Credential Lifecycle

    static func ttsMode(in defaults: UserDefaults) -> TTSMode {
        guard let raw = defaults.string(forKey: ttsModePreference),
              let mode = TTSMode(rawValue: raw) else {
            return .appleSystem
        }
        return mode
    }

    static func setTTSMode(_ mode: TTSMode, in defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: ttsModePreference)
    }

    static func savedTTS(in defaults: UserDefaults) -> SavedTTS {
        let rawAddress = defaults.string(forKey: ttsAddressPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawModel = defaults.string(forKey: ttsModelPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawVoice = defaults.string(forKey: ttsVoicePreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedSpeed = defaults.object(forKey: ttsSpeedPreference) as? Double ?? defaultTTSSpeed
        let clampedSpeed = storedSpeed.isFinite ? min(2.0, max(0.5, storedSpeed)) : defaultTTSSpeed
        let format = defaults.string(forKey: ttsFormatPreference)
            .flatMap(OpenAICompatibleTTS.ResponseFormat.init(rawValue:)) ?? defaultTTSFormat
        return SavedTTS(
            mode: ttsMode(in: defaults),
            address: rawAddress.isEmpty ? defaultTTSAddress : rawAddress,
            model: rawModel.isEmpty ? defaultTTSModel : rawModel,
            voice: rawVoice.isEmpty ? defaultTTSVoice : rawVoice,
            speed: clampedSpeed,
            responseFormat: format,
            hasKey: defaults.bool(forKey: ttsHasKeyPreference)
        )
    }

    static func hasSavedTTSKey(for address: String, in defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: ttsHasKeyPreference),
              let storedAddress = defaults.string(forKey: ttsAddressPreference),
              let stored = try? SpeechServiceEndpoint(storedAddress),
              let current = try? SpeechServiceEndpoint(address) else {
            return false
        }
        return stored == current
    }

    static func prepareTTS(
        address: String,
        model: String,
        voice: String,
        speed: Double = defaultTTSSpeed,
        responseFormat: OpenAICompatibleTTS.ResponseFormat = defaultTTSFormat,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: OpenAICompatibleTTS.StreamTransport? = nil
    ) throws -> PreparedTTS {
        let endpoint = try SpeechServiceEndpoint(address)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        let service = ttsKeychainService(for: endpoint)
        let trimmedKey = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedKey.isEmpty {
            let provider = try OpenAICompatibleTTS(
                endpoint: endpoint,
                model: model,
                voice: voice,
                speed: speed,
                key: trimmedKey,
                responseFormat: responseFormat,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return PreparedTTS(
                provider: provider,
                keychainService: service,
                keyToPersist: trimmedKey,
                shouldDeleteKey: false,
                hasKey: true
            )
        }

        let reuseEndpointKey = hasSavedTTSKey(for: endpoint.baseURL.absoluteString, in: defaults)
        if reuseEndpointKey && !clearSavedKey {
            guard let stored = try store.load(service), !stored.isEmpty else {
                throw Problem.message("此 TTS 地址已保存的 API Key 不存在，请重新输入或清除密钥后改用无密钥模式")
            }
            let provider = try OpenAICompatibleTTS(
                endpoint: endpoint,
                model: model,
                voice: voice,
                speed: speed,
                key: stored,
                responseFormat: responseFormat,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return PreparedTTS(
                provider: provider,
                keychainService: service,
                keyToPersist: nil,
                shouldDeleteKey: false,
                hasKey: true
            )
        }

        // Keyless path: never touches Keychain or reuses another endpoint's key.
        let provider = try OpenAICompatibleTTS(
            endpoint: endpoint,
            model: model,
            voice: voice,
            speed: speed,
            key: "",
            responseFormat: responseFormat,
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
        return PreparedTTS(
            provider: provider,
            keychainService: service,
            keyToPersist: nil,
            shouldDeleteKey: reuseEndpointKey && clearSavedKey,
            hasKey: false
        )
    }

    @discardableResult
    static func saveTTS(
        mode: TTSMode = .externalOpenAICompatible,
        address: String,
        model: String,
        voice: String,
        speed: Double = defaultTTSSpeed,
        responseFormat: OpenAICompatibleTTS.ResponseFormat = defaultTTSFormat,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: OpenAICompatibleTTS.StreamTransport? = nil
    ) throws -> OpenAICompatibleTTS {
        let prepared = try prepareTTS(
            address: address,
            model: model,
            voice: voice,
            speed: speed,
            responseFormat: responseFormat,
            enteredKey: enteredKey,
            clearSavedKey: clearSavedKey,
            in: defaults,
            store: store,
            policy: policy,
            allowLAN: allowLAN,
            transport: transport
        )
        if let key = prepared.keyToPersist {
            try store.save(key, prepared.keychainService)
        } else if prepared.shouldDeleteKey {
            try store.delete(prepared.keychainService)
        }
        defaults.set(mode.rawValue, forKey: ttsModePreference)
        defaults.set(prepared.provider.endpoint.baseURL.absoluteString, forKey: ttsAddressPreference)
        defaults.set(prepared.provider.model, forKey: ttsModelPreference)
        defaults.set(prepared.provider.voice, forKey: ttsVoicePreference)
        defaults.set(prepared.provider.speed, forKey: ttsSpeedPreference)
        defaults.set(prepared.provider.responseFormat.rawValue, forKey: ttsFormatPreference)
        defaults.set(prepared.hasKey, forKey: ttsHasKeyPreference)
        return prepared.provider
    }

    /// Returns `nil` when Apple system TTS is selected. Throws if external TTS is selected with invalid/missing configuration.
    static func restoreTTS(
        from defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: OpenAICompatibleTTS.StreamTransport? = nil
    ) throws -> OpenAICompatibleTTS? {
        guard ttsMode(in: defaults) == .externalOpenAICompatible else {
            return nil
        }
        guard let rawAddress = defaults.string(forKey: ttsAddressPreference),
              !rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("外部语音合成地址缺失，请在语音设置中重新配置")
        }
        let endpoint = try SpeechServiceEndpoint(rawAddress)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        guard let model = defaults.string(forKey: ttsModelPreference),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("外部语音合成模型名缺失，请在语音设置中重新配置")
        }
        guard let voice = defaults.string(forKey: ttsVoicePreference),
              !voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("外部语音合成音色缺失，请在语音设置中重新配置")
        }
        let storedSpeed = defaults.object(forKey: ttsSpeedPreference) as? Double ?? defaultTTSSpeed
        let format = defaults.string(forKey: ttsFormatPreference)
            .flatMap(OpenAICompatibleTTS.ResponseFormat.init(rawValue:)) ?? defaultTTSFormat
        let key: String
        if defaults.bool(forKey: ttsHasKeyPreference) {
            let service = ttsKeychainService(for: endpoint)
            guard let stored = try store.load(service), !stored.isEmpty else {
                throw Problem.message("外部语音合成已保存的 API Key 不可用，请在语音设置中重新配置")
            }
            key = stored
        } else {
            key = ""
        }
        return try OpenAICompatibleTTS(
            endpoint: endpoint,
            model: model,
            voice: voice,
            speed: storedSpeed,
            key: key,
            responseFormat: format,
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
    }
}
