import Testing
@testable import JarvisCore

@Test func exactCommands() {
    #expect(Command.parse(" 暂停一下。") == .pause)
    #expect(Command.parse("继续播放！") == .resume)
    #expect(Command.parse("快进 30 秒") == .forward30)
    #expect(Command.parse("快进三十秒") == .forward30)
    #expect(Command.parse("倒退 10秒。") == .back10)
    #expect(Command.parse("倒退十秒") == .back10)
}

@Test(arguments: [
    "", "先别暂停", "不要暂停一下", "他说暂停一下", "暂停一下？", "继续",
    "先别暂停", "不要暂停", "别动", "不要快进五秒", "别恢复播放", "暂停一下继续播放", "暂停一下。继续播放", "快进-1秒", "快进3.0秒", "暂停\n播放", "快进0秒", "快进3601秒",
    "快进三十秒以后", "倒退十几秒", "快进三秒再倒退十秒", "关机", "open /", "暂停一下\u{0}"
])
func unrecognized(_ text: String) {
    #expect(Command.parse(text) == nil)
}

@Test func mediaTranslation() {
    #expect(Command.parse("下一首")?.call == .init(.nextTrack))
    #expect(Command.parse("上一曲")?.call == .init(.previousTrack))
    #expect(Command.parse("先别切下一首") == nil)
    #expect(Command.parse("倒退30秒")?.call == .init(.seek,value:-30))
    #expect(Command.parse("前进三十秒")?.call == .init(.seek,value:30))
    #expect(Command.parse("暂停")?.call == .init(.pause))
    #expect(Command.parse("继续播放")?.call == .init(.play))
}

@Test func spokenCommands() {
    for text in ["暂停", "停一下", "先暂停。"] { #expect(Command.parse(text) == .pause) }
    for text in ["播放", "恢复播放"] { #expect(Command.parse(text) == .resume) }
    #expect(Command.parse("快进十秒") == .seek(10))
    #expect(Command.parse("前进 15 秒。") == .seek(15))
    #expect(Command.parse("倒退一百秒") == .seek(-100))
    #expect(Command.parse("后退两秒") == .seek(-2))
    #expect(Command.parse("前进二十五秒！") == .seek(25))
    #expect(Command.parse("倒退5秒") == .seek(-5))
}
