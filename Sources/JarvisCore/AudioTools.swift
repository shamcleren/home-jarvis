import AudioToolbox
import CoreAudio
import Foundation

@MainActor
public enum SystemAudio {
    private static func read<T>(_ device: AudioObjectID, _ property: AudioObjectPropertySelector,
                                _ initial: T, global: Bool = false) -> T? where T: BitwiseCopyable {
        var address = AudioObjectPropertyAddress(mSelector: property,
            mScope: global ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var result = initial
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private static func write<T: BitwiseCopyable>(_ device: AudioObjectID, _ property: AudioObjectPropertySelector,
                                                 _ value: T) throws {
        var address = AudioObjectPropertyAddress(mSelector: property, mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var enabled = DarwinBoolean(false)
        var data = value
        guard AudioObjectIsPropertySettable(device, &address, &enabled) == noErr, enabled.boolValue,
              AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<T>.size), &data) == noErr
        else { throw Problem.message("当前输出无法由 Mac 调节。HDMI 输出请使用电视或音响遥控器") }
    }

    public static func perform(_ step: ToolCall) throws -> String {
        guard step.valid, let device = read(AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0), global:true), device != 0
        else { throw Problem.message("找不到可用音频输出或参数错误") }
        let level = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        let mute = kAudioDevicePropertyMute
        switch step.action {
        case .systemVolume, .adjustSystemVolume:
            try JarvisStorage.requireLiveGUISideEffects("SystemAudio.\(step.action.rawValue)")
            guard let old = read(device, level, Float32(0)) else {
                throw Problem.message("当前输出不支持系统音量。HDMI 输出请使用电视或音响遥控器")
            }
            let change = Float32(step.value) / 100
            let next = step.action == .systemVolume ? change : old + change
            try write(device, level, min(1, max(0, next)))
        case .muteSystem, .unmuteSystem:
            try JarvisStorage.requireLiveGUISideEffects("SystemAudio.\(step.action.rawValue)")
            try write(device, mute, UInt32(step.action == .muteSystem ? 1 : 0))
        case .systemStatus: break
        default: throw Problem.message("非系统音量动作")
        }
        let volume: String = read(device, level, Float32(0)).map { String(format:"%.0f%%", $0 * 100) } ?? "不可读"
        let muted: String = read(device, mute, UInt32(0)).map { $0 == 0 ? "未静音" : "已静音" } ?? "静音状态不可读"
        if volume == "不可读" && muted == "静音状态不可读" { return "系统音量与静音不可读。HDMI 输出请使用电视或音响遥控器" }
        return "系统音量 \(volume) · \(muted)"
    }
}
