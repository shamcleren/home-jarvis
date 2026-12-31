import AppKit
import Foundation
import SwiftUI
import Testing
@testable import JarvisCore
@testable import HomeJarvis

private final class MockCredentialStore: @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]
    private(set) var loadedServices = [String]()
    private(set) var savedEntries = [(service: String, key: String)]()
    private(set) var deletedServices = [String]()

    init(initial: [String: String] = [:]) {
        self.secrets = initial
    }

    var totalCalls: Int {
        lock.withLock { loadedServices.count + savedEntries.count + deletedServices.count }
    }

    func secret(for service: String) -> String? {
        lock.withLock { secrets[service] }
    }

    var store: CompatibleSettings.CredentialStore {
        CompatibleSettings.CredentialStore(
            load: { [self] service in
                lock.withLock {
                    loadedServices.append(service)
                    return secrets[service]
                }
            },
            save: { [self] key, service in
                lock.withLock {
                    savedEntries.append((service: service, key: key))
                    secrets[service] = key
                }
            },
            delete: { [self] service in
                lock.withLock {
                    deletedServices.append(service)
                    secrets.removeValue(forKey: service)
                }
            }
        )
    }
}

private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suite = "local.homejarvis.tests.compatible." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
}

@Suite struct CompatibleSettingsTests {
    @Test func firstRunDoesNotAutoEnableAndPreservesCloudSelection() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        defaults.set(CloudModel.astra.rawValue, forKey: BrainSettings.preference)
        defaults.set(CloudModel.terra.rawValue, forKey: BrainSettings.visualPreference)
        defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
        defaults.set(RealtimeModel.full.rawValue, forKey: BrainSettings.realtimeModelPreference)

        let mock = MockCredentialStore()
        #expect(!CompatibleSettings.enabled(in: defaults))
        let initial = CompatibleSettings.saved(in: defaults)
        #expect(!initial.enabled)
        #expect(initial.address == "http://127.0.0.1:11434/v1")
        #expect(initial.model.isEmpty)
        #expect(!initial.hasKey)

        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }
        #expect(mock.totalCalls == 0)

        _ = try CompatibleSettings.save(
            address: CompatibleSettings.defaultAddress,
            model: "qwen2.5:7b",
            enteredKey: "",
            in: defaults,
            store: mock.store
        )
        #expect(CompatibleSettings.enabled(in: defaults))
        #expect(BrainSettings.selection(defaults)?.0 == .astra)
        #expect(BrainSettings.selection(defaults)?.1 == .terra)
        #expect(defaults.bool(forKey: BrainSettings.realtimeEnabledPreference))
        #expect(defaults.string(forKey: BrainSettings.realtimeModelPreference) == RealtimeModel.full.rawValue)

        CompatibleSettings.disable(in: defaults)
        #expect(!CompatibleSettings.enabled(in: defaults))
        #expect(BrainSettings.selection(defaults)?.0 == .astra)
        #expect(BrainSettings.selection(defaults)?.1 == .terra)
    }

    @Test func keylessSaveAndRestoreNeverTouchesCredentialStore() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore(initial: [
            CloudModel.luna.service: "vendor-openai-secret",
            CloudModel.helium.service: "vendor-gemini-secret"
        ])

        let saved = try CompatibleSettings.save(
            address: "http://127.0.0.1:11434/",
            model: "  qwen2.5:7b  ",
            enteredKey: "   ",
            in: defaults,
            store: mock.store
        )
        #expect(saved.endpoint.baseURL.absoluteString == "http://127.0.0.1:11434/v1")
        #expect(saved.model == "qwen2.5:7b")
        #expect(mock.totalCalls == 0)

        let restored = try CompatibleSettings.restore(from: defaults, store: mock.store) { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data("{}".utf8), 200)
        }
        #expect(restored.endpoint.baseURL.absoluteString == "http://127.0.0.1:11434/v1")
        #expect(restored.model == "qwen2.5:7b")
        #expect(mock.totalCalls == 0)

        _ = try await restored.postChat(Data("{}".utf8))
    }

    @Test func keyedEndpointUsesIsolatedKeychainServiceAndNeverWritesKeyToDefaults() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let otherEndpoint = try CompatibleEndpoint("https://other.example.org/v1")
        let mock = MockCredentialStore(initial: [
            CloudModel.luna.service: "vendor-openai-secret",
            CloudModel.helium.service: "vendor-gemini-secret",
            otherEndpoint.keychainService: "other-endpoint-secret"
        ])

        let brain = try CompatibleSettings.save(
            address: "https://example.org/team/v1/",
            model: "deepseek-chat",
            enteredKey: "sk-team-secret",
            in: defaults,
            store: mock.store
        )
        let expectedService = "local.homejarvis.mac.compatible.https://example.org/team/v1"
        #expect(brain.endpoint.keychainService == expectedService)
        #expect(mock.savedEntries.count == 1)
        #expect(mock.savedEntries[0].service == expectedService)
        #expect(mock.savedEntries[0].key == "sk-team-secret")
        #expect(mock.loadedServices.isEmpty)
        #expect(mock.deletedServices.isEmpty)

        // Verify the secret never appears in UserDefaults.
        let persistedValues = defaults.dictionaryRepresentation().values.map { String(describing: $0) }
        #expect(!persistedValues.contains { $0.contains("sk-team-secret") })
        #expect(CompatibleSettings.hasSavedKey(for: "https://example.org/team/v1", in: defaults))
        #expect(CompatibleSettings.hasSavedKey(for: "https://example.org/team/v1/", in: defaults))
        #expect(!CompatibleSettings.hasSavedKey(for: "https://other.example.org/v1", in: defaults))

        // Restore loads only this endpoint's keychainService.
        let restored = try CompatibleSettings.restore(from: defaults, store: mock.store) { request in
            #expect(request.url?.absoluteString == "https://example.org/team/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-team-secret")
            return (Data("{}".utf8), 200)
        }
        #expect(mock.loadedServices == [expectedService])
        _ = try await restored.postChat(Data("{}".utf8))

        // Updating model on the same endpoint with blank key reuses saved key without rewriting Keychain.
        let updated = try CompatibleSettings.save(
            address: "https://example.org/team/v1",
            model: "deepseek-reasoner",
            enteredKey: "",
            in: defaults,
            store: mock.store
        )
        #expect(updated.model == "deepseek-reasoner")
        #expect(mock.savedEntries.count == 1)
        #expect(mock.loadedServices == [expectedService, expectedService])
    }

    @Test func changingAddressClearsDraftKeyAndIsolatesCredentials() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore()

        _ = try CompatibleSettings.save(
            address: "https://first.example.org/v1",
            model: "model-a",
            enteredKey: "sk-first-only",
            in: defaults,
            store: mock.store
        )

        var draft = CompatibleSettings.Draft(
            address: "https://first.example.org/v1",
            model: "model-a",
            key: "typed-unsaved-secret",
            clearSavedKey: true,
            discoveredModels: ["qwen2.5:7b"]
        )
        draft.updateAddress("http://127.0.0.1:11434/v1")
        #expect(draft.key.isEmpty)
        #expect(!draft.clearSavedKey)
        #expect(draft.discoveredModels.isEmpty)

        let callsBeforeSwitch = mock.totalCalls
        let switched = try CompatibleSettings.save(
            address: draft.address,
            model: "qwen2.5:7b",
            enteredKey: draft.key,
            in: defaults,
            store: mock.store
        ) { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data("{}".utf8), 200)
        }
        // Switching to a keyless endpoint must not read or leak the old endpoint's key.
        #expect(mock.totalCalls == callsBeforeSwitch)
        #expect(!CompatibleSettings.saved(in: defaults).hasKey)
        _ = try await switched.postChat(Data("{}".utf8))
    }

    @Test func clearingSavedKeyDeletesOnlyCurrentEndpointCredentialOnSave() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let other = try CompatibleEndpoint("https://keep.example.org/v1")
        let mock = MockCredentialStore(initial: [other.keychainService: "keep-secret"])

        let initial = try CompatibleSettings.save(
            address: "https://clearme.example.org/v1",
            model: "model-a",
            enteredKey: "sk-remove-me",
            in: defaults,
            store: mock.store
        )
        let targetService = initial.endpoint.keychainService

        // Prepare (used for probing) must not delete the Keychain entry yet.
        let prepared = try CompatibleSettings.prepare(
            address: "https://clearme.example.org/v1",
            model: "model-a",
            enteredKey: "",
            clearSavedKey: true,
            in: defaults,
            store: mock.store
        ) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data("{}".utf8), 200)
        }
        #expect(prepared.shouldDeleteKey)
        #expect(!prepared.hasKey)
        #expect(mock.deletedServices.isEmpty)
        #expect(mock.secret(for: targetService) == "sk-remove-me")
        _ = try await prepared.brain.postChat(Data("{}".utf8))

        // Save commits the deletion only for the target endpoint.
        _ = try CompatibleSettings.save(
            address: "https://clearme.example.org/v1",
            model: "model-a",
            enteredKey: "",
            clearSavedKey: true,
            in: defaults,
            store: mock.store
        )
        #expect(mock.deletedServices == [targetService])
        #expect(mock.secret(for: targetService) == nil)
        #expect(mock.secret(for: other.keychainService) == "keep-secret")
        #expect(!CompatibleSettings.saved(in: defaults).hasKey)

        let callsAfterDelete = mock.totalCalls
        _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        #expect(mock.totalCalls == callsAfterDelete)
    }

    @Test func invalidOrMissingConfigurationThrowsWithoutCloudFallback() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore(initial: [
            CloudModel.luna.service: "vendor-openai-secret",
            CloudModel.helium.service: "vendor-gemini-secret"
        ])

        // 1. Enabled but missing address.
        defaults.set(true, forKey: CompatibleSettings.enabledPreference)
        defaults.set("qwen2.5:7b", forKey: CompatibleSettings.modelPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }

        // 2. Non-loopback HTTP address rejected.
        defaults.set("http://example.org/v1", forKey: CompatibleSettings.addressPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }

        // 3. Full completions path rejected.
        defaults.set("https://example.org/v1/chat/completions", forKey: CompatibleSettings.addressPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }

        // 4. Empty model rejected.
        defaults.set("http://127.0.0.1:11434/v1", forKey: CompatibleSettings.addressPreference)
        defaults.set("   ", forKey: CompatibleSettings.modelPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }

        // 5. Saved key flag true, but Keychain entry missing -> must throw, never fall back to vendor keys.
        defaults.set("https://missing-key.example.org/v1", forKey: CompatibleSettings.addressPreference)
        defaults.set("deepseek-chat", forKey: CompatibleSettings.modelPreference)
        defaults.set(true, forKey: CompatibleSettings.hasKeyPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: mock.store)
        }
        #expect(mock.loadedServices == ["local.homejarvis.mac.compatible.https://missing-key.example.org/v1"])

        // 6. Corrupted key with whitespace in Keychain rejected.
        let badEndpoint = try CompatibleEndpoint("https://bad-key.example.org/v1")
        let badStore = MockCredentialStore(initial: [badEndpoint.keychainService: "invalid key with spaces"])
        defaults.set(badEndpoint.baseURL.absoluteString, forKey: CompatibleSettings.addressPreference)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: badStore.store)
        }
    }

    @Test func saveValidationFailureDoesNotMutateDefaultsOrStore() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore()

        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.save(
                address: "http://example.org/v1",
                model: "qwen2.5:7b",
                enteredKey: "sk-valid",
                in: defaults,
                store: mock.store
            )
        }
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.save(
                address: "http://127.0.0.1:11434/v1",
                model: "   ",
                enteredKey: "sk-valid",
                in: defaults,
                store: mock.store
            )
        }
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.save(
                address: "http://127.0.0.1:11434/v1",
                model: "qwen2.5:7b",
                enteredKey: "bad key",
                in: defaults,
                store: mock.store
            )
        }

        #expect(!CompatibleSettings.enabled(in: defaults))
        #expect(defaults.string(forKey: CompatibleSettings.addressPreference) == nil)
        #expect(defaults.string(forKey: CompatibleSettings.modelPreference) == nil)
        #expect(mock.totalCalls == 0)
    }

    @Test func disclosuresCoverRequiredCapabilityAndBoundaryStatements() {
        let joined = CompatibleSettings.disclosures.joined(separator: "\n")
        #expect(joined.contains("对话") && joined.contains("只读查询"))
        #expect(joined.contains("原生实时") && joined.contains("云端视觉"))
        #expect(joined.contains("发送到") && joined.contains("端点"))
        #expect(joined.contains("离线保证"))
    }

    @Test @MainActor func offscreenBrainPanelRendersBothModesWithoutTouchingKeychain() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore()
        let forbiddenSpeechStore = LocalSpeechSettings.CredentialStore(
            load: { service in
                Issue.record("BrainPanel 测试不得访问语音钥匙串：\(service)")
                return nil
            },
            save: { _, service in
                Issue.record("BrainPanel 测试不得写入语音钥匙串：\(service)")
            },
            delete: { service in
                Issue.record("BrainPanel 测试不得删除语音钥匙串：\(service)")
            }
        )
        let controller = Controller()
        _ = NSApplication.shared

        for mode in BrainPanel.Mode.allCases {
            let panel = BrainPanel(
                controller: controller,
                defaults: defaults,
                credentialStore: mock.store,
                speechCredentialStore: forbiddenSpeechStore,
                initialMode: mode
            )
            let hosting = NSHostingView(rootView: panel)
            hosting.frame = NSRect(x: 0, y: 0, width: 580, height: 640)
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            #expect(rep.pixelsWide >= 580)
            #expect(rep.pixelsHigh >= 640)
            #expect(rep.representation(using: .png, properties: [:])?.isEmpty == false)
        }

        #expect(mock.totalCalls == 0)
        #expect(!CompatibleSettings.enabled(in: defaults))
    }

    @Test func preparedBrainProbesWithSyntheticChatWithoutMutatingState() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }
        let mock = MockCredentialStore()

        let prepared = try CompatibleSettings.prepare(
            address: CompatibleSettings.defaultAddress,
            model: "qwen2.5:7b",
            enteredKey: "",
            in: defaults,
            store: mock.store
        ) { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let reply = #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"已就绪"}}]}"#
            return (Data(reply.utf8), 200)
        }
        let message = try await prepared.brain.probe()
        #expect(message.contains("已就绪"))
        #expect(!CompatibleSettings.enabled(in: defaults))
        #expect(mock.totalCalls == 0)
    }

    @Test @MainActor func controllerRestoreKeylessAndRejectsCorruptedCompatibleWithoutCloudFallback() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        // Keep an existing cloud selection in defaults to verify no silent cloud fallback occurs.
        defaults.set(CloudModel.astra.rawValue, forKey: BrainSettings.preference)
        defaults.set(CloudModel.terra.rawValue, forKey: BrainSettings.visualPreference)

        // Keyless compatible save + Controller restore (never touches Keychain).
        let mock = MockCredentialStore()
        let forbiddenSpeechStore = LocalSpeechSettings.CredentialStore(
            load: { service in
                Issue.record("兼容模式恢复时不得访问语音钥匙串：\(service)")
                return nil
            },
            save: { _, service in
                Issue.record("兼容模式恢复时不得写入语音钥匙串：\(service)")
            },
            delete: { service in
                Issue.record("兼容模式恢复时不得删除语音钥匙串：\(service)")
            }
        )
        let forbiddenCloudKeyLoader: (CloudModel) -> String? = { model in
            Issue.record("兼容模式恢复时不得读取云端钥匙串：\(model.rawValue)")
            return nil
        }
        _ = try CompatibleSettings.save(
            address: "http://127.0.0.1:11434/v1",
            model: "qwen2.5:7b",
            enteredKey: "",
            in: defaults,
            store: mock.store
        )
        let controller = Controller()
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: mock.store,
            speechStore: forbiddenSpeechStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(controller.compatibleBrain?.model == "qwen2.5:7b")
        #expect(controller.compatibleBrain?.endpoint.baseURL.absoluteString == "http://127.0.0.1:11434/v1")
        #expect(controller.brain == nil)
        #expect(!controller.cloudVision)
        #expect(!controller.realtimeEnabled)
        #expect(mock.totalCalls == 0)

        // Keyed compatible restore uses ONLY the injected endpoint credential store and never cloud keys.
        _ = try CompatibleSettings.save(
            address: "https://restore.example.org/v1",
            model: "deepseek-chat",
            enteredKey: "sk-endpoint-only",
            in: defaults,
            store: mock.store
        )
        let keyedController = Controller()
        keyedController.restoreBrain(
            defaults: defaults,
            compatibleStore: mock.store,
            speechStore: forbiddenSpeechStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(keyedController.compatibleBrain?.model == "deepseek-chat")
        #expect(keyedController.compatibleBrain?.endpoint.baseURL.absoluteString == "https://restore.example.org/v1")
        #expect(keyedController.brain == nil)
        #expect(!keyedController.cloudVision)
        #expect(!keyedController.realtimeEnabled)
        #expect(mock.loadedServices == ["local.homejarvis.mac.compatible.https://restore.example.org/v1"])

        // Corrupted compatible config must NOT fall back to cloud.
        defaults.set("http://example.org/v1", forKey: CompatibleSettings.addressPreference)
        let corrupted = Controller()
        corrupted.restoreBrain(
            defaults: defaults,
            compatibleStore: mock.store,
            speechStore: forbiddenSpeechStore,
            cloudKeyLoader: forbiddenCloudKeyLoader
        )
        #expect(corrupted.compatibleBrain == nil)
        #expect(corrupted.brain == nil)
        #expect(!corrupted.cloudVision)
        #expect(!corrupted.realtimeEnabled)
    }
}
