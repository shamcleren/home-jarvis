import AVFoundation
import Foundation
import Testing
@testable import JarvisLink
@testable import HomeJarvis

@Test func microphoneResamplesWithoutDuplicateFrames() throws {
    let source = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let input = try #require(AVAudioPCMBuffer(pcmFormat:source,frameCapacity:1920))
    input.frameLength = 1920
    let channels = try #require(input.floatChannelData)
    for i in 0..<1920 {
        let sample = Float(sin(Double(i) * 2 * Double.pi * 400 / 48000)) * 0.25
        channels[0][i] = sample
        channels[1][i] = sample
    }
    let clip = try #require(AudioClip(source))
    #expect(clip.finish() == nil)
    var accumulated = Data()
    for _ in 0..<25 {
        clip.append(input)
        accumulated.append(clip.drain())
        #expect(clip.drain().isEmpty)
    }
    #expect((31600...32100).contains(accumulated.count))
    #expect(accumulated.contains { $0 != 0 })
    #expect(clip.finish() == accumulated)
    for _ in 0..<300 { clip.append(input) }
    #expect(clip.finish() == nil)
}

@Test @MainActor func microphoneStopsCleanlyWithoutInput() async {
    let controller = Controller()
    let voice = controller.microphone
    voice.cancel()
    #expect(!voice.recording && !voice.preparing)
    if AVCaptureDevice.default(for:.audio) == nil {
        await voice.start(controller)
        #expect(voice.hint.contains("未找到麦克风"))
        #expect(!controller.busy && !voice.recording && !voice.preparing)
    }
}

@Test @MainActor func handsFreeNoMicrophone() async throws {
    guard AVCaptureDevice.default(for:.audio) == nil else { return }
    let session = HandsFree()
    await session.start { _ in Issue.record("没有输入设备时不应发出指令") }
    #expect(!session.enabled && !session.listening && !session.waiting)
    #expect(session.hint.contains("未检测到麦克风"))
}
