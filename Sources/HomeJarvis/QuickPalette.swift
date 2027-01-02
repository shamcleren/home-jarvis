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

    /// Snaps a dragged mini dock to the nearest horizontal screen edge while preserving vertical position within safe bounds.
    static func snapToEdge(
        origin: CGPoint,
        size: CGSize,
        in visibleFrame: CGRect,
        inset: CGFloat = 12
    ) -> CGPoint {
        let minX = visibleFrame.minX + inset
        let maxX = max(minX, visibleFrame.maxX - size.width - inset)
        let minY = visibleFrame.minY + inset
        let maxY = max(minY, visibleFrame.maxY - size.height - inset)
        let midX = origin.x + size.width / 2
        let snappedX = (midX - visibleFrame.minX) < (visibleFrame.maxX - midX) ? minX : maxX
        let clampedY = min(max(origin.y, minY), maxY)
        return CGPoint(x: snappedX, y: clampedY)
    }

    static let miniDockOriginXKey = "jarvis.miniDock.originX"
    static let miniDockOriginYKey = "jarvis.miniDock.originY"

    static func savedMiniDockOrigin(in defaults: UserDefaults = .standard) -> CGPoint? {
        guard defaults.object(forKey: miniDockOriginXKey) != nil,
              defaults.object(forKey: miniDockOriginYKey) != nil else {
            return nil
        }
        let x = defaults.double(forKey: miniDockOriginXKey)
        let y = defaults.double(forKey: miniDockOriginYKey)
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    static func saveMiniDockOrigin(_ origin: CGPoint?, to defaults: UserDefaults = .standard) {
        guard let origin, origin.x.isFinite, origin.y.isFinite else {
            defaults.removeObject(forKey: miniDockOriginXKey)
            defaults.removeObject(forKey: miniDockOriginYKey)
            return
        }
        defaults.set(Double(origin.x), forKey: miniDockOriginXKey)
        defaults.set(Double(origin.y), forKey: miniDockOriginYKey)
    }
}

/// Visual state model for the compact icon-only floating Mini Dock.
enum MiniDockVisualState: Equatable, Sendable {
    enum AttentionReason: Equatable, Sendable {
        case pendingConfirmation
        case offlineOrIssue
    }

    case ready
    case listening
    case thinking
    case speaking
    case attention(AttentionReason)

    /// Compact icon core diameter (pt), strictly within 32-38 pt with zero truncated text.
    static let iconDiameter: CGFloat = 36
    /// Outer transparent panel canvas to preserve soft halo and hover scale without clipping.
    static let panelSize = CGSize(width: 48, height: 48)

    static func resolve(
        isListening: Bool,
        isThinking: Bool,
        isSpeaking: Bool,
        hasPendingConfirmation: Bool,
        hasServiceIssue: Bool,
        isOnline: Bool
    ) -> MiniDockVisualState {
        if hasPendingConfirmation { return .attention(.pendingConfirmation) }
        if isListening { return .listening }
        if isSpeaking { return .speaking }
        if isThinking { return .thinking }
        if hasServiceIssue || !isOnline { return .attention(.offlineOrIssue) }
        return .ready
    }

    var statusTitle: String {
        switch self {
        case .ready: "Jarvis · 就绪"
        case .listening: "Jarvis · 聆听中"
        case .thinking: "Jarvis · 思考执行中"
        case .speaking: "Jarvis · 播报中"
        case .attention(.pendingConfirmation): "Jarvis · 待确认操作"
        case .attention(.offlineOrIssue): "Jarvis · 服务待检查"
        }
    }

    var tooltip: String {
        "\(statusTitle)\n点击展开 · 右键菜单 · 拖拽停靠"
    }

    var showsAnimatedMotion: Bool {
        switch self {
        case .listening, .thinking, .speaking: true
        case .ready, .attention: false
        }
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
        speech.localTTSResolver = { [weak controller] in
            guard let controller else { return nil }
            return controller.realtimeHub.localVoicePipeline.validatedExternalTTSProvider(controller: controller)
        }
        speech.ttsCache = controller.realtimeHub.localVoicePipeline.ttsCache
        speech.wakeWordEngine = controller.wakeWordEngine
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

    /// Switches `DataPolicy` via the unified conversational config path and surfaces success/failure
    /// through a non-blocking Toast notice (so missing OpenAI keys never fail silently).
    @discardableResult
    func switchDataPolicy(_ policy: DataPolicy) async -> (ok: Bool, reply: String) {
        let phrase: String = switch policy {
        case .local: "切到仅本地模式"
        case .hybrid: "切到混合模式"
        case .realtime: "切到实时语音模式"
        }
        let result = await controller.applyConversationalConfig(
            phrase,
            source: .mac,
            speechStore: controller.speechCredentialStore
        )
        let prefix = result.ok ? "Jarvis  " : "切换未完成 · "
        presentNotice(
            PaletteNotice(
                text: prefix + result.reply,
                isTranscript: false,
                isFinal: true,
                usesScreenCaption: false
            ),
            autoDismissAfter: result.ok ? 5 : 8
        )
        return result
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
    private static let dockSize = MiniDockVisualState.panelSize
    private static let toastWidth: CGFloat = 340

    private let vm: QuickPaletteModel
    private var inputPanel: PalettePanel?
    private var pillPanel: PalettePanel?
    private var toastPanel: PalettePanel?
    private let hotkeys = HotkeyMonitor()
    private var movieTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var isDraggingDock = false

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

    private func showPill(forceReposition: Bool = false) {
        guard let pill = pillPanel, !isDraggingDock else { return }
        if forceReposition || !pill.isVisible {
            let origin = resolvedDockOrigin()
            pill.setFrame(NSRect(origin: origin, size: Self.dockSize), display: true)
            pill.orderFrontRegardless()
        }
    }

    private func resolvedDockOrigin() -> CGPoint {
        let visible = activeVisibleFrame()
        let displays = NSScreen.screens.map(\.visibleFrame)
        let saved = PalettePlacement.savedMiniDockOrigin()
        return PalettePlacement.clampedOrigin(
            for: saved,
            size: Self.dockSize,
            primary: visible,
            displays: displays.isEmpty ? [visible] : displays
        )
    }

    private func moveDock(to origin: CGPoint) {
        isDraggingDock = true
        pillPanel?.setFrameOrigin(origin)
    }

    private func finishDockDrag() {
        defer { isDraggingDock = false }
        guard let pill = pillPanel else { return }
        let center = CGPoint(x: pill.frame.midX, y: pill.frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? activeVisibleFrame()
        let snapped = PalettePlacement.snapToEdge(origin: pill.frame.origin, size: pill.frame.size, in: visible)
        PalettePlacement.saveMiniDockOrigin(snapped)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pill.animator().setFrameOrigin(snapped)
        }
    }

    private func resetDockOrigin() {
        PalettePlacement.saveMiniDockOrigin(nil)
        showPill(forceReposition: true)
    }

    private func switchDataPolicyFromDock(_ policy: DataPolicy) {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.vm.switchDataPolicy(policy)
        }
    }

    private func updateToast(_ notice: PaletteNotice?) {
        guard let notice, !notice.usesScreenCaption, vm.controller.watch.name == nil else {
            toastPanel?.orderOut(nil)
            return
        }
        guard let panel = toastPanel else { return }
        let visible = activeVisibleFrame()
        let topOffset: CGFloat = vm.pinned ? 68 : 16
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

        // 2. Compact icon-only floating Mini Dock (only visible when user pins it)
        let dockRect = NSRect(origin: resolvedDockOrigin(), size: Self.dockSize)
        let pill = PalettePanel(contentRect: dockRect, ignoresMouse: false)
        let dockView = MiniDockOrbView(
            vm: vm,
            currentOrigin: { [weak pill] in pill?.frame.origin ?? .zero },
            onDrag: { [weak self] origin in self?.moveDock(to: origin) },
            onDragEnd: { [weak self] in self?.finishDockDrag() },
            expand: { [weak self] in self?.expandInput() },
            openConsole: { [weak self] in self?.vm.controller.showConsole?() },
            openSettings: { [weak self] in self?.vm.controller.openSettings() },
            switchPolicy: { [weak self] policy in self?.switchDataPolicyFromDock(policy) },
            resetPosition: { [weak self] in self?.resetDockOrigin() },
            unpin: { [weak self] in self?.setPinned(false) }
        )
        let pillHost = NSHostingView(rootView: dockView)
        pillHost.frame = NSRect(origin: .zero, size: dockRect.size)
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
        if let pill = pillPanel, pill.isVisible, !isDraggingDock {
            pill.setFrameOrigin(resolvedDockOrigin())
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

/// Compact icon-only smart floating orb (36x36 pt core inside a 48x48 pt transparent halo canvas).
/// Communicates readiness, listening, thinking, speaking, and attention via refined vector motion—zero text truncation.
struct MiniDockOrbView: View {
    @ObservedObject var vm: QuickPaletteModel
    var currentOrigin: () -> CGPoint
    var onDrag: (CGPoint) -> Void
    var onDragEnd: () -> Void
    var expand: () -> Void
    var openConsole: () -> Void
    var openSettings: () -> Void
    var switchPolicy: (DataPolicy) -> Void
    var resetPosition: () -> Void
    var unpin: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var dragStartMouse: CGPoint?
    @State private var dragStartOrigin: CGPoint?
    @State private var didDrag = false

    private var visualState: MiniDockVisualState {
        MiniDockVisualState.resolve(
            isListening: vm.controller.microphone.recording || vm.controller.talk.listening || vm.controller.realtimePhoneTurn,
            isThinking: vm.controller.busy,
            isSpeaking: vm.isSpeaking || vm.controller.talk.speaking,
            hasPendingConfirmation: vm.controller.pending != nil,
            hasServiceIssue: vm.controller.servicesSnapshot?.hasIssue == true,
            isOnline: vm.liveEnabled || vm.controller.compatibleBrain != nil || vm.controller.brain != nil
        )
    }

    private var accentColor: Color {
        switch visualState {
        case .ready: Color(red: 0.36, green: 0.88, blue: 0.96)
        case .listening: Color(red: 0.20, green: 0.92, blue: 0.88)
        case .thinking: Color(red: 0.44, green: 0.64, blue: 1.00)
        case .speaking: Color(red: 0.30, green: 0.94, blue: 0.72)
        case .attention(.pendingConfirmation): Color(red: 0.98, green: 0.72, blue: 0.28)
        case .attention(.offlineOrIssue): Color(red: 0.95, green: 0.48, blue: 0.38)
        }
    }

    var body: some View {
        let state = visualState
        let diameter = MiniDockVisualState.iconDiameter
        let animate = !reduceMotion && state.showsAnimatedMotion

        ZStack {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !animate)) { frame in
                let t = animate ? frame.date.timeIntervalSinceReferenceDate : 0.0
                ZStack {
                    // Ambient outer aura / pulse ring
                    if state == .listening {
                        let phase = t.truncatingRemainder(dividingBy: 1.35) / 1.35
                        Circle()
                            .stroke(accentColor.opacity((1 - phase) * 0.58), lineWidth: 1.6)
                            .frame(width: diameter + phase * 11, height: diameter + phase * 11)
                    } else if hovering || state != .ready {
                        Circle()
                            .fill(accentColor.opacity(hovering ? 0.22 : 0.16))
                            .frame(width: diameter + 7, height: diameter + 7)
                            .blur(radius: 3.5)
                    }

                    // Frosted dark glass orb body (36x36 pt)
                    ZStack {
                        Circle()
                            .fill(.ultraThinMaterial)
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.11, green: 0.15, blue: 0.22).opacity(0.76),
                                        Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.86)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(hovering ? 0.48 : 0.26),
                                        accentColor.opacity(hovering ? 0.62 : 0.34)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: hovering ? 1.1 : 0.85
                            )

                        // Thinking orbital light arc
                        if state == .thinking {
                            Circle()
                                .trim(from: 0.04, to: 0.42)
                                .stroke(
                                    AngularGradient(
                                        colors: [.clear, accentColor.opacity(0.95), .white.opacity(0.85)],
                                        center: .center
                                    ),
                                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                                )
                                .padding(2.2)
                                .rotationEffect(.radians(t * 3.1))
                        }

                        // Central AI harmonic glyph (no text, razor sharp on Retina)
                        glyphView(state: state, time: t)
                    }
                    .frame(width: diameter, height: diameter)
                    .shadow(color: Color.black.opacity(hovering ? 0.34 : 0.22), radius: hovering ? 9 : 6, y: 3)

                    // Subtle corner indicator badge only for pending confirmation / issue
                    if case .attention(let reason) = state {
                        Circle()
                            .fill(reason == .pendingConfirmation ? Color.orange : Color(red: 0.95, green: 0.36, blue: 0.32))
                            .frame(width: 7.5, height: 7.5)
                            .overlay(Circle().stroke(Color.black.opacity(0.65), lineWidth: 1.1))
                            .offset(x: diameter * 0.34, y: -diameter * 0.34)
                    }
                }
            }
        }
        .frame(width: MiniDockVisualState.panelSize.width, height: MiniDockVisualState.panelSize.height)
        .scaleEffect(hovering ? 1.07 : 1.0)
        .opacity(hovering || state != .ready ? 0.98 : 0.86)
        .animation(.spring(response: 0.24, dampingFraction: 0.78), value: hovering)
        .contentShape(Circle().inset(by: 4))
        .onHover { hovering = $0 }
        .help(state.tooltip)
        .accessibilityLabel(state.statusTitle)
        .accessibilityHint("点击展开快捷指令，右键打开菜单，拖拽可停靠屏幕边缘")
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    let mouse = NSEvent.mouseLocation
                    if dragStartMouse == nil {
                        dragStartMouse = mouse
                        dragStartOrigin = currentOrigin()
                        didDrag = false
                    }
                    guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
                    let dx = mouse.x - startMouse.x
                    let dy = mouse.y - startMouse.y
                    if !didDrag && hypot(dx, dy) >= 4 {
                        didDrag = true
                    }
                    if didDrag {
                        onDrag(CGPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
                    }
                }
                .onEnded { _ in
                    let dragged = didDrag
                    dragStartMouse = nil
                    dragStartOrigin = nil
                    didDrag = false
                    if dragged {
                        onDragEnd()
                    } else {
                        expand()
                    }
                }
        )
        .contextMenu {
            Button("展开对话指令    ⌥ 空格", action: expand)
            Button("打开主控制台", action: openConsole)
            Button("打开设置", action: openSettings)
            Divider()
            Menu("运行模式") {
                ForEach(DataPolicy.allCases, id: \.self) { policy in
                    Button {
                        switchPolicy(policy)
                    } label: {
                        let selected = vm.controller.dataPolicy == policy
                        let label: String = switch policy {
                        case .local: "仅本地"
                        case .hybrid: "混合模式"
                        case .realtime: "实时语音"
                        }
                        Text(selected ? "✓ \(label)" : label)
                    }
                }
            }
            Toggle("本机语音朗读", isOn: Binding(get: { vm.ttsEnabled }, set: { _ in vm.toggleTTS() }))
            Toggle("底部字幕", isOn: Binding(get: { vm.captionsEnabled }, set: { _ in vm.toggleCaptions() }))
            Divider()
            Button("复位到右上角", action: resetPosition)
            Button("隐藏微缩停靠", action: unpin)
        }
    }

    @ViewBuilder
    private func glyphView(state: MiniDockVisualState, time t: TimeInterval) -> some View {
        switch state {
        case .ready:
            HStack(spacing: 2.6) {
                Capsule().fill(accentColor.opacity(0.88)).frame(width: 2.3, height: 7.5)
                Capsule().fill(Color.white.opacity(0.95)).frame(width: 2.5, height: 13.5)
                Capsule().fill(accentColor.opacity(0.88)).frame(width: 2.3, height: 7.5)
            }
        case .listening:
            HStack(spacing: 2.6) {
                ForEach(0..<3, id: \.self) { idx in
                    let phase = Double(idx) * 1.1
                    let h = 7.0 + abs(sin(t * 6.5 + phase)) * (idx == 1 ? 10.5 : 6.5)
                    Capsule()
                        .fill(idx == 1 ? Color.white : accentColor)
                        .frame(width: 2.5, height: h)
                }
            }
        case .thinking:
            let pulse = 0.75 + 0.25 * sin(t * 4.2)
            ZStack {
                Circle()
                    .fill(accentColor.opacity(0.28 * pulse))
                    .frame(width: 14, height: 14)
                Image(systemName: "sparkle")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .scaleEffect(0.92 + 0.12 * pulse)
            }
        case .speaking:
            HStack(spacing: 2.1) {
                ForEach(0..<5, id: \.self) { idx in
                    let weight: [Double] = [0.55, 0.85, 1.0, 0.85, 0.55]
                    let wave = 0.35 + 0.65 * abs(sin(t * 7.2 + Double(idx) * 0.9))
                    let h = 4.5 + wave * 12.0 * weight[idx]
                    Capsule()
                        .fill(idx.isMultiple(of: 2) ? Color.white.opacity(0.95) : accentColor)
                        .frame(width: 2.0, height: h)
                }
            }
        case .attention:
            HStack(spacing: 2.6) {
                Capsule().fill(Color.white.opacity(0.55)).frame(width: 2.3, height: 6.5)
                Capsule().fill(Color.white.opacity(0.75)).frame(width: 2.5, height: 11.5)
                Capsule().fill(Color.white.opacity(0.55)).frame(width: 2.3, height: 6.5)
            }
        }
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
