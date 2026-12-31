import Foundation
import Testing
@testable import HomeJarvis
@testable import JarvisCore

private func request(_ json: String, key: String = "demo", extra: String = "") -> Data {
    Data(("POST /command HTTP/1.1\r\nHost: example.local\r\n" +
          "x-jarvis-token: \(key)\r\nContent-Type: application/json; charset=utf-8\r\n" +
          extra + "Content-Length: \(json.utf8.count)\r\n\r\n" + json).utf8)
}

@Test func shortcutHTTP() {
    let json = #"{"text":"快进 三十秒。"}"#
    let bytes = request(json)
    for count in 0..<bytes.count {
        #expect(ShortcutRequest.parse(bytes.prefix(count), token: "demo") == .incomplete)
    }
    #expect(ShortcutRequest.parse(bytes, token: "demo") == .command("快进 三十秒。"))
    #expect(ShortcutRequest.parse(request(json, key: "old"), token: "demo") == .reject(401))
    #expect(ShortcutRequest.parse(request("{}"), token: "demo") == .reject(400))
    #expect(ShortcutRequest.parse(request(json, extra: "Content-Length: 0\r\n"), token: "demo") == .reject(400))
    #expect(ShortcutRequest.parse(request(json, extra: "Transfer-Encoding: chunked\r\n"), token: "demo") == .reject(400))
    #expect(ShortcutRequest.parse(request(String(repeating: "a", count: 2049)), token: "demo") == .reject(413))
    #expect(ShortcutRequest.parse(Data("GET /command HTTP/1.1\r\n\r\n".utf8), token: "demo") == .reject(404))
}

@Test @MainActor func shortcutIsMediaOnly() async {
    var sent = [ToolCall]()
    let model = Controller { step,_ in
        sent.append(step)
        return "测试媒体键"
    }
    model.desktopEnabled = true
    for text in ["先别暂停", "不要暂停", "别动", "打开不存在的测试应用", "输入内容", "按回车"] {
        let reply = await model.shortcutCommand(text)
        #expect(reply.contains("Mac 收到「" + text + "」"))
        #expect(reply.contains("保持不变"))
        #expect(model.pending == nil)
        #expect(model.target == nil)
    }
    let empty = await model.shortcutCommand("")
    #expect(empty.contains("（空）") && empty.contains("没有听清"))
    #expect(sent.isEmpty)
    let result = await model.shortcutCommand("播放")
    #expect(result.contains("收到「播放」") && result.contains("测试媒体键"))
    #expect(sent == [.init(.play)])
    model.busy = true
    let busy = await model.shortcutCommand("暂停")
    #expect(sent == [.init(.play)])
    #expect(busy.contains("收到「暂停」") && busy.contains("正在处理"))
}

@Test func confidenceFeedback() {
    let unclear = Utterance(text: "停一下", scores: [0.50, 1])
    #expect(!unclear.clear)
    #expect(unclear.confidenceSummary.contains("0.500"))
    #expect(unclear.confidenceSummary.contains("0.750"))
    #expect(unclear.confidenceSummary.contains("0.55"))
    #expect(unclear.confidenceSummary.contains("0.85"))
}
