import AppKit
import Testing
@testable import JarvisCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_VISION"] == "1"))
@MainActor func visualGrounding() async throws {
    let server = ModelServer()
    try await server.start()
    defer { server.stop() }
    let rects = [
        "搜索框": CGRect(x: 280, y: 34, width: 440, height: 62),
        "播放": CGRect(x: 60, y: 390, width: 180, height: 70),
        "发送": CGRect(x: 765, y: 515, width: 180, height: 60)
    ]
    let image = NSImage(size: .init(width: 1000, height: 600), flipped: true) { bounds in
        NSColor.darkGray.setFill()
        bounds.fill()
        for (title, rect) in rects {
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
            let label = NSAttributedString(string: title == "搜索框" ? "搜索片名" : title,
                attributes: [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black])
            label.draw(at: .init(x: rect.midX - label.size().width/2, y: rect.midY - label.size().height/2))
        }
        return true
    }
    let tiff = try #require(image.tiffRepresentation)
    let bitmap = try #require(NSBitmapImageRep(data: tiff))
    let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
    for title in rects.keys.sorted() {
        let start = ContinuousClock.now
        let point = try await LocalVision.locate(title, jpeg: jpeg)
        print("LocalVision", title, point, start.duration(to: .now))
        #expect(rects[title]!.contains(CGPoint(x: point.x*1000, y: point.y*600)))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_TENCENT"] == "1"))
@MainActor func tencentPreview() async throws {
    let server = ModelServer()
    try await server.start()
    defer { server.stop() }
    _ = NSApplication.shared
    let app = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.tenvideo").first)
    for _ in 0..<3 {
        let t = ContinuousClock.now
        let action = try await Desktop.propose([.click("顶部搜索框")], in: app)
        let location = try #require(action.point)
        print("Tencent", action.frame.window.frame.size, location, t.duration(to: .now))
        #expect((0.32...0.68).contains(location.x))
        #expect((0.01...0.08).contains(location.y))
    }
}
