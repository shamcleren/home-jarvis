import AppKit
import Combine
import JarvisCore
import JarvisLink
import SwiftUI

/// Multi-display placement helper keeping the floating bar on its saved monitor when available.
enum BarPlacement {
    static func origin(
        for savedOrigin: CGPoint?,
        size: CGSize,
        primary: CGRect,
        displays: [CGRect],
        anchorSize: CGSize? = nil
    ) -> CGPoint {
        guard let savedOrigin, savedOrigin.x.isFinite, savedOrigin.y.isFinite else {
            return defaultOrigin(size: size, in: primary)
        }
        let bar = CGRect(origin: savedOrigin, size: anchorSize ?? size)
        let target = displays.compactMap { bounds -> (CGRect, CGFloat)? in
            let overlap = bounds.intersection(bar)
            guard !overlap.isNull, !overlap.isEmpty else { return nil }
            return (bounds, overlap.width * overlap.height)
        }.max { $0.1 < $1.1 }?.0

        guard let display = target else { return defaultOrigin(size: size, in: primary) }
        return CGPoint(
            x: min(max(savedOrigin.x, display.minX), max(display.minX, display.maxX - size.width)),
            y: min(max(savedOrigin.y, display.minY), max(display.minY, display.maxY - size.height))
        )
    }

    private static func defaultOrigin(size: CGSize, in display: CGRect) -> CGPoint {
        CGPoint(x: max(display.minX, display.midX - size.width / 2), y: display.minY + 18)
    }
}

struct BarBubble: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isTranscript: Bool
    let isFinal: Bool
    let usesScreenCaption: Bool
}

@MainActor final class FloatingBarModel: ObservableObject {
    let controller: Controller
    let overlay = ScreenOverlay()
    private let speech = MacSpeech()
    private var bubbleDismissWork: DispatchWorkItem?

    @Published var draftText = ""
    @Published var bubble: BarBubble?
    @Published private(set) var isSpeaking = false
    @Published private(set) var ttsEnabled = UserDefaults.standard.bool(forKey: "jarvis.tts")
    @Published var captionsEnabled = UserDefaults.standard.bool(forKey: "jarvis.captions") {
        didSet { UserDefaults.standard.set(captionsEnabled, forKey: "jarvis.captions") }
    }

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

    func dismissBubble() {
        bubbleDismissWork?.cancel()
        bubble = nil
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
        presentBubble(
            BarBubble(text: lines.joined(separator: "\n"), isTranscript: inFlight, isFinal: !inFlight, usesScreenCaption: useCaption),
            autoDismissAfter: inFlight ? nil : 12
        )
    }

    private func presentBubble(_ next: BarBubble, autoDismissAfter seconds: Double?) {
        bubbleDismissWork?.cancel()
        bubble = next
        if let seconds {
            let work = DispatchWorkItem { [weak self] in
                if self?.bubble?.id == next.id { self?.bubble = nil }
            }
            bubbleDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }
}

/// Borderless, draggable, non-activating floating panel hosting HomeJarvis's quick command bar.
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
    private static let originKey = "jarvis.floatingBarOrigin"
    private static let collapsedSize = NSSize(width: 576, height: 82)

    private let vm: FloatingBarModel
    private var panel: FloatingBarPanel?
    private var savedOrigin: NSPoint?
    private let hotkeys = HotkeyMonitor()
    private var movieTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(_ controller: Controller) {
        vm = FloatingBarModel(controller)
        setupPanel()

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fitToDisplays() }
            .store(in: &cancellables)

        hotkeys.onToggleFloatingBar = { [weak self] in self?.toggle() }
        hotkeys.onEscapePressed = { [weak self] double in
            guard let self else { return }
            if double || vm.controller.busy || vm.controller.pending != nil || vm.isSpeaking || vm.controller.talk.speaking {
                vm.stopCurrentTask()
            } else {
                vm.overlay.hideAll()
                vm.dismissBubble()
            }
        }
        controller.onMovieFullScreen = { [weak self] app in self?.hideForMovie(app) }
        hotkeys.start()
    }

    func show(focus: Bool) { showPanel(focus: focus) }

    func toggle() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showPanel(focus: true)
        }
        UserDefaults.standard.set(panel.isVisible, forKey: "jarvis.bar")
    }

    func stop() {
        movieTask?.cancel()
        hotkeys.stop()
        vm.stopCurrentTask()
    }

    private func hideForMovie(_ app: NSRunningApplication) {
        guard panel?.isVisible == true else { return }
        movieTask?.cancel()
        panel?.orderOut(nil)
        movieTask = Task { [weak self] in
            repeat {
                do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            } while !app.isTerminated && app.isActive && Media.fullScreen(app) == true
            guard !Task.isCancelled else { return }
            self?.showPanel(focus: false)
        }
    }

    private func setupPanel() {
        let size = Self.collapsedSize
        let stored = UserDefaults.standard.string(forKey: Self.originKey).map(NSPointFromString)
        let rect = NSRect(origin: fittedOrigin(stored, size: size), size: size)
        savedOrigin = rect.origin
        let bar = FloatingBarPanel(contentRect: rect)

        let view = FloatingBarView(
            vm: vm,
            openSettings: { [weak self] in self?.vm.controller.openSettings() },
            openHistory: { [weak self] in self?.vm.controller.showConsole?() },
            closeBar: { [weak self] in self?.toggle() },
            onHeightChange: { [weak self] h in self?.resize(toHeight: h) },
            onMove: { [weak self] origin in self?.persistOrigin(origin) }
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: rect.size)
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        bar.contentView = host
        bar.setFrame(rect, display: true)
        panel = bar
    }

    private func persistOrigin(_ origin: NSPoint) {
        let fitted = fittedOrigin(origin, size: Self.collapsedSize)
        savedOrigin = fitted
        UserDefaults.standard.set(NSStringFromPoint(fitted), forKey: Self.originKey)
        fitToDisplays()
    }

    private func fittedOrigin(_ origin: NSPoint?, size: NSSize) -> NSPoint {
        let primary = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return BarPlacement.origin(
            for: origin,
            size: size,
            primary: primary,
            displays: NSScreen.screens.map(\.visibleFrame),
            anchorSize: Self.collapsedSize
        )
    }

    private func fitToDisplays() {
        guard let panel else { return }
        let frame = panel.frame
        let anchor = fittedOrigin(savedOrigin ?? frame.origin, size: Self.collapsedSize)
        savedOrigin = anchor
        let origin = fittedOrigin(anchor, size: frame.size)
        if origin != frame.origin { panel.setFrameOrigin(origin) }
    }

    private func resize(toHeight targetHeight: CGFloat) {
        guard let panel else { return }
        let clamped = max(78, min(520, ceil(targetHeight)))
        var frame = panel.frame
        let widthChanged = abs(frame.size.width - Self.collapsedSize.width) > 1
        guard widthChanged || abs(frame.size.height - clamped) > 1 else { return }
        frame.size.width = Self.collapsedSize.width
        frame.size.height = clamped
        frame.origin = fittedOrigin(savedOrigin ?? frame.origin, size: frame.size)
        panel.setFrame(frame, display: true, animate: false)
    }

    private func showPanel(focus: Bool) {
        movieTask?.cancel()
        movieTask = nil
        guard let panel else { return }
        panel.orderFrontRegardless()
        if focus { panel.makeKey() }
    }
}

private struct BarDragHandle: NSViewRepresentable {
    var onMove: (CGPoint) -> Void

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        view.toolTip = "拖动悬浮栏"
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        view.setAccessibilityLabel("拖动悬浮栏")
        view.onMove = onMove
        return view
    }

    func updateNSView(_ nsView: HandleView, context: Context) {
        nsView.onMove = onMove
    }

    final class HandleView: NSView {
        private static let grip = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))
        private var dragOffset: CGPoint?
        private var startOrigin: CGPoint?
        var onMove: ((CGPoint) -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let grip = Self.grip else { return }
            let rect = CGRect(x: bounds.midX - 6, y: bounds.midY - 6, width: 12, height: 12)
            grip.draw(in: rect)
        }

        override func mouseDown(with event: NSEvent) {
            dragOffset = event.locationInWindow
            startOrigin = window?.frame.origin
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let dragOffset else { return }
            let pt = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(CGPoint(x: pt.x - dragOffset.x, y: pt.y - dragOffset.y))
        }

        override func mouseUp(with event: NSEvent) {
            if let origin = window?.frame.origin, let startOrigin, origin != startOrigin {
                onMove?(origin)
            }
            dragOffset = nil
            startOrigin = nil
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }
    }
}

private struct FloatingBarView: View {
    @ObservedObject var vm: FloatingBarModel
    var openSettings: () -> Void
    var openHistory: () -> Void
    var closeBar: () -> Void
    var onHeightChange: (CGFloat) -> Void
    var onMove: (CGPoint) -> Void

    @FocusState private var inputFocused: Bool
    private let barWidth: CGFloat = 540

    var body: some View {
        VStack(alignment: .center, spacing: 10) {
            if let bubble = vm.bubble, !bubble.usesScreenCaption {
                responseCard(bubble)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            commandCapsule
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(width: barWidth + 36)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { onHeightChange(geo.size.height) }
                    .onChange(of: geo.size.height) { _, h in onHeightChange(h) }
            }
        )
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: vm.bubble?.id)
    }

    private var statusBadge: (label: String, color: Color, busy: Bool) {
        if vm.controller.pending != nil { return ("待确认", .orange, true) }
        if vm.controller.realtimePhoneTurn { return ("实时语音", .cyan, true) }
        if vm.controller.busy { return ("执行中", .blue, true) }
        if vm.liveEnabled { return ("在线", .green, false) }
        return ("离线", .orange, false)
    }

    private var commandCapsule: some View {
        let status = statusBadge
        let hasText = !vm.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 10) {
            BarDragHandle(onMove: onMove)
                .frame(width: 22, height: 38)

            Button {
                vm.controller.showConsole?()
                vm.controller.showCode = vm.liveEnabled
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(status.color)
                        .frame(width: 8, height: 8)
                    Text(status.label)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(status.color)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(Capsule().fill(status.color.opacity(0.14)))
                .overlay(Capsule().strokeBorder(status.color.opacity(0.5), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("iPhone 配对与实时连接状态")

            TextField(status.busy ? "输入更正，回车打断…" : "输入指令，或用 iPhone 说话…", text: $vm.draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($inputFocused)
                .disabled(vm.controller.pending != nil)
                .onSubmit {
                    if hasText { vm.submitDraft() }
                }

            if status.busy {
                Button { vm.stopCurrentTask() } label: {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 7, height: 7)
                        Text("停止").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(Color.red.opacity(0.88)))
                }
                .buttonStyle(.plain)
                .help("停止当前任务（Esc）")
            } else if hasText {
                Button { vm.submitDraft() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 0.8, height: 18)

            HStack(spacing: 4) {
                iconButton(
                    vm.ttsEnabled ? "speaker.wave.2.fill" : "speaker.slash",
                    active: vm.ttsEnabled,
                    help: vm.ttsEnabled ? "关闭本机语音回复" : "开启本机语音回复"
                ) { vm.toggleTTS() }

                iconButton(
                    vm.captionsEnabled ? "captions.bubble.fill" : "captions.bubble",
                    active: vm.captionsEnabled,
                    help: vm.captionsEnabled ? "关闭屏幕底部字幕" : "开启屏幕底部字幕"
                ) { vm.toggleCaptions() }

                iconButton("list.bullet.rectangle", active: false, help: "对话与执行记录", action: openHistory)
                iconButton("gearshape", active: false, help: "大脑设置", action: openSettings)
                iconButton("xmark", active: false, help: "隐藏悬浮栏（⌥ 空格）", action: closeBar)
            }
        }
        .contextMenu {
            Button("大脑设置", action: openSettings)
            Button("对话与执行记录", action: openHistory)
            Divider()
            Button("退出家庭助手") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 10)
        .frame(width: barWidth, height: 50)
        .background(
            Capsule()
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.20), radius: 10, y: 4)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    (inputFocused || vm.isSpeaking || status.busy ? status.color : Color.primary.opacity(0.20)).opacity(0.75),
                    lineWidth: inputFocused || status.busy ? 1.5 : 1.0
                )
        )
    }

    private func iconButton(_ name: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(active ? Color.accentColor.opacity(0.14) : Color.clear))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func responseCard(_ bubble: BarBubble) -> some View {
        let accent: Color = bubble.isTranscript ? .cyan : .accentColor
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if bubble.isTranscript {
                    JarvisSignal(vm.controller.history.turns.last?.activity).frame(width: 62, height: 20)
                } else {
                    Circle().fill(accent).frame(width: 6, height: 6)
                }
                Text("JARVIS")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(accent)
                Spacer()
                Button { vm.dismissBubble() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
            }

            let content = Text(bubble.text)
                .font(.system(size: 13.5))
                .foregroundStyle(bubble.isTranscript ? .secondary : .primary)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if bubble.text.count > 260 {
                ScrollView { content }.frame(height: 190)
            } else {
                content
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: barWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(accent.opacity(0.6), lineWidth: 1.2)
        )
    }
}
