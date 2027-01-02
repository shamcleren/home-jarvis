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
        isExecutingTool: Bool = false,
        isDesktopAgentActive: Bool = false
    ) -> MiniDockVisualState {
        if hasPendingConfirmation { return .attention(.pendingConfirmation) }
        if isDesktopAgentActive { return .acting }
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

/// 5-state Living Nebula visual state unified with the iPhone Living Nebula Orb.
enum MacNebulaWorkKind: Equatable, Sendable {
    case thinking
    case looking
    case acting
    case drawing
}

enum MacNebulaOrbState: Equatable, Sendable {
    case idle
    case listening
    case working(kind: MacNebulaWorkKind)
    case speaking
    case warning(MiniDockVisualState.AttentionReason)

    var isBusy: Bool {
        switch self {
        case .working, .speaking: true
        case .idle, .listening, .warning: false
        }
    }

    var statusTitle: String {
        switch self {
        case .idle: "Jarvis · 就绪"
        case .listening: "Jarvis · 聆听中"
        case .working(.thinking): "Jarvis · 思考中"
        case .working(.looking): "Jarvis · 视觉观察中"
        case .working(.acting): "Jarvis · 自主操控中"
        case .working(.drawing): "Jarvis · 绘图中"
        case .speaking: "Jarvis · 播报中"
        case .warning(.pendingConfirmation): "Jarvis · 待确认操作"
        case .warning(.offlineOrIssue): "Jarvis · 服务待检查"
        }
    }

    static func classifyWork(
        stage: String,
        activity: JarvisActivity?,
        isDesktopAgentActive: Bool = false
    ) -> MacNebulaWorkKind {
        if isDesktopAgentActive {
            return .acting
        }
        let lower = stage.lowercased()
        let drawingHints = ["生图", "画图", "画画", "绘图", "画板", "涂鸦", "渲染", "生成图片", "image", "draw"]
        if drawingHints.contains(where: { lower.contains($0) }) {
            return .drawing
        }
        let lookingHints = ["看", "摄像头", "截屏", "画面", "视觉", "屏幕", "camera", "vision"]
        if activity == .looking || lookingHints.contains(where: { lower.contains($0) }) {
            return .looking
        }
        let actingHints = ["操控", "打开", "播放", "点击", "执行", "设备", "灯光", "窗口", "搜索", "发送", "mac"]
        if activity == .acting || actingHints.contains(where: { lower.contains($0) }) {
            return .acting
        }
        return .thinking
    }

    static func resolve(
        isListening: Bool,
        isSpeaking: Bool,
        isBusy: Bool,
        isDesktopAgentActive: Bool = false,
        isRealtimePhoneActive: Bool = false,
        activeStage: String? = nil,
        activeActivity: JarvisActivity? = nil,
        hasPendingConfirmation: Bool = false,
        hasServiceIssue: Bool = false,
        isOnline: Bool = true
    ) -> MacNebulaOrbState {
        if hasPendingConfirmation {
            return .warning(.pendingConfirmation)
        }
        if isDesktopAgentActive {
            return .working(kind: .acting)
        }
        if isListening {
            return .listening
        }
        if isSpeaking {
            return .speaking
        }
        let cleanStage = activeStage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isBusy || !cleanStage.isEmpty {
            let kind = classifyWork(
                stage: cleanStage,
                activity: activeActivity,
                isDesktopAgentActive: isDesktopAgentActive
            )
            return .working(kind: kind)
        }
        if isRealtimePhoneActive {
            return .listening
        }
        if hasServiceIssue || !isOnline {
            return .warning(.offlineOrIssue)
        }
        return .idle
    }
}

/// Governs orb animation activity so accessibility Reduce Motion and hidden/expanded states burn zero idle cycles.
struct MiniDockMotionPolicy: Equatable, Sendable {
    let runAmbientIdleAnimations: Bool
    let runActiveTimeline: Bool
    let nebulaTimelinePaused: Bool
    let nebulaMinimumInterval: TimeInterval

    init(
        runAmbientIdleAnimations: Bool,
        runActiveTimeline: Bool,
        nebulaTimelinePaused: Bool = true,
        nebulaMinimumInterval: TimeInterval = 1.0
    ) {
        self.runAmbientIdleAnimations = runAmbientIdleAnimations
        self.runActiveTimeline = runActiveTimeline
        self.nebulaTimelinePaused = nebulaTimelinePaused
        self.nebulaMinimumInterval = nebulaMinimumInterval
    }

    static func resolve(
        state: MiniDockVisualState,
        isOrbVisible: Bool,
        reduceMotion: Bool
    ) -> MiniDockMotionPolicy {
        guard isOrbVisible, !reduceMotion else {
            return MiniDockMotionPolicy(
                runAmbientIdleAnimations: false,
                runActiveTimeline: false,
                nebulaTimelinePaused: true,
                nebulaMinimumInterval: 1.0
            )
        }
        if state.showsAnimatedMotion {
            return MiniDockMotionPolicy(
                runAmbientIdleAnimations: false,
                runActiveTimeline: true,
                nebulaTimelinePaused: false,
                nebulaMinimumInterval: 1.0 / 36.0
            )
        }
        // Low-power 12 fps cosmic breathing drift in standby / soft amber pulse in warning.
        return MiniDockMotionPolicy(
            runAmbientIdleAnimations: state.showsAmbientIdleMotion,
            runActiveTimeline: false,
            nebulaTimelinePaused: false,
            nebulaMinimumInterval: 1.0 / 12.0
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
    @Published private(set) var desktopAgentHUD = DesktopAgentHUDState()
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

    var canStopActiveTask: Bool {
        controller.busy
            || isSpeaking
            || controller.talk.speaking
            || controller.macSpeech.isSpeaking
            || desktopAgentHUD.isRunning
            || controller.activeDesktopCancelToken != nil
    }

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
        overlay.onHUDStateChanged = { [weak self] next in
            self?.desktopAgentHUD = next
        }
        overlay.onEscapeTakeoverRequested = { [weak self] in
            self?.handleDesktopAgentTakeover()
        }
        controller.onFeedback = { [weak self] in self?.receive($0) }
        controller.onClick = { [weak self] point in
            self?.overlay.showClickRipple(at: point)
        }
        controller.onDesktopAgentVisualEvent = { [weak self] event in
            self?.overlay.handleDesktopAgentVisualEvent(event)
        }
    }

    func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 240, controller.pending == nil else { return }
        draftText = ""
        onSubmitted?()
        Task { await controller.steer(text) }
    }

    func handleDesktopAgentTakeover() {
        speech.stop()
        controller.macSpeech.stop()
        controller.cancelActiveDesktopAgent()
    }

    func stopCurrentTask() {
        speech.stop()
        controller.macSpeech.stop()
        if desktopAgentHUD.isRunning || controller.activeDesktopCancelToken != nil {
            _ = overlay.triggerEscapeTakeover(notifyCallback: false)
            controller.cancelActiveDesktopAgent()
        } else {
            overlay.hideAll()
            controller.interrupt()
        }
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
            if self.vm.desktopAgentHUD.isRunning || self.vm.controller.activeDesktopCancelToken != nil {
                if self.transitionState.isExpanded {
                    self.collapseInput()
                }
                if !self.vm.overlay.triggerEscapeTakeover(notifyCallback: true) {
                    self.vm.handleDesktopAgentTakeover()
                }
                return
            }
            if self.vm.controller.desktopCanvas.isVisible && self.vm.controller.desktopCanvas.state.displayMode == .transparentOverlay {
                self.vm.controller.closeDesktopCanvas()
                return
            }
            if self.transitionState.isExpanded {
                self.collapseInput()
                if double || self.vm.controller.busy { self.vm.stopCurrentTask() }
                return
            }
            if double || self.vm.canStopActiveTask || self.vm.controller.pending != nil {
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
            unpin: { [weak self] in self?.setPinned(false) },
            onStop: { [weak self] in self?.vm.stopCurrentTask() },
            openCanvas: { [weak self] mode in
                guard let self else { return }
                if let mode {
                    self.vm.controller.desktopCanvas.setDisplayMode(mode, persist: false)
                }
                self.vm.controller.desktopCanvas.openBlankSketchpad()
            }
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
        if vm.desktopAgentHUD.isRunning || vm.controller.activeDesktopCancelToken != nil {
            return ("操控中", .cyan, true)
        }
        if vm.isSpeaking || vm.controller.talk.speaking || vm.controller.macSpeech.isSpeaking {
            return ("播报中", .orange, true)
        }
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

/// Compact floating Living Nebula AI Orb (36x36 pt core inside a 68x68 pt pure-transparent canvas).
/// Pure native SwiftUI `TimelineView` + `Canvas` sharing the same 5-state volumetric cosmic nebula language as iPhone:
/// - Zero `.ultraThinMaterial` or unclipped window shadow so the 68x68 NSPanel never shows a faint square border;
/// - Strictly bounded radial extents (<= 26.5 pt inside 34 pt half-canvas) guaranteeing 100% transparent outer edge pixels;
/// - Low-power standby cadence (12 fps) and silky active vortex cadence (36 fps), pausing completely when hidden or Reduce Motion is enabled.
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
    var onStop: (() -> Void)? = nil
    var openCanvas: ((MacCanvasDisplayMode?) -> Void)? = nil
    var stateOverride: MacNebulaOrbState? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var pressing = false
    @State private var dragStartMouse: CGPoint?
    @State private var dragStartOrigin: CGPoint?
    @State private var didDrag = false

    private var visualState: MiniDockVisualState {
        let lastTurn = vm.controller.history.turns.last
        let lastActivity = lastTurn?.activity
        let hasActiveStage = !(lastTurn?.stage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let desktopActive = vm.desktopAgentHUD.isRunning || vm.controller.activeDesktopCancelToken != nil
        let executingTool = desktopActive || ((vm.controller.busy || hasActiveStage) && (lastActivity == .acting || lastActivity == .looking))
        return MiniDockVisualState.resolve(
            isListening: vm.controller.microphone.recording || vm.controller.talk.listening,
            isThinking: vm.controller.busy || hasActiveStage,
            isSpeaking: vm.isSpeaking || vm.controller.talk.speaking || vm.controller.macSpeech.isSpeaking,
            hasPendingConfirmation: vm.controller.pending != nil,
            hasServiceIssue: vm.controller.servicesSnapshot?.hasIssue == true,
            isOnline: vm.liveEnabled || vm.controller.compatibleBrain != nil || vm.controller.brain != nil,
            isExecutingTool: executingTool,
            isDesktopAgentActive: desktopActive
        )
    }

    private var nebulaState: MacNebulaOrbState {
        if let stateOverride { return stateOverride }
        let lastTurn = vm.controller.history.turns.last
        let desktopActive = vm.desktopAgentHUD.isRunning || vm.controller.activeDesktopCancelToken != nil
        return MacNebulaOrbState.resolve(
            isListening: vm.controller.microphone.recording || vm.controller.talk.listening,
            isSpeaking: vm.isSpeaking || vm.controller.talk.speaking || vm.controller.macSpeech.isSpeaking,
            isBusy: vm.controller.busy,
            isDesktopAgentActive: desktopActive,
            isRealtimePhoneActive: vm.controller.realtimePhoneTurn,
            activeStage: lastTurn?.stage,
            activeActivity: lastTurn?.activity,
            hasPendingConfirmation: vm.controller.pending != nil,
            hasServiceIssue: vm.controller.servicesSnapshot?.hasIssue == true,
            isOnline: vm.liveEnabled || vm.controller.compatibleBrain != nil || vm.controller.brain != nil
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
        let state = nebulaState
        let policy = motionPolicy
        let presented = vm.orbPresentationVisible
        let listeningBoost: CGFloat = (state == .listening) ? 1.05 : 1.0
        let interactiveScale: CGFloat = {
            if !presented { return reduceMotion ? 1.0 : 0.72 }
            if pressing { return 0.93 * listeningBoost }
            return (hovering ? 1.06 : 1.0) * listeningBoost
        }()
        let canStop = vm.canStopActiveTask

        ZStack {
            TimelineView(.animation(minimumInterval: policy.nebulaMinimumInterval, paused: policy.nebulaTimelinePaused)) { frame in
                let t = policy.nebulaTimelinePaused ? 0.0 : frame.date.timeIntervalSinceReferenceDate
                Canvas(rendersAsynchronously: false) { context, size in
                    Self.renderLivingNebula(
                        context: &context,
                        size: size,
                        state: state,
                        time: t,
                        hovering: hovering,
                        pressing: pressing
                    )
                }
            }
            .frame(width: MiniDockVisualState.panelSize.width, height: MiniDockVisualState.panelSize.height)
            .scaleEffect(interactiveScale)
            .opacity(presented ? (hovering || state != .idle ? 0.99 : 0.95) : 0.0)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.74),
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

            // Compact hover stop button when Jarvis is actively controlling the Mac or speaking
            if presented && hovering && canStop {
                Button {
                    if let onStop {
                        onStop()
                    } else {
                        vm.stopCurrentTask()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color(red: 0.92, green: 0.24, blue: 0.24))
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle()
                                    .stroke(Color.black.opacity(0.65), lineWidth: 1.0)
                            )
                        Image(systemName: "stop.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .offset(x: 13, y: 13)
                .help("停止当前任务（Esc）")
                .accessibilityLabel("停止当前任务")
            }
        }
        .frame(width: MiniDockVisualState.panelSize.width, height: MiniDockVisualState.panelSize.height)
        .contentShape(Circle().inset(by: max(4, MiniDockVisualState.haloPadding - 4)))
        .onHover { hovering = $0 }
        .help("\(state.statusTitle)\n点击展开 · 右键菜单 · 拖拽停靠\(canStop ? " · 悬停右下角一键停止" : "")")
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
            if canStop {
                Button("停止当前任务    Esc", role: .destructive) {
                    if let onStop {
                        onStop()
                    } else {
                        vm.stopCurrentTask()
                    }
                }
                Divider()
            }
            Button("展开对话指令    ⌥ 空格", action: expand)
            if let openCanvas {
                Button("打开悬浮涂鸦画板") { openCanvas(nil) }
                Button("全局透明屏幕批注") { openCanvas(.transparentOverlay) }
            }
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

    // MARK: - Unified 5-State Cosmic Nebula Palette & Bounded 68x68 Canvas Renderer

    private struct NebulaTheme {
        let primary: Color
        let secondary: Color
        let accent: Color
        let core: Color
        let baseDark: Color
        let swirlSpeed: Double
        let driftAmp: Double
        let glowStrength: Double
        let showRipples: Bool
        let showStardust: Bool
        let showWarningDot: Bool
        let warningDotColor: Color
    }

    private static func theme(for state: MacNebulaOrbState) -> NebulaTheme {
        switch state {
        case .idle:
            return NebulaTheme(
                primary: Color(red: 0.14, green: 0.66, blue: 0.90),
                secondary: Color(red: 0.12, green: 0.34, blue: 0.72),
                accent: Color(red: 0.30, green: 0.92, blue: 0.92),
                core: Color(red: 0.74, green: 0.97, blue: 1.0),
                baseDark: Color(red: 0.04, green: 0.10, blue: 0.20),
                swirlSpeed: 0.48,
                driftAmp: 0.11,
                glowStrength: 0.74,
                showRipples: false,
                showStardust: true,
                showWarningDot: false,
                warningDotColor: .clear
            )
        case .listening:
            return NebulaTheme(
                primary: Color(red: 0.16, green: 0.95, blue: 0.78),
                secondary: Color(red: 0.14, green: 0.76, blue: 0.98),
                accent: Color(red: 0.56, green: 1.0, blue: 0.92),
                core: Color.white,
                baseDark: Color(red: 0.03, green: 0.14, blue: 0.18),
                swirlSpeed: 1.45,
                driftAmp: 0.14,
                glowStrength: 0.95,
                showRipples: true,
                showStardust: true,
                showWarningDot: false,
                warningDotColor: .clear
            )
        case .working(let kind):
            switch kind {
            case .thinking:
                return NebulaTheme(
                    primary: Color(red: 0.48, green: 0.38, blue: 1.0),
                    secondary: Color(red: 0.18, green: 0.78, blue: 0.98),
                    accent: Color(red: 0.74, green: 0.46, blue: 1.0),
                    core: Color(red: 0.86, green: 0.94, blue: 1.0),
                    baseDark: Color(red: 0.08, green: 0.07, blue: 0.22),
                    swirlSpeed: 2.15,
                    driftAmp: 0.16,
                    glowStrength: 0.94,
                    showRipples: false,
                    showStardust: true,
                    showWarningDot: false,
                    warningDotColor: .clear
                )
            case .looking:
                return NebulaTheme(
                    primary: Color(red: 0.10, green: 0.86, blue: 0.94),
                    secondary: Color(red: 0.26, green: 0.88, blue: 0.68),
                    accent: Color(red: 0.46, green: 0.48, blue: 1.0),
                    core: Color(red: 0.86, green: 1.0, blue: 0.98),
                    baseDark: Color(red: 0.04, green: 0.14, blue: 0.20),
                    swirlSpeed: 2.25,
                    driftAmp: 0.16,
                    glowStrength: 0.94,
                    showRipples: true,
                    showStardust: true,
                    showWarningDot: false,
                    warningDotColor: .clear
                )
            case .acting:
                return NebulaTheme(
                    primary: Color(red: 0.56, green: 0.36, blue: 1.0),
                    secondary: Color(red: 0.18, green: 0.90, blue: 0.92),
                    accent: Color(red: 0.34, green: 0.66, blue: 1.0),
                    core: Color(red: 0.90, green: 0.98, blue: 1.0),
                    baseDark: Color(red: 0.08, green: 0.08, blue: 0.24),
                    swirlSpeed: 2.65,
                    driftAmp: 0.18,
                    glowStrength: 0.98,
                    showRipples: false,
                    showStardust: true,
                    showWarningDot: false,
                    warningDotColor: .clear
                )
            case .drawing:
                return NebulaTheme(
                    primary: Color(red: 0.92, green: 0.36, blue: 0.80),
                    secondary: Color(red: 0.46, green: 0.42, blue: 1.0),
                    accent: Color(red: 0.28, green: 0.88, blue: 0.98),
                    core: Color(red: 1.0, green: 0.95, blue: 0.88),
                    baseDark: Color(red: 0.14, green: 0.06, blue: 0.20),
                    swirlSpeed: 2.40,
                    driftAmp: 0.18,
                    glowStrength: 0.96,
                    showRipples: false,
                    showStardust: true,
                    showWarningDot: false,
                    warningDotColor: .clear
                )
            }
        case .speaking:
            return NebulaTheme(
                primary: Color(red: 1.0, green: 0.78, blue: 0.36),
                secondary: Color(red: 0.36, green: 0.86, blue: 0.98),
                accent: Color(red: 1.0, green: 0.62, blue: 0.30),
                core: Color(red: 1.0, green: 0.97, blue: 0.88),
                baseDark: Color(red: 0.16, green: 0.12, blue: 0.08),
                swirlSpeed: 1.65,
                driftAmp: 0.15,
                glowStrength: 0.94,
                showRipples: true,
                showStardust: true,
                showWarningDot: false,
                warningDotColor: .clear
            )
        case .warning(let reason):
            let dot = reason == .pendingConfirmation
                ? Color(red: 0.98, green: 0.72, blue: 0.24)
                : Color(red: 0.95, green: 0.42, blue: 0.34)
            return NebulaTheme(
                primary: Color(red: 0.92, green: 0.60, blue: 0.22),
                secondary: Color(red: 0.46, green: 0.34, blue: 0.24),
                accent: Color(red: 0.98, green: 0.78, blue: 0.36),
                core: Color(red: 1.0, green: 0.90, blue: 0.72),
                baseDark: Color(red: 0.15, green: 0.10, blue: 0.06),
                swirlSpeed: 0.42,
                driftAmp: 0.07,
                glowStrength: 0.68,
                showRipples: false,
                showStardust: false,
                showWarningDot: true,
                warningDotColor: dot
            )
        }
    }

    /// Renders the Living Nebula Orb strictly inside a safe circular envelope (max radius <= 26.5 pt on a 68x68 canvas)
    /// so all 4 outer borders remain 100% transparent (`alpha == 0`) with zero square box clipping.
    static func renderLivingNebula(
        context: inout GraphicsContext,
        size: CGSize,
        state: MacNebulaOrbState,
        time t: Double,
        hovering: Bool,
        pressing: Bool
    ) {
        let th = theme(for: state)
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let maxSafeR = min(size.width, size.height) * 0.5 - 7.5 // 26.5 pt on 68x68 -> >= 7.5 pt pure alpha=0 border
        let baseR: CGFloat = min(14.5, maxSafeR * 0.56)
        let phase = t * th.swirlSpeed
        let breath = 1.0 + 0.055 * sin(t * (th.swirlSpeed * 0.85 + 0.75))
        let energy: Double = {
            switch state {
            case .listening: return 0.52 + 0.16 * sin(t * 3.8)
            case .speaking: return 0.48 + 0.20 * sin(t * 4.6)
            case .working: return 0.62 + 0.18 * sin(t * 2.8)
            case .idle: return hovering ? 0.24 : 0.12
            case .warning: return 0.14 + 0.10 * (0.5 + 0.5 * sin(t * 2.2))
            }
        }()

        // 1. Bounded soft cosmic outer halo (hits exact alpha 0 at <= 25 pt)
        let haloR = min(maxSafeR - 1.5, baseR * CGFloat(1.52 + 0.12 * energy) * CGFloat(breath))
        let haloRect = CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)
        context.fill(
            Path(ellipseIn: haloRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: th.primary.opacity(0.32 * th.glowStrength), location: 0.0),
                    .init(color: th.secondary.opacity(0.16 * th.glowStrength), location: 0.55),
                    .init(color: .clear, location: 1.0)
                ]),
                center: center,
                startRadius: baseR * 0.2,
                endRadius: haloR
            )
        )

        // 2. Deep-space translucent orb core disc (ensures rich contrast on light/dark macOS wallpapers & centerAlpha > 0.90)
        let baseDiscR = baseR * CGFloat(1.12 * breath)
        let baseDiscRect = CGRect(
            x: center.x - baseDiscR,
            y: center.y - baseDiscR,
            width: baseDiscR * 2,
            height: baseDiscR * 2
        )
        context.fill(
            Path(ellipseIn: baseDiscRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: th.baseDark.opacity(0.95), location: 0.0),
                    .init(color: th.baseDark.opacity(0.84), location: 0.62),
                    .init(color: th.secondary.opacity(0.32), location: 0.84),
                    .init(color: .clear, location: 1.0)
                ]),
                center: center,
                startRadius: 0,
                endRadius: baseDiscR
            )
        )

        // 3. Acoustic expanding wave ripples (Listening / Speaking / Looking), strictly clamped <= maxSafeR
        if th.showRipples {
            let rippleCount = 2
            for idx in 0..<rippleCount {
                let progress = (t * (0.65 + energy * 0.32) + Double(idx) / Double(rippleCount))
                    .truncatingRemainder(dividingBy: 1.0)
                let radius = min(maxSafeR, baseR * CGFloat(0.95 + progress * 0.78))
                let alpha = (1.0 - progress) * (1.0 - progress) * (0.42 + energy * 0.30)
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(th.accent.opacity(alpha)),
                    lineWidth: 1.1 + (1.0 - progress) * 0.8
                )
            }
        }

        // 4. Additive volumetric nebula lobes, swirling fluid ribbons, luminous core, and micro-stardust
        context.drawLayer { layer in
            layer.blendMode = .plusLighter

            let lobeColors: [Color] = [th.primary, th.secondary, th.accent, th.primary, th.accent, th.secondary, th.core]
            let lobeCount = lobeColors.count
            for i in 0..<lobeCount {
                let fi = Double(i)
                let dir: Double = i.isMultiple(of: 2) ? 0.90 : -0.72
                let angle = phase * dir + fi * (2.0 * .pi / Double(lobeCount))
                let orbit = min(maxSafeR * 0.18, baseR * CGFloat(th.driftAmp + 0.11 * sin(phase * 0.65 + fi * 1.7) + 0.05 * energy))
                let cx = center.x + CGFloat(cos(angle)) * orbit
                let cy = center.y + CGFloat(sin(angle * 1.15 + fi * 0.5)) * orbit * 0.92
                let stretch = 1.0 + 0.16 * sin(phase * 0.9 + fi * 2.1)
                let maxLobeR = maxSafeR - orbit - 2.0
                let rx = min(maxLobeR, baseR * CGFloat((0.64 + 0.10 * energy) * stretch * breath))
                let ry = min(maxLobeR, baseR * CGFloat((0.60 + 0.08 * energy) / sqrt(stretch) * breath))
                let lobeCenter = CGPoint(x: cx, y: cy)
                let lobeRect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
                let baseAlpha: Double = (i == lobeCount - 1) ? 0.42 : 0.48
                let alpha = baseAlpha * th.glowStrength
                let color = lobeColors[i]
                layer.fill(
                    Path(ellipseIn: lobeRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            color.opacity(alpha),
                            color.opacity(alpha * 0.36),
                            .clear
                        ]),
                        center: lobeCenter,
                        startRadius: 0,
                        endRadius: max(rx, ry)
                    )
                )
            }

            // Swirling harmonic fluid ribbons
            let ribbonCount = state.isBusy ? 3 : 2
            let segments = 56
            for rIdx in 0..<ribbonCount {
                let v = Double(rIdx) / Double(max(1, ribbonCount - 1))
                let ribbonRadius = Double(baseR) * (0.66 + 0.16 * v + 0.08 * energy) * breath
                var path = Path()
                for s in 0...segments {
                    let a = Double(s) * 2.0 * .pi / Double(segments)
                    let h1 = sin(a * 3.0 + phase * 1.3 + v * 2.4)
                    let h2 = 0.50 * cos(a * 5.0 - phase * 1.6 + v * 3.1)
                    let h3 = 0.25 * sin(a * 2.0 + phase * 0.8 - v * 1.9)
                    let wobble = (h1 + h2 + h3) * Double(baseR) * (0.07 + 0.07 * energy)
                    let rad = min(Double(maxSafeR - 2.0), ribbonRadius + wobble)
                    let pt = CGPoint(x: center.x + CGFloat(rad * cos(a)), y: center.y + CGFloat(rad * sin(a)))
                    if s == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                path.closeSubpath()
                let strokeColor: Color = rIdx == 0 ? th.accent : (rIdx == 1 ? th.primary : th.secondary)
                layer.stroke(path, with: .color(strokeColor.opacity(0.24 * th.glowStrength)), lineWidth: 2.8)
                layer.stroke(path, with: .color(strokeColor.opacity(0.62 * th.glowStrength)), lineWidth: 0.9)
            }

            // Luminous inner nebula heart
            let pressBoost = pressing ? 0.08 : 0.0
            let coreR = baseR * CGFloat((0.50 + 0.12 * energy + pressBoost) * breath)
            let coreRect = CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
            layer.fill(
                Path(ellipseIn: coreRect),
                with: .radialGradient(
                    Gradient(colors: [
                        th.core.opacity(0.92 * th.glowStrength),
                        th.accent.opacity(0.48 * th.glowStrength),
                        .clear
                    ]),
                    center: center,
                    startRadius: 0,
                    endRadius: coreR
                )
            )

            // Orbiting stardust micro-particles (strictly bounded inside maxSafeR - 2)
            if th.showStardust {
                let moteCount = state.isBusy ? 10 : 6
                for m in 0..<moteCount {
                    let fm = Double(m)
                    let speedMod = 0.65 + 0.16 * fm.truncatingRemainder(dividingBy: 3.0)
                    let orbitAngle = phase * speedMod + fm * 1.13
                    let radialFactor = 0.45 + 0.48 * (0.5 + 0.5 * sin(phase * 0.75 + fm * 2.3))
                    let dist = min(Double(maxSafeR - 2.5), Double(baseR) * radialFactor * (1.0 + 0.18 * energy))
                    let mx = center.x + CGFloat(cos(orbitAngle) * dist)
                    let my = center.y + CGFloat(sin(orbitAngle) * dist)
                    let pulse = 0.38 + 0.62 * (0.5 + 0.5 * sin(t * 2.8 + fm * 1.9))
                    let moteSize = CGFloat(1.2 + 1.1 * pulse)
                    let moteRect = CGRect(
                        x: mx - moteSize * 0.5,
                        y: my - moteSize * 0.5,
                        width: moteSize,
                        height: moteSize
                    )
                    layer.fill(
                        Path(ellipseIn: moteRect),
                        with: .color(th.core.opacity(0.72 * pulse * th.glowStrength))
                    )
                }
            }
        }

        // 5. Subtle glass specular rim on hover for crisp tactile feedback (well inside maxSafeR)
        if hovering {
            let rimR = baseR * 1.14
            let rimRect = CGRect(x: center.x - rimR, y: center.y - rimR, width: rimR * 2, height: rimR * 2)
            context.stroke(
                Path(ellipseIn: rimRect),
                with: .color(Color.white.opacity(0.32)),
                lineWidth: 0.9
            )
        }

        // 6. Subtle amber warning badge for pending confirmation / service issue
        if th.showWarningDot {
            let dotR: CGFloat = 3.6
            let dotCenter = CGPoint(x: center.x + baseR * 0.85, y: center.y - baseR * 0.85)
            let dotRect = CGRect(x: dotCenter.x - dotR, y: dotCenter.y - dotR, width: dotR * 2, height: dotR * 2)
            context.fill(Path(ellipseIn: dotRect), with: .color(th.warningDotColor))
            context.stroke(Path(ellipseIn: dotRect), with: .color(Color.black.opacity(0.65)), lineWidth: 1.0)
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
