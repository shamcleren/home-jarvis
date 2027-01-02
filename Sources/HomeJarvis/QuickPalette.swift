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

    /// Anchoring edge used when expanding the floating command bar from the docked orb.
    enum ExpandedPanelAnchor: Equatable, Sendable {
        case topTrailing
        case topLeading
        case top

        var unitPoint: UnitPoint {
            switch self {
            case .topTrailing: .topTrailing
            case .topLeading: .topLeading
            case .top: .top
            }
        }
    }

    struct AnchoredPanelLayout: Equatable, Sendable {
        let frame: CGRect
        let anchor: ExpandedPanelAnchor
    }

    /// Computes a spatially continuous expanded panel frame anchored to the orb's visible corner
    /// (`topTrailing` when docked on the right side, `topLeading` when docked on the left side),
    /// or top-center when summoned without a docked orb.
    static func anchoredExpandedLayout(
        expandedSize: CGSize,
        orbFrame: CGRect?,
        in visibleFrame: CGRect,
        orbHaloPadding: CGFloat = MiniDockVisualState.haloPadding,
        cardPadding: CGFloat = 8,
        edgeInset: CGFloat = 6
    ) -> AnchoredPanelLayout {
        guard let orbFrame, orbFrame.width > 0, orbFrame.height > 0 else {
            let origin = topCenterOrigin(size: expandedSize, in: visibleFrame)
            return AnchoredPanelLayout(frame: CGRect(origin: origin, size: expandedSize), anchor: .top)
        }

        let visualOrb = orbFrame.insetBy(dx: orbHaloPadding, dy: orbHaloPadding)
        let isRightSide = visualOrb.midX >= visibleFrame.midX
        let anchor: ExpandedPanelAnchor = isRightSide ? .topTrailing : .topLeading

        let rawX: CGFloat = isRightSide
            ? (visualOrb.maxX - (expandedSize.width - cardPadding))
            : (visualOrb.minX - cardPadding)
        let rawY: CGFloat = visualOrb.maxY - (expandedSize.height - cardPadding)

        let minX = visibleFrame.minX + edgeInset
        let maxX = max(minX, visibleFrame.maxX - expandedSize.width - edgeInset)
        let minY = visibleFrame.minY + edgeInset
        let maxY = max(minY, visibleFrame.maxY - expandedSize.height - edgeInset)

        let clampedOrigin = CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
        return AnchoredPanelLayout(frame: CGRect(origin: clampedOrigin, size: expandedSize), anchor: anchor)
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

    struct RGBColor: Equatable, Sendable {
        let red: Double
        let green: Double
        let blue: Double

        var swiftUIColor: Color {
            Color(red: red, green: green, blue: blue)
        }
    }

    case ready
    case listening
    case thinking
    case acting
    case speaking
    case attention(AttentionReason)

    /// Compact icon core diameter (pt), strictly within 32-38 pt with zero truncated text.
    static let iconDiameter: CGFloat = 36
    /// Generous transparent outer canvas (16 pt margin per side) so soft circular glow, hover scale,
    /// and sonar pulse rings never clip against the rectangular NSPanel boundary.
    static let panelSize = CGSize(width: 68, height: 68)
    /// Per-side transparent breathing room around the circular orb core.
    static let haloPadding: CGFloat = (panelSize.width - iconDiameter) / 2

    static func resolve(
        isListening: Bool,
        isThinking: Bool,
        isSpeaking: Bool,
        hasPendingConfirmation: Bool,
        hasServiceIssue: Bool,
        isOnline: Bool,
        isExecutingTool: Bool = false
    ) -> MiniDockVisualState {
        if hasPendingConfirmation { return .attention(.pendingConfirmation) }
        if isListening { return .listening }
        if isSpeaking { return .speaking }
        if isExecutingTool { return .acting }
        if isThinking { return .thinking }
        if hasServiceIssue || !isOnline { return .attention(.offlineOrIssue) }
        return .ready
    }

    var statusTitle: String {
        switch self {
        case .ready: "Jarvis · 就绪"
        case .listening: "Jarvis · 聆听中"
        case .thinking: "Jarvis · 思考执行中"
        case .acting: "Jarvis · 工具执行中"
        case .speaking: "Jarvis · 播报中"
        case .attention(.pendingConfirmation): "Jarvis · 待确认操作"
        case .attention(.offlineOrIssue): "Jarvis · 服务待检查"
        }
    }

    var tooltip: String {
        "\(statusTitle)\n点击展开 · 右键菜单 · 拖拽停靠"
    }

    /// True when high-cadence reactive motion (waveforms, active orbital sweeps, sonar rings) is needed.
    var showsAnimatedMotion: Bool {
        switch self {
        case .listening, .thinking, .acting, .speaking: true
        case .ready, .attention: false
        }
    }

    /// True when ultra-low-power GPU CoreAnimation ambient idle motion (gentle breathing + slow energy arc) applies.
    var showsAmbientIdleMotion: Bool {
        self == .ready
    }

    /// Distinct color temperature per state for immediate peripheral-vision clarity.
    var accentRGB: RGBColor {
        switch self {
        case .ready: RGBColor(red: 0.34, green: 0.86, blue: 0.96)
        case .listening: RGBColor(red: 0.18, green: 0.94, blue: 0.86)
        case .thinking: RGBColor(red: 0.42, green: 0.64, blue: 1.00)
        case .acting: RGBColor(red: 0.58, green: 0.50, blue: 1.00)
        case .speaking: RGBColor(red: 0.28, green: 0.94, blue: 0.70)
        case .attention(.pendingConfirmation): RGBColor(red: 0.98, green: 0.72, blue: 0.26)
        case .attention(.offlineOrIssue): RGBColor(red: 0.95, green: 0.46, blue: 0.36)
        }
    }

    var accentColor: Color { accentRGB.swiftUIColor }
}

/// Governs orb animation activity so accessibility Reduce Motion and hidden/expanded states burn zero idle cycles.
struct MiniDockMotionPolicy: Equatable, Sendable {
    let runAmbientIdleAnimations: Bool
    let runActiveTimeline: Bool

    static func resolve(
        state: MiniDockVisualState,
        isOrbVisible: Bool,
        reduceMotion: Bool
    ) -> MiniDockMotionPolicy {
        guard isOrbVisible, !reduceMotion else {
            return MiniDockMotionPolicy(runAmbientIdleAnimations: false, runActiveTimeline: false)
        }
        if state.showsAnimatedMotion {
            return MiniDockMotionPolicy(runAmbientIdleAnimations: false, runActiveTimeline: true)
        }
        return MiniDockMotionPolicy(
            runAmbientIdleAnimations: state.showsAmbientIdleMotion,
            runActiveTimeline: false
        )
    }
}

/// Deterministic, generation-guarded transition state machine preventing expand/collapse races.
enum MiniDockTransitionPhase: Equatable, Sendable {
    case collapsed
    case expanding
    case expanded
    case collapsing
}

struct MiniDockTransitionState: Equatable, Sendable {
    private(set) var phase: MiniDockTransitionPhase = .collapsed
    private(set) var generation: UInt64 = 0

    var isExpanded: Bool {
        phase == .expanding || phase == .expanded
    }

    var showsExpandedPanel: Bool {
        phase == .expanding || phase == .expanded
    }

    var showsOrb: Bool {
        phase == .collapsed || phase == .collapsing
    }

    var expandedPanelHasShadow: Bool {
        phase == .expanded
    }

    var orbPanelHasShadow: Bool { false }

    var expandedPanelIgnoresMouse: Bool {
        phase == .collapsing || phase == .collapsed
    }

    mutating func beginExpand(reduceMotion: Bool) -> UInt64 {
        generation &+= 1
        phase = reduceMotion ? .expanded : .expanding
        return generation
    }

    @discardableResult
    mutating func completeExpand(for token: UInt64) -> Bool {
        guard token == generation, phase == .expanding else { return false }
        phase = .expanded
        return true
    }

    mutating func beginCollapse(reduceMotion: Bool) -> UInt64 {
        generation &+= 1
        phase = reduceMotion ? .collapsed : .collapsing
        return generation
    }

    @discardableResult
    mutating func completeCollapse(for token: UInt64) -> Bool {
        guard token == generation, phase == .collapsing else { return false }
        phase = .collapsed
        return true
    }

    mutating func forceCollapsed() -> UInt64 {
        generation &+= 1
        phase = .collapsed
        return generation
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
    private let defaults: UserDefaults
    private let speech = MacSpeech()
    private var noticeDismissWork: DispatchWorkItem?

    @Published var draftText = ""
    @Published var notice: PaletteNotice?
    @Published private(set) var isSpeaking = false
    @Published var isExpanded = false
    @Published var isOrbVisible = true
    @Published var orbPresentationVisible = true
    @Published var panelPresentationVisible = false
    @Published var panelAnchor: PalettePlacement.ExpandedPanelAnchor = .topTrailing
    @Published var pinned: Bool {
        didSet { defaults.set(pinned, forKey: "jarvis.palettePinned") }
    }
    @Published private(set) var ttsEnabled: Bool
    @Published var captionsEnabled: Bool {
        didSet { defaults.set(captionsEnabled, forKey: "jarvis.captions") }
    }

    var onNoticeChanged: ((PaletteNotice?) -> Void)?
    var onSubmitted: (() -> Void)?

    var liveEnabled: Bool { controller.pairing != nil }

    init(_ controller: Controller, defaults: UserDefaults? = nil) {
        self.controller = controller
        let store = defaults ?? controller.defaultsStore
        self.defaults = store
        self.pinned = store.bool(forKey: "jarvis.palettePinned")
        self.ttsEnabled = store.bool(forKey: "jarvis.tts")
        self.captionsEnabled = store.bool(forKey: "jarvis.captions")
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
        defaults.set(ttsEnabled, forKey: "jarvis.tts")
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
    enum Role: Equatable, Sendable {
        case miniDockOrb
        case expandedCommandBar
        case toast
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect, ignoresMouse: Bool = false, role: Role = .miniDockOrb) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        sharingType = .none // Invisible to screenshots & vision capture
        ignoresMouseEvents = ignoresMouse
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        applyChrome(for: role, expandedShadow: false)
    }

    /// Enforces 100% transparent borderless window chrome and switches window shadow cleanly by role.
    func applyChrome(for role: Role, expandedShadow: Bool = false) {
        isOpaque = false
        backgroundColor = .clear
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isMovableByWindowBackground = false
        switch role {
        case .miniDockOrb, .toast:
            hasShadow = false
        case .expandedCommandBar:
            hasShadow = expandedShadow
        }
        invalidateShadow()
    }

    /// Ensures an `NSHostingView` backing layer renders zero rectangular fill, border, or shadow.
    static func configureTransparentHostingView(_ host: NSView) {
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.isOpaque = false
        host.layer?.borderWidth = 0
        host.layer?.borderColor = nil
        host.layer?.shadowOpacity = 0
        host.layer?.masksToBounds = false
    }
}

/// Coordinates HomeJarvis's zero-occlusion command palette:
/// - Hidden by default (lives in MenuBarExtra, 0px screen occlusion).
/// - `Option + Space` opens a clean Spotlight-style input bar that auto-dismisses on focus loss or submit.
/// - Replies appear in a click-through top-right toast that never blocks clicks on foreground apps.
/// - Optional "Pin" mode docks as a pure circular sci-fi orb that smoothly unfolds into the command bar and auto-hides during fullscreen or screen inspection.
@MainActor final class Companion: NSObject, NSWindowDelegate {
    private static let expandedSize = NSSize(width: 524, height: 64)
    private static let dockSize = MiniDockVisualState.panelSize
    private static let dockEdgeInset: CGFloat = 4
    private static let toastWidth: CGFloat = 340
    private static let defaultExpandDuration: Duration = .milliseconds(260)
    private static let defaultCollapseDuration: Duration = .milliseconds(190)

    let vm: QuickPaletteModel
    private let defaults: UserDefaults
    private let activateAppOnExpand: Bool
    private let presentWindows: Bool
    private(set) var inputPanel: PalettePanel?
    private(set) var pillPanel: PalettePanel?
    private(set) var toastPanel: PalettePanel?
    private(set) var transitionState = MiniDockTransitionState()
    var reduceMotionOverride: Bool?
    var transitionTimingOverride: (expand: Duration, collapse: Duration)?
    private let hotkeys = HotkeyMonitor()
    private var transitionTask: Task<Void, Never>?
    private var movieTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var isDraggingDock = false

    init(
        _ controller: Controller,
        defaults: UserDefaults? = nil,
        installHotkeys: Bool = true,
        startObservation: Bool = true,
        activateAppOnExpand: Bool = true,
        presentWindows: Bool = JarvisStorage.allowsLiveGUISideEffects()
    ) {
        let store = defaults ?? controller.defaultsStore
        self.defaults = store
        self.activateAppOnExpand = activateAppOnExpand
        self.presentWindows = presentWindows
        vm = QuickPaletteModel(controller, defaults: store)
        vm.isOrbVisible = false
        vm.orbPresentationVisible = false
        vm.panelPresentationVisible = false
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
            if self.transitionState.isExpanded {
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
        if installHotkeys {
            hotkeys.start()
        }

        // Periodically hide pinned pill while screen-watching / desktop automation is running to guarantee zero occlusion.
        if startObservation {
            observationTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard let self else { return }
                    let watching = self.vm.controller.watch.name != nil
                    if watching {
                        self.hidePillImmediately()
                    } else if self.vm.pinned && self.transitionState.phase == .collapsed && self.movieTask == nil {
                        self.showPill()
                    }
                }
            }
        }
    }

    private var shouldReduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Shows the quick command input bar when explicitly summoned (or the circular orb if pinned).
    func show(focus: Bool) {
        if focus {
            expandInput()
        } else if vm.pinned {
            showPill()
        }
    }

    func toggle() {
        if transitionState.isExpanded {
            collapseInput()
        } else {
            expandInput()
        }
    }

    func setPinned(_ pinned: Bool) {
        vm.pinned = pinned
        if pinned && !transitionState.isExpanded {
            showPill()
        } else if !pinned {
            hidePillImmediately()
        }
    }

    func stop() {
        transitionTask?.cancel()
        transitionTask = nil
        _ = transitionState.forceCollapsed()
        movieTask?.cancel()
        observationTask?.cancel()
        hotkeys.stop()
        vm.isExpanded = false
        vm.panelPresentationVisible = false
        vm.orbPresentationVisible = false
        vm.isOrbVisible = false
        inputPanel?.applyChrome(for: .expandedCommandBar, expandedShadow: false)
        inputPanel?.orderOut(nil)
        pillPanel?.applyChrome(for: .miniDockOrb)
        pillPanel?.orderOut(nil)
        toastPanel?.orderOut(nil)
        vm.stopCurrentTask()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Auto-hide the expanded input bar when user clicks back into any foreground app.
        if (notification.object as? NSWindow) === inputPanel, transitionState.isExpanded {
            collapseInput()
        }
    }

    func expandInput() {
        movieTask?.cancel()
        movieTask = nil
        transitionTask?.cancel()
        transitionTask = nil

        let reduceMotion = shouldReduceMotion
        let wasCollapsed = transitionState.phase == .collapsed
        let token = transitionState.beginExpand(reduceMotion: reduceMotion)

        let visible = activeVisibleFrame()
        let orbFrame: CGRect? = if vm.pinned {
            if let pill = pillPanel, pill.isVisible {
                pill.frame
            } else {
                CGRect(origin: resolvedDockOrigin(), size: Self.dockSize)
            }
        } else {
            nil
        }
        let layout = PalettePlacement.anchoredExpandedLayout(
            expandedSize: Self.expandedSize,
            orbFrame: orbFrame,
            in: visible
        )

        vm.isExpanded = true
        vm.panelAnchor = layout.anchor
        vm.orbPresentationVisible = false

        guard let panel = inputPanel else { return }
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1.0
        panel.setFrame(layout.frame, display: true)
        panel.applyChrome(for: .expandedCommandBar, expandedShadow: reduceMotion)

        if reduceMotion {
            vm.panelPresentationVisible = true
            hidePillImmediately()
            if presentWindows {
                panel.orderFrontRegardless()
                if activateAppOnExpand { NSApp.activate(ignoringOtherApps: false) }
                panel.makeKey()
            }
            return
        }

        let needsInitialFrameKick = wasCollapsed && !vm.panelPresentationVisible
        if needsInitialFrameKick {
            panel.contentView?.layoutSubtreeIfNeeded()
        } else {
            vm.panelPresentationVisible = true
        }
        if presentWindows {
            panel.orderFrontRegardless()
            if activateAppOnExpand { NSApp.activate(ignoringOtherApps: false) }
            panel.makeKey()
        }

        let expandDuration = transitionTimingOverride?.expand ?? Self.defaultExpandDuration
        transitionTask = Task { @MainActor [weak self] in
            guard let self, self.transitionState.generation == token else { return }
            if needsInitialFrameKick {
                await Task.yield()
                guard !Task.isCancelled, self.transitionState.generation == token else { return }
                self.vm.panelPresentationVisible = true
            }
            try? await Task.sleep(for: expandDuration)
            guard !Task.isCancelled else { return }
            self.finishExpand(for: token)
        }
    }

    private func finishExpand(for token: UInt64) {
        guard transitionState.completeExpand(for: token) else { return }
        hidePillImmediately()
        inputPanel?.applyChrome(for: .expandedCommandBar, expandedShadow: true)
    }

    func collapseInput() {
        let wasAlreadyCollapsed = !transitionState.isExpanded && transitionState.phase == .collapsed
        if wasAlreadyCollapsed {
            pillPanel?.applyChrome(for: .miniDockOrb)
            return
        }

        transitionTask?.cancel()
        transitionTask = nil

        let reduceMotion = shouldReduceMotion
        let token = transitionState.beginCollapse(reduceMotion: reduceMotion)

        vm.isExpanded = false
        vm.panelPresentationVisible = false
        inputPanel?.ignoresMouseEvents = true
        inputPanel?.makeFirstResponder(nil)
        inputPanel?.applyChrome(for: .expandedCommandBar, expandedShadow: false)

        if vm.pinned && movieTask == nil && vm.controller.watch.name == nil {
            showPill(animated: !reduceMotion)
        }

        if reduceMotion {
            inputPanel?.orderOut(nil)
            pillPanel?.applyChrome(for: .miniDockOrb)
            return
        }

        let collapseDuration = transitionTimingOverride?.collapse ?? Self.defaultCollapseDuration
        transitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: collapseDuration)
            guard !Task.isCancelled else { return }
            self?.finishCollapse(for: token)
        }
    }

    private func finishCollapse(for token: UInt64) {
        guard transitionState.completeCollapse(for: token) else { return }
        inputPanel?.orderOut(nil)
        inputPanel?.applyChrome(for: .expandedCommandBar, expandedShadow: false)
        pillPanel?.applyChrome(for: .miniDockOrb)
    }

    private func hidePillImmediately() {
        vm.isOrbVisible = false
        vm.orbPresentationVisible = false
        pillPanel?.applyChrome(for: .miniDockOrb)
        pillPanel?.orderOut(nil)
    }

    private func showPill(forceReposition: Bool = false, animated: Bool = false) {
        guard let pill = pillPanel, !isDraggingDock else { return }
        pill.applyChrome(for: .miniDockOrb)
        pill.alphaValue = 1.0
        pill.ignoresMouseEvents = false
        let needsShow = forceReposition || !pill.isVisible
        if needsShow {
            let origin = resolvedDockOrigin()
            pill.setFrame(NSRect(origin: origin, size: Self.dockSize), display: true)
            if animated && !shouldReduceMotion {
                let expectedGen = transitionState.generation
                vm.orbPresentationVisible = false
                vm.isOrbVisible = true
                pill.contentView?.layoutSubtreeIfNeeded()
                if presentWindows {
                    pill.orderFrontRegardless()
                }
                Task { @MainActor [weak self] in
                    await Task.yield()
                    guard let self,
                          self.transitionState.generation == expectedGen,
                          self.transitionState.showsOrb,
                          self.vm.pinned else { return }
                    self.vm.orbPresentationVisible = true
                }
            } else {
                vm.isOrbVisible = true
                vm.orbPresentationVisible = true
                if presentWindows {
                    pill.orderFrontRegardless()
                }
            }
        } else {
            vm.isOrbVisible = true
            vm.orbPresentationVisible = true
        }
    }

    private func resolvedDockOrigin() -> CGPoint {
        let visible = activeVisibleFrame()
        let displays = NSScreen.screens.map(\.visibleFrame)
        let saved = PalettePlacement.savedMiniDockOrigin(in: defaults)
        guard let saved else {
            return PalettePlacement.topRightOrigin(size: Self.dockSize, in: visible, inset: Self.dockEdgeInset)
        }
        return PalettePlacement.clampedOrigin(
            for: saved,
            size: Self.dockSize,
            primary: visible,
            displays: displays.isEmpty ? [visible] : displays
        )
    }

    func moveDock(to origin: CGPoint) {
        isDraggingDock = true
        pillPanel?.applyChrome(for: .miniDockOrb)
        pillPanel?.setFrameOrigin(origin)
    }

    func finishDockDrag() {
        defer { isDraggingDock = false }
        guard let pill = pillPanel else { return }
        let center = CGPoint(x: pill.frame.midX, y: pill.frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? activeVisibleFrame()
        let snapped = PalettePlacement.snapToEdge(origin: pill.frame.origin, size: pill.frame.size, in: visible, inset: Self.dockEdgeInset)
        PalettePlacement.saveMiniDockOrigin(snapped, to: defaults)
        pill.applyChrome(for: .miniDockOrb)
        if shouldReduceMotion {
            pill.setFrameOrigin(snapped)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pill.animator().setFrameOrigin(snapped)
            }
        }
    }

    private func resetDockOrigin() {
        PalettePlacement.saveMiniDockOrigin(nil, to: defaults)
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
        let topOffset: CGFloat = vm.pinned ? 74 : 16
        let view = NonBlockingToastView(notice: notice)
        let host = NSHostingView(rootView: view)
        PalettePanel.configureTransparentHostingView(host)
        let fitting = host.fittingSize
        let size = NSSize(width: Self.toastWidth, height: max(48, min(180, ceil(fitting.height))))
        let origin = CGPoint(
            x: max(visible.minX + 12, visible.maxX - size.width - 14),
            y: max(visible.minY + 12, visible.maxY - size.height - topOffset)
        )
        panel.applyChrome(for: .toast)
        panel.contentView = host
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if presentWindows {
            panel.orderFrontRegardless()
        }
    }

    private func hideForMovie(_ app: NSRunningApplication) {
        transitionTask?.cancel()
        transitionTask = nil
        _ = transitionState.forceCollapsed()
        movieTask?.cancel()
        vm.isExpanded = false
        vm.panelPresentationVisible = false
        inputPanel?.applyChrome(for: .expandedCommandBar, expandedShadow: false)
        inputPanel?.orderOut(nil)
        hidePillImmediately()
        toastPanel?.orderOut(nil)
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

        // 1. Anchored Spotlight-style command input bar (hidden until orb click or Option+Space)
        let inputRect = NSRect(origin: PalettePlacement.topCenterOrigin(size: Self.expandedSize, in: visible), size: Self.expandedSize)
        let input = PalettePanel(contentRect: inputRect, ignoresMouse: false, role: .expandedCommandBar)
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
        PalettePanel.configureTransparentHostingView(inputHost)
        input.contentView = inputHost
        inputPanel = input

        // 2. Compact icon-only floating Mini Dock (100% transparent borderless window, zero square shadow)
        let dockRect = NSRect(origin: resolvedDockOrigin(), size: Self.dockSize)
        let pill = PalettePanel(contentRect: dockRect, ignoresMouse: false, role: .miniDockOrb)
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
        PalettePanel.configureTransparentHostingView(pillHost)
        pill.contentView = pillHost
        pillPanel = pill

        // 3. Click-through top-right response toast (never steals focus or blocks mouse clicks)
        let toastRect = NSRect(origin: PalettePlacement.topRightOrigin(size: NSSize(width: Self.toastWidth, height: 64), in: visible), size: NSSize(width: Self.toastWidth, height: 64))
        toastPanel = PalettePanel(contentRect: toastRect, ignoresMouse: true, role: .toast)
    }

    private func repositionAll() {
        let visible = activeVisibleFrame()
        if let pill = pillPanel, pill.isVisible, !isDraggingDock {
            pill.setFrameOrigin(resolvedDockOrigin())
        }
        if let input = inputPanel, input.isVisible {
            let orbFrame: CGRect? = vm.pinned ? CGRect(origin: resolvedDockOrigin(), size: Self.dockSize) : nil
            let layout = PalettePlacement.anchoredExpandedLayout(expandedSize: input.frame.size, orbFrame: orbFrame, in: visible)
            vm.panelAnchor = layout.anchor
            input.setFrameOrigin(layout.frame.origin)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        let visible = vm.panelPresentationVisible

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
        .opacity(visible ? 1.0 : 0.0)
        .offset(y: reduceMotion ? 0 : (visible ? 0 : -2))
        .animation(
            reduceMotion ? nil : (visible ? .easeOut(duration: 0.20).delay(0.03) : .easeIn(duration: 0.11)),
            value: visible
        )
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.10), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            focused ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.24),
                            Color.primary.opacity(0.12)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .padding(8)
        .scaleEffect(reduceMotion ? 1.0 : (visible ? 1.0 : 0.84), anchor: vm.panelAnchor.unitPoint)
        .opacity(visible ? 1.0 : 0.0)
        .animation(
            reduceMotion ? nil : (visible ? .spring(response: 0.30, dampingFraction: 0.82) : .easeInOut(duration: 0.18)),
            value: visible
        )
        .onAppear {
            if vm.isExpanded { focused = true }
        }
        .onChange(of: vm.isExpanded) { _, expanded in
            focused = expanded
        }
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

/// Compact icon-only smart floating orb (36x36 pt core inside a 68x68 pt pure-transparent canvas).
/// Pure vector gradients with zero `.ultraThinMaterial` or unclipped blur/shadow so the NSPanel never shows a faint square dark border.
/// Uses GPU CoreAnimation for ultra-low-power standby motion and pauses all animations when hidden or when Reduce Motion is enabled.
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
    @State private var pressing = false
    @State private var ambientRunning = false
    @State private var idleOrbitDegrees: Double = 0
    @State private var idleBreathPhase: Double = 0
    @State private var dragStartMouse: CGPoint?
    @State private var dragStartOrigin: CGPoint?
    @State private var didDrag = false

    private var visualState: MiniDockVisualState {
        let lastActivity = vm.controller.history.turns.last?.activity
        let executingTool = vm.controller.busy && (lastActivity == .acting || lastActivity == .looking)
        return MiniDockVisualState.resolve(
            isListening: vm.controller.microphone.recording || vm.controller.talk.listening || vm.controller.realtimePhoneTurn,
            isThinking: vm.controller.busy,
            isSpeaking: vm.isSpeaking || vm.controller.talk.speaking,
            hasPendingConfirmation: vm.controller.pending != nil,
            hasServiceIssue: vm.controller.servicesSnapshot?.hasIssue == true,
            isOnline: vm.liveEnabled || vm.controller.compatibleBrain != nil || vm.controller.brain != nil,
            isExecutingTool: executingTool
        )
    }

    private var motionPolicy: MiniDockMotionPolicy {
        MiniDockMotionPolicy.resolve(
            state: visualState,
            isOrbVisible: vm.isOrbVisible && vm.orbPresentationVisible,
            reduceMotion: reduceMotion
        )
    }

    var body: some View {
        let state = visualState
        let accent = state.accentColor
        let diameter = MiniDockVisualState.iconDiameter
        let policy = motionPolicy
        let presented = vm.orbPresentationVisible
        let interactiveScale: CGFloat = {
            if !presented { return reduceMotion ? 1.0 : 0.72 }
            if pressing { return 0.94 }
            return hovering ? 1.07 : 1.0
        }()

        ZStack {
            TimelineView(.animation(minimumInterval: 1 / 24, paused: !policy.runActiveTimeline)) { frame in
                let t = policy.runActiveTimeline ? frame.date.timeIntervalSinceReferenceDate : 0.0
                ZStack {
                    // 1. Bounded soft circular drop shadow (hits exact alpha 0 at r = 24 pt inside 34 pt half-canvas)
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: Color.black.opacity(hovering ? 0.34 : 0.24), location: 0.0),
                                    .init(color: Color.black.opacity(hovering ? 0.14 : 0.08), location: 0.66),
                                    .init(color: .clear, location: 1.0)
                                ],
                                center: .center,
                                startRadius: diameter * 0.34,
                                endRadius: 24
                            )
                        )
                        .frame(width: 48, height: 48)
                        .offset(y: 1.5)

                    // 2. Bounded ambient sci-fi aura & state pulse rings (strictly <= 58 pt inside 68 pt canvas)
                    outerEnergyLayer(state: state, accent: accent, diameter: diameter, time: t, policy: policy)

                    // 3. Pure vector dark-glass sci-fi orb core (36x36 pt; zero .ultraThinMaterial backdrop box)
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        Color(red: 0.15, green: 0.20, blue: 0.30).opacity(0.94),
                                        Color(red: 0.07, green: 0.10, blue: 0.17).opacity(0.96),
                                        Color(red: 0.03, green: 0.05, blue: 0.10).opacity(0.98)
                                    ],
                                    center: UnitPoint(x: 0.34, y: 0.28),
                                    startRadius: 2,
                                    endRadius: diameter * 0.64
                                )
                            )

                        // Inner color-temperature core radiance
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        accent.opacity(hovering ? 0.28 : (state == .ready ? 0.14 + 0.06 * idleBreathPhase : 0.24)),
                                        accent.opacity(0.03),
                                        .clear
                                    ],
                                    center: .center,
                                    startRadius: 1,
                                    endRadius: diameter * 0.48
                                )
                            )

                        // Specular glass edge highlight & color-temperature bezel
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(hovering ? 0.58 : 0.36),
                                        accent.opacity(hovering ? 0.76 : 0.44),
                                        Color.white.opacity(0.10)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: hovering ? 1.15 : 0.9
                            )

                        // Fine inner precision ring
                        Circle()
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                            .padding(2.6)

                        // Active state orbital sweeps inside the orb bezel
                        if state == .thinking {
                            Circle()
                                .trim(from: 0.04, to: 0.44)
                                .stroke(
                                    AngularGradient(
                                        colors: [.clear, accent.opacity(0.95), Color.white.opacity(0.88)],
                                        center: .center
                                    ),
                                    style: StrokeStyle(lineWidth: 1.7, lineCap: .round)
                                )
                                .padding(2.2)
                                .rotationEffect(.radians(t * 3.0))
                        } else if state == .acting {
                            Circle()
                                .trim(from: 0.05, to: 0.36)
                                .stroke(
                                    AngularGradient(
                                        colors: [.clear, accent.opacity(0.95), Color(red: 0.36, green: 0.92, blue: 1.0)],
                                        center: .center
                                    ),
                                    style: StrokeStyle(lineWidth: 1.7, lineCap: .round)
                                )
                                .padding(2.0)
                                .rotationEffect(.radians(t * 3.6))
                            Circle()
                                .trim(from: 0.55, to: 0.78)
                                .stroke(
                                    Color.white.opacity(0.72),
                                    style: StrokeStyle(lineWidth: 1.1, lineCap: .round)
                                )
                                .padding(4.4)
                                .rotationEffect(.radians(-t * 2.4))
                        }

                        // Central AI harmonic glyph (pure vector icon, zero text)
                        glyphView(state: state, accent: accent, time: t)
                    }
                    .frame(width: diameter, height: diameter)

                    // Subtle corner indicator badge only for pending confirmation / service issue
                    if case .attention(let reason) = state {
                        Circle()
                            .fill(reason == .pendingConfirmation ? Color.orange : Color(red: 0.95, green: 0.36, blue: 0.32))
                            .frame(width: 7.5, height: 7.5)
                            .overlay(Circle().stroke(Color.black.opacity(0.65), lineWidth: 1.1))
                            .offset(x: diameter * 0.34, y: -diameter * 0.34)
                    }
                }
                .scaleEffect(interactiveScale)
                .opacity(presented ? (hovering || state != .ready ? 0.99 : 0.92) : 0.0)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72),
                    value: hovering
                )
                .animation(
                    reduceMotion ? nil : .spring(response: 0.16, dampingFraction: 0.80),
                    value: pressing
                )
                .animation(
                    reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.80),
                    value: presented
                )
            }
        }
        .frame(width: MiniDockVisualState.panelSize.width, height: MiniDockVisualState.panelSize.height)
        .contentShape(Circle().inset(by: max(4, MiniDockVisualState.haloPadding - 4)))
        .onHover { hovering = $0 }
        .onAppear { syncAmbientAnimations(active: policy.runAmbientIdleAnimations) }
        .onChange(of: policy.runAmbientIdleAnimations) { _, active in
            syncAmbientAnimations(active: active)
        }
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
                        pressing = true
                    }
                    guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
                    let dx = mouse.x - startMouse.x
                    let dy = mouse.y - startMouse.y
                    if !didDrag && hypot(dx, dy) >= 4 {
                        didDrag = true
                        pressing = false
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
                    pressing = false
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
    private func outerEnergyLayer(
        state: MiniDockVisualState,
        accent: Color,
        diameter: CGFloat,
        time t: TimeInterval,
        policy: MiniDockMotionPolicy
    ) -> some View {
        switch state {
        case .ready:
            // Restrained low-power breathing halo + slow-rotating translucent sci-fi energy arc
            let haloOpacity = hovering ? 0.28 : (policy.runAmbientIdleAnimations ? 0.11 + 0.09 * idleBreathPhase : 0.14)
            let haloScale = hovering ? 1.04 : (policy.runAmbientIdleAnimations ? 0.96 + 0.06 * idleBreathPhase : 1.0)
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: accent.opacity(haloOpacity), location: 0.0),
                            .init(color: accent.opacity(haloOpacity * 0.35), location: 0.62),
                            .init(color: .clear, location: 1.0)
                        ],
                        center: .center,
                        startRadius: diameter * 0.44,
                        endRadius: 27
                    )
                )
                .frame(width: 54, height: 54)
                .scaleEffect(haloScale)

            ZStack {
                Circle()
                    .trim(from: 0.02, to: 0.26)
                    .stroke(
                        AngularGradient(
                            colors: [.clear, accent.opacity(hovering ? 0.66 : 0.42), Color.white.opacity(hovering ? 0.48 : 0.26), .clear],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 1.15, lineCap: .round)
                    )
                Circle()
                    .trim(from: 0.52, to: 0.64)
                    .stroke(
                        accent.opacity(hovering ? 0.40 : 0.22),
                        style: StrokeStyle(lineWidth: 0.95, lineCap: .round)
                    )
            }
            .frame(width: diameter + 6, height: diameter + 6)
            .rotationEffect(.degrees(policy.runAmbientIdleAnimations ? idleOrbitDegrees : 28))
            .id(ambientRunning)

        case .listening:
            let p1 = t.truncatingRemainder(dividingBy: 1.45) / 1.45
            let p2 = (t + 0.72).truncatingRemainder(dividingBy: 1.45) / 1.45
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.24), accent.opacity(0.06), .clear],
                        center: .center,
                        startRadius: diameter * 0.45,
                        endRadius: 27
                    )
                )
                .frame(width: 54, height: 54)
            Circle()
                .stroke(accent.opacity((1 - p1) * 0.56), lineWidth: 1.4)
                .frame(width: diameter + 2 + p1 * 18, height: diameter + 2 + p1 * 18)
            Circle()
                .stroke(accent.opacity((1 - p2) * 0.38), lineWidth: 1.0)
                .frame(width: diameter + 2 + p2 * 18, height: diameter + 2 + p2 * 18)

        case .thinking, .acting:
            let pulse = 0.5 + 0.5 * sin(t * (state == .acting ? 4.4 : 3.2))
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.18 + 0.12 * pulse), accent.opacity(0.05), .clear],
                        center: .center,
                        startRadius: diameter * 0.45,
                        endRadius: 27
                    )
                )
                .frame(width: 54, height: 54)
            Circle()
                .trim(from: 0.0, to: state == .acting ? 0.34 : 0.24)
                .stroke(
                    accent.opacity(0.55),
                    style: StrokeStyle(lineWidth: 1.15, lineCap: .round)
                )
                .frame(width: diameter + 7, height: diameter + 7)
                .rotationEffect(.radians(t * (state == .acting ? -2.2 : 1.7)))

        case .speaking:
            let wave = 0.5 + 0.5 * sin(t * 5.2)
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.18 + 0.14 * wave), accent.opacity(0.05), .clear],
                        center: .center,
                        startRadius: diameter * 0.45,
                        endRadius: 27
                    )
                )
                .frame(width: 54, height: 54)
            Circle()
                .stroke(accent.opacity(0.28 + 0.24 * wave), lineWidth: 1.2)
                .frame(width: diameter + 5 + wave * 6, height: diameter + 5 + wave * 6)

        case .attention:
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(hovering ? 0.26 : 0.18), accent.opacity(0.04), .clear],
                        center: .center,
                        startRadius: diameter * 0.45,
                        endRadius: 26
                    )
                )
                .frame(width: 52, height: 52)
        }
    }

    private func syncAmbientAnimations(active: Bool) {
        if active {
            guard !ambientRunning else { return }
            ambientRunning = true
            idleOrbitDegrees = 0
            idleBreathPhase = 0
            withAnimation(.linear(duration: 14).repeatForever(autoreverses: false)) {
                idleOrbitDegrees = 360
            }
            withAnimation(.easeInOut(duration: 3.4).repeatForever(autoreverses: true)) {
                idleBreathPhase = 1
            }
        } else {
            guard ambientRunning || idleOrbitDegrees != 0 || idleBreathPhase != 0 else { return }
            ambientRunning = false
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                idleOrbitDegrees = 0
                idleBreathPhase = 0
            }
        }
    }

    @ViewBuilder
    private func glyphView(state: MiniDockVisualState, accent: Color, time t: TimeInterval) -> some View {
        switch state {
        case .ready:
            HStack(spacing: 2.6) {
                Capsule().fill(accent.opacity(0.90)).frame(width: 2.3, height: 7.5)
                Capsule().fill(Color.white.opacity(0.96)).frame(width: 2.5, height: 13.5)
                Capsule().fill(accent.opacity(0.90)).frame(width: 2.3, height: 7.5)
            }
        case .listening:
            HStack(spacing: 2.6) {
                ForEach(0..<3, id: \.self) { idx in
                    let phase = Double(idx) * 1.1
                    let h = 7.0 + abs(sin(t * 6.5 + phase)) * (idx == 1 ? 10.5 : 6.5)
                    Capsule()
                        .fill(idx == 1 ? Color.white : accent)
                        .frame(width: 2.5, height: h)
                }
            }
        case .thinking:
            let pulse = 0.75 + 0.25 * sin(t * 4.2)
            ZStack {
                Circle()
                    .fill(accent.opacity(0.28 * pulse))
                    .frame(width: 14, height: 14)
                Image(systemName: "sparkle")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .scaleEffect(0.92 + 0.12 * pulse)
            }
        case .acting:
            let pulse = 0.72 + 0.28 * sin(t * 5.6)
            ZStack {
                Circle()
                    .stroke(accent.opacity(0.55 * pulse), lineWidth: 1.1)
                    .frame(width: 12, height: 12)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .scaleEffect(0.92 + 0.10 * pulse)
            }
        case .speaking:
            HStack(spacing: 2.1) {
                ForEach(0..<5, id: \.self) { idx in
                    let weight: [Double] = [0.55, 0.85, 1.0, 0.85, 0.55]
                    let wave = 0.35 + 0.65 * abs(sin(t * 7.2 + Double(idx) * 0.9))
                    let h = 4.5 + wave * 12.0 * weight[idx]
                    Capsule()
                        .fill(idx.isMultiple(of: 2) ? Color.white.opacity(0.95) : accent)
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
