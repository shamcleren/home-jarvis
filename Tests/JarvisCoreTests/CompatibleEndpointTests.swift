import Foundation
import Testing
@testable import JarvisCore

@Suite struct CompatibleEndpointTests {
    @Test(arguments: ["http://127.0.0.1:11434", "http://127.0.0.1:11434/v1/"])
    func localServiceSupportsKeylessChatAndDiscovery(address: String) async throws {
        let endpoint = try CompatibleEndpoint(address)
        let names = try await endpoint.ollamaModels { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/api/tags")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(#"{"models":[{"name":"qwen:4b"},{"name":"alpha"}]}"#.utf8), 200)
        }
        #expect(names == ["alpha", "qwen:4b"])
        let brain = try CompatibleBrain(endpoint: endpoint, model: "qwen:4b") { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(), 200)
        }
        _ = try await brain.postChat(Data())
    }

    @Test(arguments: [
        "http://example.org/v1", "http://localhost.example.org", "file:///tmp/model",
        "https://user:key@example.org/v1", "https://example.org/v1?token=test",
        "https://example.org/v1#token", "http://localhost:65536", "https://example.org/../v1",
        "https://example.org/v1/chat/completions"
    ])
    func rejectsInvalidBaseAddress(_ address: String) {
        #expect(throws: Problem.self) { try CompatibleEndpoint(address) }
    }

    @Test func customServiceKeepsItsOwnPathAndCredential() async throws {
        let endpoint = try CompatibleEndpoint("https://example.org/team/v1/")
        let other = try CompatibleEndpoint("https://example.org/other/v1")
        #expect(endpoint.keychainService != other.keychainService)
        let brain = try CompatibleBrain(endpoint: endpoint, model: "example", key: "fixture") { request in
            #expect(request.url?.absoluteString == "https://example.org/team/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            return (Data("private response".utf8), 401)
        }
        do {
            _ = try await brain.postChat(Data())
            Issue.record("服务拒绝访问时不应返回内容")
        } catch {
            #expect(error.localizedDescription.contains("401"))
            #expect(!error.localizedDescription.contains("private response"))
        }
    }

    @Test func discoveryRejectsRemoteAndMalformedCatalogs() async throws {
        let remote = try CompatibleEndpoint("https://example.org/v1")
        await #expect(throws: Problem.self) {
            try await remote.ollamaModels { _ in
                Issue.record("不得向远程服务探测 Ollama")
                return (Data(), 200)
            }
        }
        let local = try CompatibleEndpoint("http://localhost:11434")
        await #expect(throws: Problem.self) {
            try await local.ollamaModels { _ in (Data("{}".utf8), 200) }
        }
    }
}
