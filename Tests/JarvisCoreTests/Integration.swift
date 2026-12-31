import AppKit
import Testing
@testable import JarvisCore

@Test func uncertainty() {
    #expect(!Utterance(text: "暂停一下", scores: []).clear)
    #expect(!Utterance(text: "暂停一下", scores: [0.3, 1, 1, 1, 1]).clear)
    #expect(!Utterance(text: "暂停一下", scores: [0.6, 0.7]).clear)
}

@Test @MainActor func mediaKeyEvents() throws {
    for (tool,key) in [(Tool.play,16),(.pause,16),(.nextTrack,17),(.previousTrack,18)] {
        for pressed in [true,false] {
            let event = try Media.event(tool,down:pressed)
            #expect(event.type == .systemDefined)
            #expect(event.subtype.rawValue == 8)
            #expect(event.data1 == (key << 16) | (pressed ? 0xa00 : 0xb00))
            #expect(event.cgEvent != nil)
        }
    }
    #expect(throws: Problem.self) { try Media.event(.seek,down:true) }
    #expect(Media.player("com.tencent.tenvideo"))
    #expect(!Media.player("com.apple.Terminal"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_FIXTURES"] != nil))
@MainActor func mediaSpeech() async throws {
    let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["JARVIS_FIXTURES"]))
    for line in ["继续播放","暂停一下","快进三十秒","倒退十秒","先别暂停"] {
        let audio = try Data(contentsOf: folder.appending(path: line + ".pcm"))
        let utterance = try await Mandarin.hear(audio)
        #expect(utterance.clear)
        #expect(Command.parse(utterance.text)?.call == Command.parse(line)?.call)
    }
}
