import AppKit
import Combine
import JarvisCore
import JarvisLink
import SwiftUI

/// Screen-safe anchor placement for HomeJarvis's non-intrusive top-edge command palette and corner status pill.
enum PalettePlacement {
    /// Places the expanded command palette near the top center of the active screen, just beneath the menu bar.
    static func topCenterOrigin(size: CGSize, in visibleFrame: CGRect, topInset: CGFloat = 14) -> CGPoint {
        CGPoint(
            x: max(visibleFrame.minX, visibleFrame.midX - size.width / 2),
            y: max(visibleFrame.minY, visibleFrame.maxY - size.height - topInset)
        )
    }

    /// Places the collapsed corner pill or non-blocking reply toast at the top-right safe corner.
    static func topRightOrigin(size: CGSize, in visibleFrame: CGRect, inset: CGFloat = 14) -> CGPoint {
        CGPoint(
            x: max(visibleFrame.minX, visibleFrame.maxX - size.width - inset),
            y: max(visibleFrame.minY, visibleFrame.maxY - size.height - inset)
        )
    }

    /// Clamps a user-dragged origin onto the display with the greatest overlap, falling back to top-right safe corner.
    static func clampedOrigin(
        for savedOrigin: CGPoint?,
        size: CGSize,
        primary: CGRect,
        displays: [CGRect],
        anchorSize: CGSize? = nil
    ) -> CGPoint {
        guard let savedOrigin, savedOrigin.x.isFinite, savedOrigin.y.isFinite else {
            return topRightOrigin(size: size, in: primary)
        }
        let rect = CGRect(origin: savedOrigin, size: anchorSize ?? size)
        let target = displays.compactMap { bounds -> (CGRect, CGFloat)? in
            let overlap = bounds.intersection(rect)
            guard !overlap.isNull, !overlap.isEmpty else { return nil }
            return (bounds, overlap.width * overlap.height)
        }.max { $0.1 < $1.1 }?.0

        guard let display = target else { return topRightOrigin(size: size, in: primary) }
        return CGPoint(
            x: min(max(savedOrigin.x, display.minX + 8), max(display.minX + 8, display.maxX - size.width - 8)),
            y: min(max(savedOrigin.y, display.minY + 8), max(display.minY + 8, display.maxY - size.height - 8))
        )
    }
}

struct PaletteNotice: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isTranscript: Bool
    let isFinal: Bool
    let usesScreenCaption: Bool
}

@MainActor final class QuickPaletteModel: ObservableObject {
    let controller: Controller
    let overlay = ScreenOverlay()
    private let speech = MacSpeech()
    private var noticeDismissWork: DispatchWorkItem?

    @Published var draftText = ""
    @Published var notice: PaletteNotice?
    @Published private(set) var isSpeaking = false
    @Published var isExpanded = false
    @Published var pinned = UserDefaults.standard.bool(forKey: "jarvis.palettePinned") {
        didSet { UserDefaults.standard.set(pinned, forKey: "jarvis.palettePinned") }
    }
    @Published private(set) var ttsEnabled = UserDefaults.standard.bool(forKey: "jarvis.tts")
    @Published var captionsEnabled = UserDefaults.standard.bool(forKey: "jarvis.captions") {
        didSet { UserDefaults.standard.set(captionsEnabled, forKey: "jarvis.captions") }
    }

    var onNoticeChanged: ((PaletteNotice?) -> Void)?
    var onSubmitted: (() -> Void)?

    var liveEnabled: Bool { controller.pairing != nil }

    init(_ controller: Controller) {
        self.controller = controller
        speech.onSpeakingChanged = { [weak self] speaking in
            self?.isSpeaking = speaking
        }
        controller.onFeedback = { [weak self] in self?.receive($0) }
        controller.onClick = { [weak self] point in
            self?.overlay.showClickRipple(at: point)
        }
    }

    func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 240, controller.pending == nil else { return }
        draftText = ""
        onSubmitted?()
        Task { await controller.steer(text) }
    }

    func stopCurrentTask() {
        speech.stop()
        overlay.hideAll()
        controller.interrupt()
    }

    func toggleTTS() {
        ttsEnabled.toggle()
        if !ttsEnabled { speech.stop() }
        UserDefaults.standard.set(ttsEnabled, forKey: "jarvis.tts")
    }

    func toggleCaptions() {
        captionsEnabled.toggle()
        if !captionsEnabled { overlay.hideAll() }
    }

    func dismissNotice() {
        noticeDismissWork?.cancel()
        notice = nil
        onNoticeChanged?(nil)
    }

    private func receive(_ event: Feedback) {
        let inFlight = event.inProgress == true
        if inFlight && speech.isSpeaking { speech.stop() }
        let request = controller.history.turns.last?.request
        let reply = event.answer ?? event.message
        let last = event.actions?.last
        let lines = [
            request.map { "我  " + $0 },
            last == reply ? nil : last,
            inFlight ? reply : "Jarvis  " + reply
        ].compactMap { $0 }

        let useCaption = !inFlight && captionsEnabled && event.pending == nil
        if useCaption { overlay.showCaption(reply) }
        if !controller.handsFreeTurn && !controller.realtimePhoneTurn && !inFlight && ttsEnabled && event.pending == nil && event.warning != true {
            speech.speak(reply)
        }
        presentNotice(
            PaletteNotice(text: lines.joined(separator: "\n"), isTranscript: inFlight, isFinal: !inFlight, usesScreenCaption: useCaption),
            autoDismissAfter: inFlight ? nil : 7
        )
    }

    private func presentNotice(_ next: PaletteNotice, autoDismissAfter seconds: Double?) {
        noticeDismissWork?.cancel()
        notice = next
        onNoticeChanged?(next)
        if let seconds {
            let work = DispatchWorkItem { [weak self] in
                if self?.notice?.id == next.id {
                    self?.notice = nil
                    self?.onNoticeChanged?(nil)
                }
            }
            noticeDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }
}

/// Non-activating borderless panel that stays invisible to screen capture so it never interferes with vision tasks.
final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect, ignoresMouse: Bool = false) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        sharingType = .none // Invisible to screenshots & vision capture
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = ignoresMouse
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
}

/// Coordinates HomeJarvis's zero-occlusion command palette:
/// - Hidden by default (lives in MenuBarExtra, 0px screen occlusion).
/// - `Option + Space` opens a clean top-center Spotlight-style input bar that auto-dismisses on focus loss or submit.
/// - Replies appear in a click-through top-right toast that never blocks clicks on foreground apps.
/// - Optional "Pin" mode docks as a tiny top-right status pill that auto-hides during fullscreen or screen inspection.
@MainActor final class Companion: NSObject, NSWindowDelegate {
    private static let expandedSize = NSSize(width: 520, height: 64)
    private static let pillSize = NSSize(width: 108, height: 34)
    private static let toastWidth: CGFloat = 340

    private let vm: QuickPaletteModel
    private var inputPanel: PalettePanel?
    private var pillPanel: PalettePanel?
    private var toastPanel: PalettePanel?
    private let hotkeys = HotkeyMonitor()
    private var movieTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(_ controller: Controller) {
        vm = QuickPaletteModel(controller)
        super.init()
        setupPanels()

        vm.onSubmitted = { [weak self] in
            // Auto-hide input after submitting so foreground apps are never blocked.
            self?.collapseInput()
        }
        vm.onNoticeChanged = { [weak self] notice in
            self?.updateToast(notice)
        }

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.repositionAll() }
            .store(in: &cancellables)

        hotkeys.onToggleFloatingBar = { [weak self] in self?.toggle() }
        hotkeys.onEscapePressed = { [weak self] double in
            guard let self else { return }
            if self.vm.isExpanded {
                self.collapseInput()
                if double || self.vm.controller.busy { self.vm.stopCurrentTask() }
                return
            }
            if double || self.vm.controller.busy || self.vm.controller.pending != nil || self.vm.isSpeaking || self.vm.controller.talk.speaking {
                self.vm.stopCurrentTask()
            } else {
                self.vm.overlay.hideAll()
                self.vm.dismissNotice()
            }
        }
        controller.onMovieFullScreen = { [weak self] app in self?.hideForMovie(app) }
        hotkeys.start()

        // Periodically hide pinned pill while screen-watching / desktop automation is running to guarantee zero occlusion.
        observationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { return }
                let watching = self.vm.controller.watch.name != nil
                if watching {
                    self.pillPanel?.orderOut(nil)
                } else if self.vm.pinned && !self.vm.isExpanded && self.movieTask == nil {
                    self.showPill()
                }
            }
        }
    }

    /// Shows the quick command input bar when explicitly summoned (or the tiny corner pill if pinned).
    func show(focus: Bool) {
        if focus {
            expandInput()
        } else if vm.pinned {
            showPill()
        }
    }

    func toggle() {
        if vm.isExpanded {
            collapseInput()
        } else {
            expandInput()
        }
    }

    func setPinned(_ pinned: Bool) {
        vm.pinned = pinned
        if pinned && !vm.isExpanded {
            showPill()
        } else {
            pillPanel?.orderOut(nil)
        }
    }

    func stop() {
        movieTask?.cancel()
        observationTask?.cancel()
        hotkeys.stop()
        inputPanel?.orderOut(nil)
        pillPanel?.orderOut(nil)
        toastPanel?.orderOut(nil)
        vm.stopCurrentTask()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Auto-hide the expanded input bar immediately when user clicks back into any foreground app.
        if (notification.object as? NSWindow) === inputPanel, vm.isExpanded {
            collapseInput()
        }
    }

    private func expandInput() {
        movieTask?.cancel()
        movieTask = nil
        pillPanel?.orderOut(nil)
        vm.isExpanded = true
        guard let panel = inputPanel else { return }
        let frame = NSRect(origin: PalettePlacement.topCenterOrigin(size: Self.expandedSize, in: activeVisibleFrame()), size: Self.expandedSize)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: false)
        panel.makeKey()
    }

    private func collapseInput() {
        vm.isExpanded = false
        inputPanel?.orderOut(nil)
        if vm.pinned && movieTask == nil && vm.controller.watch.name == nil {
            showPill()
        }
    }

    private func showPill() {
        guard let pill = pillPanel else { return }
        let frame = NSRect(origin: PalettePlacement.topRightOrigin(size: Self.pillSize, in: activeVisibleFrame()), size: Self.pillSize)
        pill.setFrame(frame, display: true)
        pill.orderFrontRegardless()
    }

    private func updateToast(_ notice: PaletteNotice?) {
        guard let notice, !notice.usesScreenCaption, vm.controller.watch.name == nil else {
            toastPanel?.orderOut(nil)
            return
        }
        guard let panel = toastPanel else { return }
        let visible = activeVisibleFrame()
        let topOffset: CGFloat = vm.pinned ? 56 : 16
        let view = NonBlockingToastView(notice: notice)
        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let fitting = host.fittingSize
        let size = NSSize(width: Self.toastWidth, height: max(48, min(180, ceil(fitting.height))))
        let origin = CGPoint(
            x: max(visible.minX + 12, visible.maxX - size.width - 14),
            y: max(visible.minY + 12, visible.maxY - size.height - topOffset)
        )
        panel.contentView = host
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    private func hideForMovie(_ app: NSRunningApplication) {
        movieTask?.cancel()
        inputPanel?.orderOut(nil)
        pillPanel?.orderOut(nil)
        toastPanel?.orderOut(nil)
        vm.isExpanded = false
        movieTask = Task { [weak self] in
            repeat {
                do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            } while !app.isTerminated && app.isActive && Media.fullScreen(app) == true
            guard !Task.isCancelled else { return }
            self?.movieTask = nil
            if self?.vm.pinned == true { self?.showPill() }
        }
    }

    private func setupPanels() {
        let visible = activeVisibleFrame()

        // 1. Top-center Spotlight-style command input bar (hidden until Option+Space)
        let inputRect = NSRect(origin: PalettePlacement.topCenterOrigin(size: Self.expandedSize, in: visible), size: Self.expandedSize)
        let input = PalettePanel(contentRect: inputRect, ignoresMouse: false)
        input.delegate = self
        let inputView = QuickCommandBarView(
            vm: vm,
            openSettings: { [weak self] in self?.collapseInput(); self?.vm.controller.openSettings() },
            openConsole: { [weak self] in self?.collapseInput(); self?.vm.controller.showConsole?() },
            togglePin: { [weak self] in
                guard let self else { return }
                self.setPinned(!self.vm.pinned)
            },
            dismiss: { [weak self] in self?.collapseInput() }
        )
        let inputHost = NSHostingView(rootView: inputView)
        inputHost.frame = NSRect(origin: .zero, size: inputRect.size)
        inputHost.autoresizingMask = [.width, .height]
        inputHost.wantsLayer = true
        inputHost.layer?.backgroundColor = NSColor.clear.cgColor
        input.contentView = inputHost
        inputPanel = input

        // 2. Optional tiny top-right status pill (only visible when user pins it)
        let pillRect = NSRect(origin: PalettePlacement.topRightOrigin(size: Self.pillSize, in: visible), size: Self.pillSize)
        let pill = PalettePanel(contentRect: pillRect, ignoresMouse: false)
        let pillHost = NSHostingView(rootView: CornerStatusPillView(vm: vm, expand: { [weak self] in self?.expandInput() }))
        pillHost.frame = NSRect(origin: .zero, size: pillRect.size)
        pillHost.autoresizingMask = [.width, .height]
        pillHost.wantsLayer = true
        pillHost.layer?.backgroundColor = NSColor.clear.cgColor
        pill.contentView = pillHost
        pillPanel = pill

        // 3. Click-through top-right response toast (never steals focus or blocks mouse clicks)
        let toastRect = NSRect(origin: PalettePlacement.topRightOrigin(size: NSSize(width: Self.toastWidth, height: 64), in: visible), size: NSSize(width: Self.toastWidth, height: 64))
        toastPanel = PalettePanel(contentRect: toastRect, ignoresMouse: true)
    }

    private func repositionAll() {
        let visible = activeVisibleFrame()
        if let input = inputPanel, input.isVisible {
            input.setFrameOrigin(PalettePlacement.topCenterOrigin(size: input.frame.size, in: visible))
        }
        if let pill = pillPanel, pill.isVisible {
            pill.setFrameOrigin(PalettePlacement.topRightOrigin(size: pill.frame.size, in: visible))
        }
    }

    private func activeVisibleFrame() -> CGRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

// MARK: - Original SwiftUI Views

private struct QuickCommandBarView: View {
    @ObservedObject var vm: QuickPaletteModel
    var openSettings: () -> Void
    var openConsole: () -> Void
    var togglePin: () -> Void
    var dismiss: () -> Void

    @FocusState private var focused: Bool

    private var status: (label: String, color: Color, busy: Bool) {
        if vm.controller.pending != nil { return ("待确认", .orange, true) }
        if vm.controller.realtimePhoneTurn { return ("实时语音", .cyan, true) }
        if vm.controller.busy { return ("执行中", .blue, true) }
        return vm.liveEnabled ? ("在线", .green, false) : ("本机", .secondary, false)
    }

    var body: some View {
        let s = status
        let hasText = !vm.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        HStack(spacing: 10) {
            Circle()
                .fill(s.color)
                .frame(width: 8, height: 8)
                .padding(.leading, 4)

            TextField(s.busy ? "输入改口指令，回车立即打断…" : "对 Jarvis 说点什么…（失焦自动隐藏）", text: $vm.draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($focused)
                .disabled(vm.controller.pending != nil)
                .onSubmit {
                    if hasText { vm.submitDraft() }
                }

            if s.busy {
                Button { vm.stopCurrentTask() } label: {
                    Text("停止")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.red.opacity(0.88)))
                }
                .buttonStyle(.plain)
                .help("停止当前任务（Esc）")
            } else if hasText {
                Button { vm.submitDraft() } label: {
                    Image(systemName: "return")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }

            Divider().frame(height: 18)

            HStack(spacing: 2) {
                toolIcon(vm.pinned ? "pin.fill" : "pin", active: vm.pinned, help: vm.pinned ? "取消角落微缩停靠" : "在右上角保留微缩入口", action: togglePin)
                toolIcon(vm.ttsEnabled ? "speaker.wave.2.fill" : "speaker.slash", active: vm.ttsEnabled, help: "切换本机语音朗读") { vm.toggleTTS() }
                toolIcon(vm.captionsEnabled ? "captions.bubble.fill" : "captions.bubble", active: vm.captionsEnabled, help: "切换底部字幕") { vm.toggleCaptions() }
                toolIcon("rectangle.stack", active: false, help: "打开控制台", action: openConsole)
                toolIcon("gearshape", active: false, help: "大脑设置", action: openSettings)
                toolIcon("xmark", active: false, help: "收起（Esc）", action: dismiss)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .padding(8)
        .onAppear { focused = true }
    }

    private func toolIcon(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(active ? Color.accentColor.opacity(0.12) : .clear))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct CornerStatusPillView: View {
    @ObservedObject var vm: QuickPaletteModel
    var expand: () -> Void
    @State private var hovering = false

    private var dotColor: Color {
        if vm.controller.realtimePhoneTurn { return .cyan }
        if vm.controller.busy { return .blue }
        return vm.liveEnabled ? .green : .orange
    }

    var body: some View {
        Button(action: expand) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(vm.controller.busy ? "执行中" : "Jarvis")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8))
            .opacity(hovering || vm.controller.busy ? 0.96 : 0.62)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("点击或按 ⌥ 空格 呼出 Jarvis 命令条")
        .padding(4)
    }
}

private struct NonBlockingToastView: View {
    let notice: PaletteNotice

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(notice.isTranscript ? Color.cyan : Color.accentColor)
                    .frame(width: 6, height: 6)
                Text("Jarvis")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("穿透不挡点击")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
            Text(notice.text)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineLimit(5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
        )
    }
}
