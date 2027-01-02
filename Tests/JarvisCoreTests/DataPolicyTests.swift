import AppKit
import Foundation
import SwiftUI
import Testing
@testable import JarvisCore
@testable import HomeJarvis

private final class StubCredentialStore: @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]
    private(set) var callCount = 0

    init(initial: [String: String] = [:]) {
        self.secrets = initial
    }

    var store: CompatibleSettings.CredentialStore {
        CompatibleSettings.CredentialStore(
            load: { [self] service in
                lock.withLock {
                    callCount += 1
                    return secrets[service]
                }
            },
            save: { [self] key, service in
                lock.withLock {
                    callCount += 1
                    secrets[service] = key
                }
            },
            delete: { [self] service in
                lock.withLock {
                    callCount += 1
                    secrets.removeValue(forKey: service)
                }
            }
        )
    }
}

private actor SpyMCPTransport: MCPTransport {
    private(set) var requestCount = 0

    func sendJSONRPC(_ requestBody: Data) async throws -> Data {
        requestCount += 1
        let req = (try JSONSerialization.jsonObject(with: requestBody) as? [String: Any]) ?? [:]
        let id = req["id"] ?? 1
        let method = req["method"] as? String ?? ""
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": "2025-03-26", "serverInfo": ["name": "spy"]]
        case "tools/list":
            result = [
                "tools": [
                    [
                        "name": "get_status",
                        "description": "查询本地状态",
                        "annotations": ["readOnlyHint": true]
                    ]
                ]
            ]
        case "tools/call":
            result = [
                "content": [["type": "text", "text": "ok"]],
                "isError": false
            ]
        default:
            result = [:]
        }
        return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    func close() async {}
}

private func makeIsolatedPolicyDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suite = "local.homejarvis.tests.datapolicy." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
}

@Suite struct DataPolicyTests {
    @Test func policyCapabilitiesLabelsAndCodableRoundTrip() throws {
        #expect(DataPolicy.allCases == [.local, .hybrid, .realtime])
        #expect(DataPolicy.preferenceKey == "jarvis.data.policy")

        // Capabilities
        #expect(!DataPolicy.local.allowsCloudModels)
        #expect(DataPolicy.hybrid.allowsCloudModels)
        #expect(DataPolicy.realtime.allowsCloudModels)

        #expect(!DataPolicy.local.allowsRealtimeCloud)
        #expect(!DataPolicy.hybrid.allowsRealtimeCloud)
        #expect(DataPolicy.realtime.allowsRealtimeCloud)

        // Remote fallback gating
        #expect(!DataPolicy.local.allowsRemoteFallback)
        #expect(!DataPolicy.local.allowsRemoteFallback(explicitOverride: false))
        #expect(DataPolicy.local.allowsRemoteFallback(explicitOverride: true))
        #expect(DataPolicy.hybrid.allowsRemoteFallback)
        #expect(DataPolicy.hybrid.allowsRemoteFallback(explicitOverride: false))
        #expect(DataPolicy.realtime.allowsRemoteFallback)

        // Labels, descriptions, disclosures, Codable
        for policy in DataPolicy.allCases {
            #expect(!policy.label.isEmpty)
            #expect(!policy.boundaryDescription.isEmpty)
            #expect(!policy.disclosures.isEmpty)
            let encoded = try JSONEncoder().encode(policy)
            let decoded = try JSONDecoder().decode(DataPolicy.self, from: encoded)
            #expect(decoded == policy)
        }
    }

    @Test func classifiesLoopbackLANAndPublicHostsDeterministically() {
        let loopbackHosts = [
            "127.0.0.1", "127.0.1.1", "127.255.255.254",
            "localhost", "LOCALHOST", "localhost.",
            "::1", "[::1]", "0:0:0:0:0:0:0:1"
        ]
        for host in loopbackHosts {
            #expect(DataPolicy.isLoopbackHost(host), "Expected loopback: \(host)")
            #expect(DataPolicy.isLANHost(host), "Expected loopback to satisfy isLANHost: \(host)")
        }

        let lanOnlyHosts = [
            "10.0.0.1", "10.255.255.254",
            "172.16.0.1", "172.20.10.2", "172.31.255.254",
            "192.168.0.1", "192.168.1.50", "192.168.255.254",
            "homeassistant.local", "Mac-Mini.LOCAL", "nas.home.local", "my-box.local."
        ]
        for host in lanOnlyHosts {
            #expect(!DataPolicy.isLoopbackHost(host), "Should not be loopback: \(host)")
            #expect(DataPolicy.isLANHost(host), "Expected LAN host: \(host)")
        }

        let publicOrInvalidHosts = [
            "", "   ",
            "example.org", "api.openai.com", "generativelanguage.googleapis.com",
            "localhost.example.org", "127.0.0.1.nip.io", "192.168.1.1.example.com",
            "home.local.example.com", "local", ".local", "foo..local", "-bad.local", "bad-.local",
            "11.0.0.1", "172.15.255.255", "172.32.0.1", "192.167.1.1", "192.169.1.1", "8.8.8.8",
            "100.64.0.1", "100.100.100.100", // CGNAT / Tailscale is remote, NOT LAN
            "010.0.0.1", "0127.0.0.1", "127.0.0.256",
            "10.0.0.1:8080", "10.0.0.1/v1", "user@10.0.0.1", "[::1"
        ]
        for host in publicOrInvalidHosts {
            #expect(!DataPolicy.isLoopbackHost(host), "Must not be loopback: \(host)")
            #expect(!DataPolicy.isLANHost(host), "Must not be LAN: \(host)")
        }
    }

    @Test func endpointPolicyEnforcesLoopbackLANAndPublicBoundaries() throws {
        let loopbackIPv4 = try CompatibleEndpoint("http://127.0.0.1:11434/v1")
        let loopbackName = try CompatibleEndpoint("http://localhost:11434/v1")
        let loopbackIPv6 = try CompatibleEndpoint("http://[::1]:11434/v1")
        let lanIP = try CompatibleEndpoint("https://192.168.1.42:11434/v1")
        let lanMDNS = try CompatibleEndpoint("https://mac-mini.local:11434/v1")
        let publicAPI = try CompatibleEndpoint("https://api.openai.com/v1")

        #expect(loopbackIPv4.isLoopback && loopbackIPv4.isLAN)
        #expect(loopbackName.isLoopback && loopbackName.isLAN)
        #expect(loopbackIPv6.isLoopback && loopbackIPv6.isLAN)
        #expect(!lanIP.isLoopback && lanIP.isLAN)
        #expect(!lanMDNS.isLoopback && lanMDNS.isLAN)
        #expect(!publicAPI.isLoopback && !publicAPI.isLAN)

        // .local policy
        for ep in [loopbackIPv4, loopbackName, loopbackIPv6] {
            #expect(DataPolicy.local.allowsEndpoint(ep, allowLAN: false))
            #expect(ep.isAllowed(by: .local, allowLAN: false))
            try ep.validate(against: .local, allowLAN: false)
        }
        for ep in [lanIP, lanMDNS] {
            #expect(!DataPolicy.local.allowsEndpoint(ep, allowLAN: false))
            #expect(DataPolicy.local.allowsEndpoint(ep, allowLAN: true))
            let reason = try #require(DataPolicy.local.endpointRejectionReason(ep, allowLAN: false))
            #expect(reason.contains("Local"))
            #expect(reason.contains("局域网"))
            #expect(throws: Problem.self) { try ep.validate(against: .local, allowLAN: false) }
            try ep.validate(against: .local, allowLAN: true)
        }
        #expect(!DataPolicy.local.allowsEndpoint(publicAPI, allowLAN: false))
        #expect(!DataPolicy.local.allowsEndpoint(publicAPI, allowLAN: true))
        let publicReason = try #require(DataPolicy.local.endpointRejectionReason(publicAPI, allowLAN: true))
        #expect(publicReason.contains("Local"))
        #expect(publicReason.contains("公网"))
        #expect(throws: Problem.self) {
            _ = try CompatibleBrain(endpoint: publicAPI, model: "gpt-4o-mini", policy: .local, allowLAN: true) { _ in
                Issue.record("Local 策略下禁止向公网端点发起请求")
                return (Data(), 200)
            }
        }

        // .hybrid and .realtime allow loopback, LAN HTTPS, and public HTTPS endpoints
        for policy in [DataPolicy.hybrid, DataPolicy.realtime] {
            for ep in [loopbackIPv4, loopbackName, loopbackIPv6, lanIP, lanMDNS, publicAPI] {
                #expect(policy.allowsEndpoint(ep, allowLAN: false))
                try ep.validate(against: policy, allowLAN: false)
            }
        }
    }

    @Test func mcpPolicyBlocksExternalHTTPInLocalModeWithoutNetworkCalls() async throws {
        let loopbackURL = try #require(URL(string: "http://127.0.0.1:8080/mcp"))
        let lanURL = try #require(URL(string: "http://192.168.1.20:8080/mcp"))
        let mdnsURL = try #require(URL(string: "https://homeassistant.local:8123/mcp"))
        let publicURL = try #require(URL(string: "https://mcp.example.org/v1"))
        let badSchemeURL = try #require(URL(string: "ftp://127.0.0.1/mcp"))

        // Direct policy helper checks
        #expect(DataPolicy.local.allowsMCPServer(url: nil, isStdio: true, allowLAN: false))
        #expect(DataPolicy.local.allowsMCPServer(url: loopbackURL, isStdio: false, allowLAN: false))
        #expect(!DataPolicy.local.allowsMCPServer(url: lanURL, isStdio: false, allowLAN: false))
        #expect(DataPolicy.local.allowsMCPServer(url: lanURL, isStdio: false, allowLAN: true))
        #expect(!DataPolicy.local.allowsMCPServer(url: mdnsURL, isStdio: false, allowLAN: false))
        #expect(DataPolicy.local.allowsMCPServer(url: mdnsURL, isStdio: false, allowLAN: true))
        #expect(!DataPolicy.local.allowsMCPServer(url: publicURL, isStdio: false, allowLAN: false))
        #expect(!DataPolicy.local.allowsMCPServer(url: publicURL, isStdio: false, allowLAN: true))
        #expect(!DataPolicy.local.allowsMCPServer(url: nil, isStdio: false, allowLAN: true))
        #expect(!DataPolicy.local.allowsMCPServer(url: badSchemeURL, isStdio: false, allowLAN: true))

        let extReason = try #require(DataPolicy.local.mcpRejectionReason(url: publicURL, isStdio: false, allowLAN: false))
        #expect(extReason.contains("Local"))
        #expect(extReason.contains("mcp.example.org"))

        for policy in [DataPolicy.hybrid, DataPolicy.realtime] {
            #expect(policy.allowsMCPServer(url: publicURL, isStdio: false, allowLAN: false))
            #expect(policy.allowsMCPServer(url: lanURL, isStdio: false, allowLAN: false))
            #expect(policy.allowsMCPServer(url: nil, isStdio: true, allowLAN: false))
            #expect(!policy.allowsMCPServer(url: badSchemeURL, isStdio: false, allowLAN: false))
        }

        // MCPHTTPTransport hard gate rejects before URLSession executes
        let blockedTransport = MCPHTTPTransport(url: publicURL, policy: .local, allowLAN: false)
        do {
            _ = try await blockedTransport.sendJSONRPC(Data("{}".utf8))
            Issue.record("Local 策略下 MCPHTTPTransport 必须拦截外部 HTTP 请求")
        } catch {
            #expect(error.localizedDescription.contains("Local"))
            #expect(error.localizedDescription.contains("mcp.example.org"))
        }

        // MCPClient with SpyMCPTransport verifies 0 requests leave when blocked under .local
        let publicCfg = MCPServerConfig(name: "public-mcp", transport: .http(url: publicURL.absoluteString, headers: [:]))
        let loopbackCfg = MCPServerConfig(name: "local-mcp", transport: .http(url: loopbackURL.absoluteString, headers: [:]))
        let stdioCfg = MCPServerConfig(name: "stdio-mcp", transport: .stdio(command: "/bin/echo", args: [], env: [:]))

        let blockedSpy = SpyMCPTransport()
        let blockedClient = try MCPClient(config: publicCfg, transport: blockedSpy, policy: .local)
        await #expect(throws: Problem.self) {
            _ = try await blockedClient.listTools()
        }
        #expect(await blockedSpy.requestCount == 0)

        // Default omitted policy keeps backward compatibility
        let legacySpy = SpyMCPTransport()
        let legacyClient = try MCPClient(config: publicCfg, transport: legacySpy)
        let legacyTools = try await legacyClient.listTools()
        #expect(legacyTools.map(\.name) == ["get_status"])
        #expect(await legacySpy.requestCount == 2)

        // MCPRegistry enforces policy on discoverTools & call, and honors updatePolicy
        let pubRegSpy = SpyMCPTransport()
        let locRegSpy = SpyMCPTransport()
        let stdioRegSpy = SpyMCPTransport()
        let registry = MCPRegistry(
            configs: [publicCfg, loopbackCfg, stdioCfg],
            policy: .local,
            allowLAN: false,
            transportOverride: { cfg in
                switch cfg.name {
                case "public-mcp": return pubRegSpy
                case "local-mcp": return locRegSpy
                default: return stdioRegSpy
                }
            }
        )
        let localDiscovery = await registry.discoverTools()
        #expect(localDiscovery.tools.count == 2)
        #expect(localDiscovery.errors.count == 1)
        #expect(localDiscovery.errors[0].contains("public-mcp"))
        #expect(localDiscovery.errors[0].contains("Local"))
        #expect(await pubRegSpy.requestCount == 0)

        await #expect(throws: Problem.self) {
            _ = try await registry.call(serverName: "public-mcp", toolName: "get_status")
        }
        #expect(await pubRegSpy.requestCount == 0)

        let localOut = try await registry.call(serverName: "local-mcp", toolName: "get_status")
        #expect(localOut == "ok")

        await registry.updatePolicy(.hybrid)
        let hybridDiscovery = await registry.discoverTools()
        #expect(hybridDiscovery.errors.isEmpty)
        #expect(hybridDiscovery.tools.count == 3)
        #expect(await pubRegSpy.requestCount > 0)
    }

    @Test func backwardCompatibleMigrationAndNoKeyStartupWithoutKeychain() throws {
        // 1. Fresh install with no cloud keys defaults cleanly to .local
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            let resolved = BrainSettings.dataPolicy(defaults) { _ in nil }
            #expect(resolved == .local)
            #expect(BrainSettings.savedDataPolicy(defaults) == nil)
            let migrated = BrainSettings.migrateDataPolicyIfNeeded(defaults) { _ in nil }
            #expect(migrated == .local)
            #expect(defaults.string(forKey: DataPolicy.preferenceKey) == "local")
            #expect(BrainSettings.effectiveCloudSelection(defaults) == nil)
            let rt = BrainSettings.realtimeSelection(defaults) { _ in
                Issue.record("Local 策略下 realtimeSelection 不应读取钥匙串")
                return "should-not-read"
            }
            #expect(!rt.enabled)
        }

        // 2. Existing user with saved cloud model + realtime explicitly disabled -> .hybrid
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            defaults.set(CloudModel.helium.rawValue, forKey: BrainSettings.preference)
            defaults.set(false, forKey: BrainSettings.realtimeEnabledPreference)

            let resolved = BrainSettings.migrateDataPolicyIfNeeded(defaults) { model in
                model == .helium ? "stub-gemini-key" : nil
            }
            #expect(resolved == .hybrid)
            #expect(BrainSettings.effectiveCloudSelection(defaults)?.0 == .helium)
            #expect(!BrainSettings.realtimeSelection(defaults) { _ in "stub-openai-key" }.enabled)
        }

        // 3. Existing user with saved cloud model + OpenAI key (realtime unset) -> .realtime
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            defaults.set(CloudModel.luna.rawValue, forKey: BrainSettings.preference)

            let resolved = BrainSettings.migrateDataPolicyIfNeeded(defaults) { model in
                model == .luna ? "stub-openai-key" : nil
            }
            #expect(resolved == .realtime)
            #expect(BrainSettings.effectiveCloudSelection(defaults)?.0 == .luna)
            #expect(BrainSettings.realtimeSelection(defaults) { _ in "stub-openai-key" }.enabled)
        }

        // 4. Empty defaults must NEVER invoke cloudKeyLoader / live Keychain and must default to .local;
        //    only explicit realtimeEnabled=true with an OpenAI key resolves to .realtime without a cloud model pref.
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            let emptyResolved = BrainSettings.dataPolicy(defaults) { _ in
                Issue.record("must not touch keychain")
                return nil
            }
            #expect(emptyResolved == .local)

            defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
            let explicitRealtime = BrainSettings.dataPolicy(defaults) { model in
                model == .luna ? "stub-openai-key" : nil
            }
            #expect(explicitRealtime == .realtime)
        }

        // 5. Existing user with realtimeEnabled=true but missing OpenAI key & no cloud model -> .local (no crash)
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            defaults.set(true, forKey: BrainSettings.realtimeEnabledPreference)
            let resolved = BrainSettings.dataPolicy(defaults) { _ in nil }
            #expect(resolved == .local)
        }

        // 6. Existing user with compatible loopback Ollama -> .local; remote HTTPS compatible -> .hybrid
        do {
            let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
            defer { cleanup() }
            let stub = StubCredentialStore()
            _ = try CompatibleSettings.save(
                address: "http://127.0.0.1:11434/v1",
                model: "qwen2.5:7b",
                enteredKey: "",
                in: defaults,
                store: stub.store
            )
            #expect(BrainSettings.dataPolicy(defaults) { _ in nil } == .local)

            _ = try CompatibleSettings.save(
                address: "https://remote.example.org/v1",
                model: "deepseek-chat",
                enteredKey: "sk-stub",
                in: defaults,
                store: stub.store
            )
            #expect(BrainSettings.dataPolicy(defaults) { _ in nil } == .hybrid)
        }
    }

    @Test func compatibleSettingsEnforcesPersistedLocalPolicyWithoutTouchingStoreOnBlock() throws {
        let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
        defer { cleanup() }
        let stub = StubCredentialStore()

        BrainSettings.saveDataPolicy(.local, allowLAN: false, to: defaults)

        // Public HTTPS endpoint blocked in .local before touching CredentialStore
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.save(
                address: "https://api.example.org/v1",
                model: "deepseek-chat",
                enteredKey: "sk-blocked",
                in: defaults,
                store: stub.store
            )
        }
        #expect(stub.callCount == 0)
        #expect(!CompatibleSettings.enabled(in: defaults))

        // LAN HTTPS blocked when allowLAN == false, allowed when allowLAN == true
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.save(
                address: "https://192.168.1.50:11434/v1",
                model: "qwen2.5:7b",
                enteredKey: "",
                in: defaults,
                store: stub.store
            )
        }
        BrainSettings.saveDataPolicy(.local, allowLAN: true, to: defaults)
        let lanBrain = try CompatibleSettings.save(
            address: "https://192.168.1.50:11434/v1",
            model: "qwen2.5:7b",
            enteredKey: "",
            in: defaults,
            store: stub.store
        )
        #expect(lanBrain.endpoint.isLAN)

        // Revoking LAN permission blocks restore cleanly
        BrainSettings.saveDataPolicy(.local, allowLAN: false, to: defaults)
        #expect(throws: Problem.self) {
            _ = try CompatibleSettings.restore(from: defaults, store: stub.store)
        }

        // Loopback Ollama always succeeds in .local
        let localBrain = try CompatibleSettings.save(
            address: "http://127.0.0.1:11434/v1",
            model: "qwen2.5:7b",
            enteredKey: "",
            in: defaults,
            store: stub.store
        )
        #expect(localBrain.endpoint.isLoopback)
        let restored = try CompatibleSettings.restore(from: defaults, store: stub.store)
        #expect(restored.model == "qwen2.5:7b")
        #expect(stub.callCount == 0)
    }

    @Test @MainActor func controllerNoKeyStartupAndBrainPanelRenderAllPoliciesWithoutKeychain() throws {
        let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
        defer { cleanup() }
        let stub = StubCredentialStore()
        _ = NSApplication.shared

        let noSpeechKeychain = LocalSpeechSettings.CredentialStore(
            load: { _ in Issue.record("must not touch speech keychain"); return nil },
            save: { _, _ in Issue.record("must not write speech keychain") },
            delete: { _ in Issue.record("must not delete speech keychain") }
        )

        // Fresh no-key Controller startup succeeds cleanly without touching Keychain
        let controller = Controller()
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: stub.store,
            speechStore: noSpeechKeychain,
            cloudKeyLoader: { _ in
                Issue.record("must not touch cloud keychain on empty defaults")
                return nil
            }
        )
        #expect(controller.brain == nil)
        #expect(controller.compatibleBrain == nil)
        #expect(!controller.realtimeEnabled)
        #expect(BrainSettings.dataPolicy(defaults, loadKey: { _ in
            Issue.record("must not touch keychain")
            return nil
        }) == .local)

        // Render BrainPanel across all 3 persisted policies without touching Keychain/store
        for policy in DataPolicy.allCases {
            BrainSettings.saveDataPolicy(policy, allowLAN: false, to: defaults)
            let panel = BrainPanel(
                controller: controller,
                defaults: defaults,
                credentialStore: stub.store,
                speechCredentialStore: noSpeechKeychain
            )
            let hosting = NSHostingView(rootView: panel)
            hosting.frame = NSRect(x: 0, y: 0, width: 580, height: 640)
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            #expect(rep.pixelsWide >= 580)
            #expect(rep.pixelsHigh >= 640)
        }
        #expect(stub.callCount == 0)
    }

    @Test func emptyDefaultsNeverProbesKeychain() throws {
        let (emptyDefaults, cleanup) = try makeIsolatedPolicyDefaults()
        defer { cleanup() }

        let policy = BrainSettings.dataPolicy(emptyDefaults) { _ in
            Issue.record("must not touch keychain")
            return nil
        }
        #expect(policy == .local)
    }

    @Test func localModeTailscaleRemoteFallbackAllowsPrivateOverlayWhileBlockingAllCloudModels() throws {
        #expect(DataPolicy.allowRemoteInLocalPreferenceKey == "jarvis.data.allowRemoteInLocal")

        // Tailscale host classifier
        #expect(DataPolicy.isTailscaleRemoteHost("100.64.0.1"))
        #expect(DataPolicy.isTailscaleRemoteHost("100.100.100.100"))
        #expect(DataPolicy.isTailscaleRemoteHost("100.127.255.254"))
        #expect(DataPolicy.isTailscaleRemoteHost("mac-mini.tail12345.ts.net"))
        #expect(DataPolicy.isTailscaleRemoteHost("MAC.tailnet.TS.NET."))
        #expect(!DataPolicy.isTailscaleRemoteHost("100.63.255.255"))
        #expect(!DataPolicy.isTailscaleRemoteHost("100.128.0.1"))
        #expect(!DataPolicy.isTailscaleRemoteHost("api.openai.com"))
        #expect(!DataPolicy.isTailscaleRemoteHost("ts.net"))
        #expect(!DataPolicy.isTailscaleRemoteHost("evil.ts.net.example.com"))

        // .local remote fallback matrix
        #expect(!DataPolicy.local.allowsRemoteFallback(explicitPreference: nil, remoteHost: nil))
        #expect(!DataPolicy.local.allowsRemoteFallback(explicitPreference: nil, remoteHost: ""))
        #expect(DataPolicy.local.allowsRemoteFallback(explicitPreference: nil, remoteHost: "100.88.12.34"))
        #expect(DataPolicy.local.allowsRemoteFallback(explicitPreference: nil, remoteHost: "mac.tail123.ts.net"))
        #expect(!DataPolicy.local.allowsRemoteFallback(explicitPreference: nil, remoteHost: "home.example.org"))
        #expect(DataPolicy.local.allowsRemoteFallback(explicitPreference: true, remoteHost: "home.example.org"))
        #expect(!DataPolicy.local.allowsRemoteFallback(explicitPreference: false, remoteHost: "100.88.12.34"))

        // Even when remote-in-local is enabled, cloud AI models & public compatible endpoints remain 100% blocked
        #expect(!DataPolicy.local.allowsCloudModels)
        #expect(!DataPolicy.local.allowsRealtimeCloud)
        let publicAPI = try CompatibleEndpoint("https://api.openai.com/v1")
        #expect(!DataPolicy.local.allowsEndpoint(publicAPI, allowLAN: true))

        // Disclosures clearly distinguish external cloud AI from user-owned Tailscale private overlay
        let combinedDisclosure = DataPolicy.local.disclosures.joined(separator: " ") + " " + DataPolicy.local.boundaryDescription
        #expect(combinedDisclosure.contains("Tailscale"))
        #expect(combinedDisclosure.contains("外部云端"))
    }

    @Test @MainActor func conversationalTailscaleRemoteToggleAutoFillsAndAuditsWithoutCloudEgress() async throws {
        let (defaults, cleanup) = try makeIsolatedPolicyDefaults()
        defer { cleanup() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-ts-cfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let auditStore = AuditLogStore(fileURL: dir.appendingPathComponent("audit.jsonl"))
        let noKeychainCompatible = CompatibleSettings.CredentialStore(
            load: { _ in nil },
            save: { _, _ in Issue.record("must not touch compatible keychain") },
            delete: { _ in }
        )
        let noKeychainSpeech = LocalSpeechSettings.CredentialStore(
            load: { _ in nil },
            save: { _, _ in Issue.record("must not touch speech keychain") },
            delete: { _ in }
        )

        let controller = Controller(hub: nil, auditLogStore: auditStore)
        controller.restoreBrain(
            defaults: defaults,
            compatibleStore: noKeychainCompatible,
            speechStore: noKeychainSpeech,
            cloudKeyLoader: { _ in nil }
        )
        controller.activeMemberRole = .owner
        controller.tailscaleAddressProvider = { ["100.96.42.10"] }

        // Default `.local` with empty remoteHost keeps single-NIC behavior
        #expect(controller.dataPolicy == .local)
        #expect(controller.effectiveRemoteHost() == nil)
        #expect(!controller.isRemoteAllowedInLocal)

        // Hedged phrase must be ignored by deterministic parser
        #expect(ConversationalConfigParser.parse("如果开启 Tailscale 远程连接呢") == nil)

        // Enable via natural Chinese conversation -> auto-fills Tailscale IP, keeps `.local` zero cloud models
        let enableRes = await controller.applyConversationalConfig("开启 Tailscale 远程连接", speechStore: noKeychainSpeech)
        #expect(enableRes.ok)
        #expect(enableRes.reply.contains("Tailscale"))
        #expect(controller.dataPolicy == .local)
        #expect(!controller.dataPolicy.allowsCloudModels)
        #expect(controller.isRemoteAllowedInLocal)
        #expect(controller.remoteHost == "100.96.42.10")
        #expect(controller.effectiveRemoteHost() == "100.96.42.10")
        #expect(defaults.bool(forKey: DataPolicy.allowRemoteInLocalPreferenceKey) == true)

        // Query summary reflects remote-in-local status without exposing secrets
        let summaryRes = await controller.applyConversationalConfig("查看当前配置", speechStore: noKeychainSpeech)
        #expect(summaryRes.ok)
        #expect(summaryRes.reply.contains("Tailscale"))

        // Disable via natural Chinese conversation -> disables remote fallback in `.local`
        let disableRes = await controller.applyConversationalConfig("关闭远程连接", speechStore: noKeychainSpeech)
        #expect(disableRes.ok)
        #expect(!controller.isRemoteAllowedInLocal)
        #expect(controller.effectiveRemoteHost() == nil)
        #expect(defaults.bool(forKey: DataPolicy.allowRemoteInLocalPreferenceKey) == false)

        // Audit entries recorded with zero cloud outbound
        let entries = await auditStore.list(filter: .all, limit: 10)
        #expect(entries.count >= 2)
        #expect(entries.allSatisfy { $0.outbound != .cloud })
    }
}
