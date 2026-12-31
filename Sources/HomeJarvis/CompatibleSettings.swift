import Foundation
import Security
import JarvisCore

/// Preferences and per-endpoint Keychain storage for OpenAI-compatible / Ollama text services.
enum CompatibleSettings {
    static let defaultAddress = "http://127.0.0.1:11434/v1"
    static let enabledPreference = "jarvis.compatible.enabled"
    static let addressPreference = "jarvis.compatible.address"
    static let modelPreference = "jarvis.compatible.model"
    static let hasKeyPreference = "jarvis.compatible.hasKey"

    static let disclosures: [String] = [
        "仅支持文字对话与只读查询，不执行家居或桌面写操作。",
        "启用后将关闭原生实时语音（Realtime）与云端视觉窗口识别。",
        "对话文字与必要上下文会发送到你填写的兼容端点。",
        "自定义地址、代理或本机转发均不构成离线保证。"
    ]

    struct Saved: Equatable, Sendable {
        let enabled: Bool
        let address: String
        let model: String
        let hasKey: Bool
    }

    struct Draft: Equatable, Sendable {
        var address: String
        var model: String
        var key: String = ""
        var clearSavedKey: Bool = false
        var discoveredModels: [String] = []

        mutating func updateAddress(_ next: String) {
            guard next != address else { return }
            address = next
            key = ""
            clearSavedKey = false
            discoveredModels = []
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

        mutating func applyDiscoveredModels(_ names: [String]) {
            discoveredModels = names
            if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = names.first {
                model = first
            }
        }
    }

    struct Prepared: Sendable {
        let brain: CompatibleBrain
        let keyToPersist: String?
        let shouldDeleteKey: Bool
        let hasKey: Bool
    }

    struct CredentialStore: Sendable {
        let load: @Sendable (String) throws -> String?
        let save: @Sendable (String, String) throws -> Void
        let delete: @Sendable (String) throws -> Void

        static let keychain = CredentialStore(
            load: { service in
                var query = CompatibleSettings.query(service)
                query[kSecReturnData as String] = true
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess else {
                    throw Problem.message("兼容服务钥匙串读取失败（\(status)）")
                }
                guard let data = item as? Data,
                      let key = String(data: data, encoding: .utf8),
                      !key.isEmpty else {
                    return nil
                }
                return key
            },
            save: { key, service in
                let base = CompatibleSettings.query(service)
                let attrs = [kSecValueData as String: Data(key.utf8)]
                var code = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
                if code == errSecItemNotFound {
                    var new = base
                    new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    new[kSecValueData as String] = Data(key.utf8)
                    code = SecItemAdd(new as CFDictionary, nil)
                }
                guard code == errSecSuccess else {
                    throw Problem.message("兼容服务钥匙串写入失败（\(code)）")
                }
            },
            delete: { service in
                let code = SecItemDelete(CompatibleSettings.query(service) as CFDictionary)
                guard code == errSecSuccess || code == errSecItemNotFound else {
                    throw Problem.message("兼容服务钥匙串删除失败（\(code)）")
                }
            }
        )
    }

    static func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: "HomeJarvis",
         kSecAttrService as String: service]
    }

    // MARK: - Startup Restore Interface (consumed by Controller)

    static func enabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: enabledPreference)
    }

    static func savedDataPolicy(in defaults: UserDefaults) -> DataPolicy? {
        defaults.string(forKey: DataPolicy.preferenceKey).flatMap(DataPolicy.init(rawValue:))
    }

    static func allowLAN(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: DataPolicy.allowLANPreferenceKey)
    }

    static func restore(from defaults: UserDefaults) throws -> CompatibleBrain {
        try restore(from: defaults, store: .keychain)
    }

    static func restore(
        from defaults: UserDefaults,
        store: CredentialStore,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> CompatibleBrain {
        guard enabled(in: defaults) else {
            throw Problem.message("兼容服务未启用")
        }
        guard let rawAddress = defaults.string(forKey: addressPreference),
              !rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("兼容服务地址缺失，请在大脑设置中重新配置")
        }
        let endpoint = try CompatibleEndpoint(rawAddress)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        guard let model = defaults.string(forKey: modelPreference),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.message("兼容服务模型名缺失，请在大脑设置中重新配置")
        }
        let key: String
        if defaults.bool(forKey: hasKeyPreference) {
            guard let stored = try store.load(endpoint.keychainService), !stored.isEmpty else {
                throw Problem.message("兼容服务已保存的 API Key 不可用，请在大脑设置中重新配置")
            }
            key = stored
        } else {
            // Keyless path never touches Keychain or falls back to vendor/env keys.
            key = ""
        }
        return try CompatibleBrain(
            endpoint: endpoint,
            model: model,
            key: key,
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
    }

    // MARK: - Preferences & Credential Lifecycle

    static func saved(in defaults: UserDefaults) -> Saved {
        let rawAddress = defaults.string(forKey: addressPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let address = rawAddress.isEmpty ? defaultAddress : rawAddress
        let model = defaults.string(forKey: modelPreference)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Saved(
            enabled: defaults.bool(forKey: enabledPreference),
            address: address,
            model: model,
            hasKey: defaults.bool(forKey: hasKeyPreference)
        )
    }

    static func hasSavedKey(for address: String, in defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: hasKeyPreference),
              let storedAddress = defaults.string(forKey: addressPreference),
              let stored = try? CompatibleEndpoint(storedAddress),
              let current = try? CompatibleEndpoint(address) else {
            return false
        }
        return stored == current
    }

    static func prepare(
        address: String,
        model: String,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> Prepared {
        let endpoint = try CompatibleEndpoint(address)
        let effectivePolicy = policy ?? savedDataPolicy(in: defaults)
        let effectiveAllowLAN = allowLAN ?? Self.allowLAN(in: defaults)
        if let effectivePolicy {
            try endpoint.validate(against: effectivePolicy, allowLAN: effectiveAllowLAN)
        }
        let trimmedKey = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedKey.isEmpty {
            let brain = try CompatibleBrain(
                endpoint: endpoint,
                model: model,
                key: trimmedKey,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return Prepared(brain: brain, keyToPersist: trimmedKey, shouldDeleteKey: false, hasKey: true)
        }

        let reuseEndpointKey = hasSavedKey(for: endpoint.baseURL.absoluteString, in: defaults)
        if reuseEndpointKey && !clearSavedKey {
            guard let stored = try store.load(endpoint.keychainService), !stored.isEmpty else {
                throw Problem.message("此地址已保存的 API Key 不存在，请重新输入或清除密钥后改用无密钥模式")
            }
            let brain = try CompatibleBrain(
                endpoint: endpoint,
                model: model,
                key: stored,
                policy: effectivePolicy,
                allowLAN: effectiveAllowLAN,
                transport: transport
            )
            return Prepared(brain: brain, keyToPersist: nil, shouldDeleteKey: false, hasKey: true)
        }

        // Keyless path: never touches Keychain to load or fall back to vendor/env keys.
        let brain = try CompatibleBrain(
            endpoint: endpoint,
            model: model,
            key: "",
            policy: effectivePolicy,
            allowLAN: effectiveAllowLAN,
            transport: transport
        )
        return Prepared(
            brain: brain,
            keyToPersist: nil,
            shouldDeleteKey: reuseEndpointKey && clearSavedKey,
            hasKey: false
        )
    }

    @discardableResult
    static func save(
        address: String,
        model: String,
        enteredKey: String,
        clearSavedKey: Bool = false,
        in defaults: UserDefaults,
        store: CredentialStore = .keychain,
        policy: DataPolicy? = nil,
        allowLAN: Bool? = nil,
        transport: CloudBrain.Transport? = nil
    ) throws -> CompatibleBrain {
        let prepared = try prepare(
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
            try store.save(key, prepared.brain.endpoint.keychainService)
        } else if prepared.shouldDeleteKey {
            try store.delete(prepared.brain.endpoint.keychainService)
        }
        defaults.set(true, forKey: enabledPreference)
        defaults.set(prepared.brain.endpoint.baseURL.absoluteString, forKey: addressPreference)
        defaults.set(prepared.brain.model, forKey: modelPreference)
        defaults.set(prepared.hasKey, forKey: hasKeyPreference)
        return prepared.brain
    }

    static func disable(in defaults: UserDefaults) {
        defaults.removeObject(forKey: enabledPreference)
    }
}
