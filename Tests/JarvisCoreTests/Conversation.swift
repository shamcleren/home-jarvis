import Foundation
import Testing
@testable import JarvisLink
import JarvisCore

@Test func wakeAndFollow() throws {
    #expect(ConversationGate.decide("电视里说贾维斯打开音乐",following:false) == .ignore)
    #expect(ConversationGate.decide("打开音乐",following:false) == .ignore)
    #expect(ConversationGate.decide("你好，贾维斯！",following:false) == .awake)
    #expect(ConversationGate.decide("贾维斯，在吗？",following:false) == .awake)
    #expect(ConversationGate.decide("Hey Jarvis, 先别暂停。",following:false) == .send("先别暂停"))
    #expect(ConversationGate.decide("那厨房呢？",following:true) == .send("那厨房呢"))
    #expect(ConversationGate.decide("谢谢",following:true) == .sleep)
    #expect(ConversationGate.decide("贾维斯，停止监听",following:false) == .stop)
    let encoded = try JSONEncoder().encode(Request.conversation("那厨房呢"))
    guard case .conversation("那厨房呢") = try JSONDecoder().decode(Request.self,from:encoded)
    else { Issue.record("丢失追问") ; return }
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["JARVIS_FIXTURES"] != nil))
func spokenWakePhrase() async throws {
    let folder = URL(filePath:try #require(ProcessInfo.processInfo.environment["JARVIS_FIXTURES"]))
    let speech = try await Mandarin.hear(Data(contentsOf:folder.appending(path:"贾维斯客厅灯开着吗.pcm")))
    guard case .send(let question) = ConversationGate.decide(speech.text,following:false) else {
        Issue.record("未识别唤醒语音 \(speech.text)"); return
    }
    #expect(question.contains("客厅"))
}
