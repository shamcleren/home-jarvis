import AppKit
import Testing
@testable import HomeJarvis
import JarvisCore

@Test @MainActor func menuBarTemplateFitsRetinaCanvas() throws {
    let icon = MenuBarIcon.image
    #expect(icon.isTemplate)
    #expect(icon.size == NSSize(width: 20, height: 20))
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                              isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.size = icon.size
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    icon.draw(in: NSRect(origin: .zero, size: icon.size))
    NSGraphicsContext.restoreGraphicsState()

    // 19 pt of ink, with one clear pixel on each side and a solid central bar.
    let rows = (0..<40).filter { (bitmap.colorAt(x: 20, y: $0)?.alphaComponent ?? 0) > 0.5 }
    #expect(rows.first == 1)
    #expect(rows.last == 38)
    #expect(rows.contains(20))
    #expect(!rows.contains(5))
}

@Test func consoleDistinguishesPermissionsFromActiveRoutes() {
    #expect(ConsoleCopy.boundary(.local, allowLAN: false) == "仅本地")
    #expect(ConsoleCopy.boundary(.local, allowLAN: true).contains("局域网"))
    #expect(ConsoleCopy.boundary(.hybrid, allowLAN: true) == "混合")
    #expect(ConsoleCopy.boundary(.realtime, allowLAN: false).contains("允许"))
    #expect(ConsoleCopy.voice(realtime: false, connected: false, asr: .apple, tts: .loopback) == "识别：系统 · 播报：本机")
    #expect(ConsoleCopy.voice(realtime: false, connected: false, asr: .lan, tts: .unconfigured) == "识别：局域网 · 播报：待配置")
    #expect(ConsoleCopy.voice(realtime: true, connected: false, asr: .apple, tts: .apple) == "实时语音 · 未连接")
    #expect(ConsoleCopy.voice(realtime: true, connected: true, asr: .apple, tts: .apple) == "实时语音 · 已连接")
}

@Test func consoleDescribesListenerWithoutClaimingPhoneConnection() {
    #expect(ConsoleCopy.listener(listening: false, remote: false, status: "等待家庭网络") == "中枢 · 等待家庭网络")
    #expect(ConsoleCopy.listener(listening: true, remote: false, status: "在线") == "中枢监听中 · 局域网")
    #expect(ConsoleCopy.listener(listening: true, remote: true, status: "在线") == "中枢监听中 · 远程备选")
}

@Test func consoleClassifiesSpeechServicesWithoutProbing() throws {
    typealias Source = LocalVoicePipeline.Source
    #expect(Source.service(try SpeechServiceEndpoint("http://127.0.0.1:8080")) == .loopback)
    #expect(Source.service(try SpeechServiceEndpoint("https://speech.local")) == .lan)
    #expect(Source.service(try SpeechServiceEndpoint("https://speech.example.com")) == .external)
}
