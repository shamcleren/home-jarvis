import Testing
import Foundation
import JarvisLink

@MainActor @Test(.timeLimit(.minutes(1))) func encryptedRoundTrip() async throws {
    let server = Remote(), phone = Client()
    defer { server.stop() }
    var pairing: Pairing?
    var received = 0
    let pcm = Data(repeating: 23, count: 384000)
    try server.start(host: "127.0.0.1") { pairing = $0 } handle: { request in
        received += 1
        guard case .audio(let actual) = request, actual == pcm else { return Feedback("错误") }
        return Feedback("收到")
    }
    for _ in 0..<50 where pairing == nil { try await Task.sleep(for: .milliseconds(50)) }
    let pair = try #require(pairing)
    let reply = await withCheckedContinuation { c in
        phone.send(.audio(pcm), to: pair) { c.resume(returning: $0) }
    }
    #expect(reply?.message == "收到")
    let wrong = Pairing(host: pair.host, port: pair.port, key: Data(repeating: 0, count: 32))
    let rejected = await withCheckedContinuation { c in
        phone.send(.audio(pcm), to: wrong) { c.resume(returning: $0) }
    }
    #expect(rejected == nil)
    #expect(received == 1)
}
