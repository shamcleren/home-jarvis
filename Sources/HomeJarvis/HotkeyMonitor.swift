import AppKit
import Carbon.HIToolbox
import Foundation
import JarvisCore

/// Global Carbon hotkey (`Option + Space`) for toggling the floating bar, plus Esc / double-Esc emergency stop.
@MainActor final class HotkeyMonitor {
    var onToggleFloatingBar: (() -> Void)?
    var onEscapePressed: ((Bool) -> Void)? // isDoubleEscape

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastEscapeTime: TimeInterval = 0

    private static let signature: OSType = 0x484A_5256 // 'HJRV'
    private static let toggleBarID: UInt32 = 1

    func start() {
        stop()
        guard JarvisStorage.allowsLiveGUISideEffects() else { return }
        installToggleShortcut()
        installEscapeMonitors()
    }

    func stop() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        if let mon = globalKeyMonitor {
            NSEvent.removeMonitor(mon)
            globalKeyMonitor = nil
        }
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
    }

    private func installToggleShortcut() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr, hotKeyID.id == HotkeyMonitor.toggleBarID else { return noErr }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in monitor.onToggleFloatingBar?() }
                return noErr
            },
            1,
            &spec,
            selfPtr,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: Self.toggleBarID)
        let reg = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if reg == noErr { hotKeyRef = ref }
    }

    private func installEscapeMonitors() {
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return }
            Task { @MainActor [weak self] in self?.handleEscape() }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return event }
            Task { @MainActor [weak self] in self?.handleEscape() }
            return event
        }
    }

    private func handleEscape() {
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = (now - lastEscapeTime) <= 0.45
        lastEscapeTime = isDouble ? 0 : now
        onEscapePressed?(isDouble)
    }
}
