// Adapted from MiG-NJU/MiniSkydive b7c2c19 under Apache-2.0.
// HomeJarvis modifications: native iPhone session, local permissions and Chinese controls.
import AppKit
import Combine
import JarvisCore
import MiniSkydiveKit
import SwiftUI

/// Borderless, draggable, non-activating floating NSPanel hosting the MiniSkydive Companion Bar.
final class FloatingBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        sharingType = .readOnly
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
}

@MainActor final class Companion {
    private static let floatingBarOriginKey = "jarvis.floatingBarOrigin"
    private static let collapsedBarSize = NSSize(width:596,height:86)
    private let vm: MiniSkydiveViewModel
    private var floatingPanel: FloatingBarPanel?
    private var floatingBarOrigin: NSPoint?
    private let hotkeys = GlobalHotkeyMonitor()
    private var movie:Task<Void,Never>?
    private var cancellables = Set<AnyCancellable>()

    init(_ controller: Controller) {
        vm = MiniSkydiveViewModel(controller)
        setupFloatingPanel()
        vm.overlay.floatingBarWindow = floatingPanel
        vm.overlay.install()
        vm.overlay.setVisibleToCapture(false)
        vm.overlay.model.$drawModeActive.receive(on:DispatchQueue.main).sink { [weak self] drawing in
            self?.floatingPanel?.level = drawing ? NSWindow.Level(rawValue:NSWindow.Level.screenSaver.rawValue+1) : .floating
        }.store(in:&cancellables)
        NotificationCenter.default.publisher(for:NSApplication.didChangeScreenParametersNotification)
            .receive(on:DispatchQueue.main).sink { [weak self] _ in self?.fitFloatingPanelToDisplays() }.store(in:&cancellables)
        hotkeys.onToggleFloatingBar = { [weak self] in self?.toggle() }
        hotkeys.onToggleDrawMode = { [weak self] in self?.vm.overlay.toggleDrawMode() }
        hotkeys.onEscapePressed = { [weak self] double in
            guard let self else { return }
            if vm.overlay.handlesEscape {
                vm.overlay.setDrawMode(false)
                vm.overlay.clearInk()
            }
            if double || vm.controller.busy || vm.controller.pending != nil || vm.isSpeaking || vm.controller.talk.speaking { vm.stopCurrentTask() }
            else { vm.dismissBubble() }
        }
        controller.onMovieFullScreen = { [weak self] app in self?.hideForMovie(app) }
        hotkeys.start()
    }

    // Respect a manually hidden bar. Explicitly showing it cancels auto-restoration.
    private func hideForMovie(_ app:NSRunningApplication) {
        guard floatingPanel?.isVisible == true, !vm.overlay.model.drawModeActive else { return }
        movie?.cancel()
        floatingPanel?.orderOut(nil)
        movie = Task { [weak self] in
            repeat {
                do { try await Task.sleep(for:.milliseconds(800)) } catch { return }
            } while !app.isTerminated && app.isActive && Media.fullScreen(app) == true
            guard !Task.isCancelled else { return }
            self?.showFloatingPanel()
        }
    }

    func show(focus:Bool) { showFloatingPanel(focus:focus) }
    func toggle() {
        toggleFloatingPanel(focus:true)
        UserDefaults.standard.set(floatingPanel?.isVisible == true,forKey:"jarvis.bar")
    }
    func stop() { movie?.cancel(); hotkeys.stop(); vm.stopCurrentTask() }
    private func setupFloatingPanel() {
        let size = Self.collapsedBarSize
        let saved = UserDefaults.standard.string(forKey: Self.floatingBarOriginKey).map(NSPointFromString)
        let rect = NSRect(origin: fittedOrigin(saved, size: size), size: size)
        floatingBarOrigin = rect.origin
        let panel = FloatingBarPanel(contentRect: rect)

        let contentView = FloatingCompanionView(
            vm: vm,
            openSettings: { [weak self] in self?.vm.controller.openSettings() },
            openHistory: { [weak self] in self?.vm.controller.showConsole?() },
            closeBar: { [weak self] in self?.toggle() },
            onHeightChange: { [weak self] newHeight in
                self?.resizeFloatingPanel(toHeight: newHeight)
            },
            onMove: { [weak self] origin in self?.saveFloatingBarOrigin(origin) }
        )
        let hostView = NSHostingView(rootView: contentView)
        hostView.frame = NSRect(origin: .zero, size: rect.size)
        hostView.autoresizingMask = [.width, .height]
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostView
        panel.setFrame(rect, display: true)
        self.floatingPanel = panel
    }

    private func saveFloatingBarOrigin(_ origin: NSPoint) {
        let fitted = fittedOrigin(origin, size: Self.collapsedBarSize)
        floatingBarOrigin = fitted
        UserDefaults.standard.set(NSStringFromPoint(fitted), forKey: Self.floatingBarOriginKey)
        fitFloatingPanelToDisplays()
    }

    private func fittedOrigin(_ origin: NSPoint?, size: NSSize) -> NSPoint {
        let primary = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return FloatingBarPlacement.origin(
            for: origin, size: size, primary: primary, displays: NSScreen.screens.map(\.visibleFrame),
            anchorSize: Self.collapsedBarSize
        )
    }

    private func fitFloatingPanelToDisplays() {
        guard let panel = floatingPanel else { return }
        let frame = panel.frame
        let anchor = fittedOrigin(floatingBarOrigin ?? frame.origin, size: Self.collapsedBarSize)
        floatingBarOrigin = anchor
        let origin = fittedOrigin(anchor, size: frame.size)
        if origin != frame.origin { panel.setFrameOrigin(origin) }
    }

    private func resizeFloatingPanel(toHeight targetHeight: CGFloat) {
        guard let panel = floatingPanel else { return }
        let clamped = max(82, min(680, ceil(targetHeight)))
        var frame = panel.frame
        let widthChanged = abs(frame.size.width - Self.collapsedBarSize.width) > 1
        guard widthChanged || abs(frame.size.height - clamped) > 1 else { return }
        // Let drawers grow above the saved bar position, while keeping them on-screen.
        frame.size.width = Self.collapsedBarSize.width
        frame.size.height = clamped
        frame.origin = fittedOrigin(floatingBarOrigin ?? frame.origin, size: frame.size)
        panel.setFrame(frame, display: true, animate: false)
    }

    func showFloatingPanel(focus: Bool = false) {
        movie?.cancel()
        movie = nil
        guard let panel = floatingPanel else { return }
        panel.orderFrontRegardless()
        if focus {
            panel.makeKey()
        }
    }

    func toggleFloatingPanel(focus: Bool = false) {
        guard let panel = floatingPanel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showFloatingPanel(focus: focus)
        }
    }

}
