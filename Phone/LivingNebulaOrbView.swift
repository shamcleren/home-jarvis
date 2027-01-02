import SwiftUI
import UIKit

// MARK: - Living Nebula Visual State & Low-Power Animation Policy

enum NebulaWorkKind: Equatable, Sendable {
    case thinking
    case looking
    case acting
    case drawing
}

enum NebulaOrbVisualState: Equatable, Sendable {
    case idle
    case listening(cancelling: Bool)
    case working(kind: NebulaWorkKind, label: String)
    case speaking
    case offlineOrWarning(label: String)

    var isBusy: Bool {
        switch self {
        case .working, .speaking:
            return true
        case .idle, .listening, .offlineOrWarning:
            return false
        }
    }
}

struct NebulaAnimationPolicy: Equatable, Sendable {
    let paused: Bool
    let minimumInterval: TimeInterval

    static func resolve(
        state: NebulaOrbVisualState,
        isForeground: Bool,
        reduceMotion: Bool
    ) -> NebulaAnimationPolicy {
        guard isForeground, !reduceMotion else {
            return NebulaAnimationPolicy(paused: true, minimumInterval: 1.0)
        }
        switch state {
        case .idle, .offlineOrWarning:
            // Restrained 20 fps breathing drift to keep battery draw minimal while staying alive.
            return NebulaAnimationPolicy(paused: false, minimumInterval: 1.0 / 20.0)
        case .working:
            // Smooth 45 fps swirling cosmic nebula vortex.
            return NebulaAnimationPolicy(paused: false, minimumInterval: 1.0 / 45.0)
        case .listening, .speaking:
            // Crisp 60 fps audio-reactive ripples and luminous pulse.
            return NebulaAnimationPolicy(paused: false, minimumInterval: 1.0 / 60.0)
        }
    }
}

enum NebulaOrbStateResolver {
    struct Inputs: Sendable {
        var isRecording: Bool
        var isCancelling: Bool
        var isSpeaking: Bool
        var isSending: Bool
        var isVerifying: Bool
        var isHandsFreeEnabled: Bool
        var isHandsFreeListening: Bool
        var activeStage: String?
        var activeActivity: JarvisActivity?
        var isConnected: Bool
        var hasPendingDecision: Bool
        var errorHint: String?
        var connectionError: String?
    }

    static func resolve(_ input: Inputs) -> NebulaOrbVisualState {
        if input.isRecording {
            return .listening(cancelling: input.isCancelling)
        }
        if input.isSpeaking {
            return .speaking
        }
        let trimmedStage = input.activeStage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input.isVerifying {
            return .working(kind: .thinking, label: "正在验证 Mac 配对…")
        }
        if input.isSending || !trimmedStage.isEmpty {
            let (kind, label) = classifyWork(stage: trimmedStage, activity: input.activeActivity)
            return .working(kind: kind, label: label)
        }
        if input.isHandsFreeEnabled && input.isHandsFreeListening {
            return .listening(cancelling: false)
        }
        if !input.isConnected {
            let raw = input.connectionError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .offlineOrWarning(label: raw.isEmpty ? "与 Mac 断开连接 · 轻点重连" : raw)
        }
        if input.hasPendingDecision {
            return .offlineOrWarning(label: "请确认操作")
        }
        if let err = input.errorHint?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return .offlineOrWarning(label: err)
        }
        return .idle
    }

    static func classifyWork(stage: String, activity: JarvisActivity?) -> (NebulaWorkKind, String) {
        let lower = stage.lowercased()
        let drawingHints = ["画", "生图", "绘图", "图像", "涂鸦", "渲染", "image", "draw"]
        if drawingHints.contains(where: { lower.contains($0) }) {
            return (.drawing, stage.isEmpty ? "正在画图…" : stage)
        }
        let lookingHints = ["看", "摄像头", "截屏", "画面", "视觉", "屏幕", "camera", "vision"]
        if activity == .looking || lookingHints.contains(where: { lower.contains($0) }) {
            return (.looking, stage.isEmpty ? "正在看画面…" : stage)
        }
        let actingHints = ["操控", "打开", "播放", "点击", "执行", "设备", "灯光", "窗口", "搜索", "发送", "mac"]
        if activity == .acting || actingHints.contains(where: { lower.contains($0) }) {
            return (.acting, stage.isEmpty ? "正在操控 Mac…" : stage)
        }
        let label = stage.isEmpty ? "思考中…" : stage
        return (.thinking, label)
    }

    /// Crisp 1-line status copy directly underneath the Living Nebula Orb.
    static func statusLine(
        for state: NebulaOrbVisualState,
        handsFreeEnabled: Bool,
        isCompact: Bool
    ) -> String {
        switch state {
        case .idle:
            return isCompact ? "按住云团说话" : "按住云团说话 · 轻点开启免按键"
        case .listening(let cancelling):
            if cancelling {
                return "松手取消"
            }
            return handsFreeEnabled ? "免按键监听中 · 轻点关闭" : "我在听… 上滑取消"
        case .working(_, let label):
            return label
        case .speaking:
            return "正在说话 · 轻点打断"
        case .offlineOrWarning(let label):
            return label
        }
    }
}

// MARK: - Unified Orb Gesture State Machine (Tap vs Hold >=220ms vs Slide-Up Cancel)

struct OrbGestureStateMachine: Equatable, Sendable {
    static let holdThresholdSeconds: TimeInterval = 0.22
    static let cancelDragDistance: Double = 65.0

    enum Phase: Equatable, Sendable {
        case idle
        case pressing(startedAt: TimeInterval, startY: Double, wasBusy: Bool)
        case holding(startedAt: TimeInterval, startY: Double, cancelling: Bool)
    }

    enum Action: Equatable, Sendable {
        case visualPressChanged(Bool)
        case cancelZoneChanged(Bool)
        case hapticTap
        case hapticHoldStart
        case hapticCancelToggle
        case beginVoiceCapture
        case endVoiceCapture(cancel: Bool)
        case tapInterrupt
        case tapWhenIdle
    }

    private(set) var phase: Phase = .idle

    mutating func touchDown(at now: TimeInterval, y: Double, isBusy: Bool) -> [Action] {
        guard phase == .idle else { return [] }
        phase = .pressing(startedAt: now, startY: y, wasBusy: isBusy)
        return [.visualPressChanged(true)]
    }

    mutating func holdTimerFired(at now: TimeInterval) -> [Action] {
        guard case let .pressing(startedAt, startY, _) = phase else { return [] }
        guard now - startedAt >= Self.holdThresholdSeconds - 0.005 else { return [] }
        phase = .holding(startedAt: startedAt, startY: startY, cancelling: false)
        return [.hapticHoldStart, .beginVoiceCapture]
    }

    mutating func touchMoved(at now: TimeInterval, y: Double) -> [Action] {
        switch phase {
        case .idle:
            return []
        case let .pressing(startedAt, startY, _):
            if (y - startY) < -Self.cancelDragDistance {
                phase = .idle
                return [.visualPressChanged(false), .cancelZoneChanged(false)]
            }
            if now - startedAt >= Self.holdThresholdSeconds {
                phase = .holding(startedAt: startedAt, startY: startY, cancelling: false)
                return [.hapticHoldStart, .beginVoiceCapture]
            }
            return []
        case let .holding(startedAt, startY, cancelling):
            let nowCancelling = (y - startY) < -Self.cancelDragDistance
            guard nowCancelling != cancelling else { return [] }
            phase = .holding(startedAt: startedAt, startY: startY, cancelling: nowCancelling)
            return [.hapticCancelToggle, .cancelZoneChanged(nowCancelling)]
        }
    }

    mutating func touchUp(at now: TimeInterval, y: Double) -> [Action] {
        switch phase {
        case .idle:
            return []
        case let .pressing(_, startY, wasBusy):
            phase = .idle
            if (y - startY) < -Self.cancelDragDistance {
                return [.visualPressChanged(false)]
            }
            if wasBusy {
                return [.visualPressChanged(false), .hapticTap, .tapInterrupt]
            }
            return [.visualPressChanged(false), .hapticTap, .tapWhenIdle]
        case let .holding(_, startY, cancelling):
            phase = .idle
            let finalCancel = cancelling || ((y - startY) < -Self.cancelDragDistance)
            return [.visualPressChanged(false), .cancelZoneChanged(false), .endVoiceCapture(cancel: finalCancel)]
        }
    }

    mutating func touchCancelled() -> [Action] {
        switch phase {
        case .idle:
            return []
        case .pressing:
            phase = .idle
            return [.visualPressChanged(false), .cancelZoneChanged(false)]
        case .holding:
            phase = .idle
            return [.visualPressChanged(false), .cancelZoneChanged(false), .endVoiceCapture(cancel: true)]
        }
    }
}

// MARK: - UIKit Touch Surface (Window-Space Drag + Guaranteed System Cancellation Safety)

struct OrbTouchSurface: UIViewRepresentable {
    var isBusy: Bool
    var enabled: Bool
    var onVisualPressChange: (Bool) -> Void
    var onCancelZoneChange: (Bool) -> Void
    var onBeginHoldVoice: () -> Void
    var onEndHoldVoice: (Bool) -> Void
    var onTapInterrupt: () -> Void
    var onTapIdle: () -> Void

    func makeUIView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = false
        view.isExclusiveTouch = true
        updateCallbacks(view)
        return view
    }

    func updateUIView(_ uiView: TouchSurfaceView, context: Context) {
        updateCallbacks(uiView)
        if !enabled {
            uiView.cancelIfNeeded()
        }
    }

    private func updateCallbacks(_ view: TouchSurfaceView) {
        view.isBusyProvider = { isBusy }
        view.interactionEnabled = enabled
        view.onVisualPressChange = onVisualPressChange
        view.onCancelZoneChange = onCancelZoneChange
        view.onBeginHoldVoice = onBeginHoldVoice
        view.onEndHoldVoice = onEndHoldVoice
        view.onTapInterrupt = onTapInterrupt
        view.onTapIdle = onTapIdle
    }

    final class TouchSurfaceView: UIView {
        var isBusyProvider: () -> Bool = { false }
        var interactionEnabled = true
        var onVisualPressChange: ((Bool) -> Void)?
        var onCancelZoneChange: ((Bool) -> Void)?
        var onBeginHoldVoice: (() -> Void)?
        var onEndHoldVoice: ((Bool) -> Void)?
        var onTapInterrupt: (() -> Void)?
        var onTapIdle: (() -> Void)?

        private var stateMachine = OrbGestureStateMachine()
        private var holdTimer: DispatchWorkItem?
        private let lightImpact = UIImpactFeedbackGenerator(style: .light)
        private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
        private let selection = UISelectionFeedbackGenerator()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                lightImpact.prepare()
                mediumImpact.prepare()
            } else {
                cancelIfNeeded()
            }
        }

        func cancelIfNeeded() {
            holdTimer?.cancel()
            holdTimer = nil
            let actions = stateMachine.touchCancelled()
            dispatch(actions)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard interactionEnabled, let touch = touches.first else { return }
            let now = CACurrentMediaTime()
            let y = Double(touch.location(in: window).y)
            let actions = stateMachine.touchDown(at: now, y: y, isBusy: isBusyProvider())
            guard !actions.isEmpty else { return }
            lightImpact.prepare()
            mediumImpact.prepare()
            selection.prepare()
            dispatch(actions)

            holdTimer?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let promoted = self.stateMachine.holdTimerFired(at: CACurrentMediaTime())
                self.dispatch(promoted)
            }
            holdTimer = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + OrbGestureStateMachine.holdThresholdSeconds,
                execute: item
            )
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first else { return }
            let y = Double(touch.location(in: window).y)
            let actions = stateMachine.touchMoved(at: CACurrentMediaTime(), y: y)
            if stateMachine.phase == .idle {
                holdTimer?.cancel()
                holdTimer = nil
            }
            dispatch(actions)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            holdTimer?.cancel()
            holdTimer = nil
            let y = Double(touches.first?.location(in: window).y ?? 0)
            let actions = stateMachine.touchUp(at: CACurrentMediaTime(), y: y)
            dispatch(actions)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            cancelIfNeeded()
        }

        private func dispatch(_ actions: [OrbGestureStateMachine.Action]) {
            for action in actions {
                switch action {
                case .visualPressChanged(let pressed):
                    onVisualPressChange?(pressed)
                case .cancelZoneChanged(let cancelling):
                    onCancelZoneChange?(cancelling)
                case .hapticTap:
                    lightImpact.impactOccurred()
                    lightImpact.prepare()
                case .hapticHoldStart:
                    mediumImpact.impactOccurred(intensity: 0.85)
                    mediumImpact.prepare()
                case .hapticCancelToggle:
                    selection.selectionChanged()
                    selection.prepare()
                case .beginVoiceCapture:
                    onBeginHoldVoice?()
                case .endVoiceCapture(let cancel):
                    if !cancel {
                        lightImpact.impactOccurred(intensity: 0.65)
                    }
                    onEndHoldVoice?(cancel)
                case .tapInterrupt:
                    onTapInterrupt?()
                case .tapWhenIdle:
                    onTapIdle?()
                }
            }
        }
    }
}

// MARK: - Living Nebula Orb View (Pure SwiftUI TimelineView + Canvas)

struct LivingNebulaOrbView: View {
    let state: NebulaOrbVisualState
    var level: Float = 0
    var diameter: CGFloat = 196
    var isPressed: Bool = false
    var isForeground: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animationPolicy: NebulaAnimationPolicy {
        NebulaAnimationPolicy.resolve(
            state: state,
            isForeground: isForeground,
            reduceMotion: reduceMotion
        )
    }

    private var dynamicScale: CGFloat {
        switch state {
        case .listening(let cancelling):
            let reactive = CGFloat(min(1.0, max(0.0, level))) * 0.08
            return cancelling ? 0.94 : (1.07 + reactive)
        case .speaking:
            return 1.02 + CGFloat(min(1.0, max(0.0, level))) * 0.07
        case .working:
            return isPressed ? 0.96 : 1.02
        case .idle, .offlineOrWarning:
            return isPressed ? 0.95 : 1.0
        }
    }

    var body: some View {
        let policy = animationPolicy
        TimelineView(.animation(minimumInterval: policy.minimumInterval, paused: policy.paused)) { frame in
            let t = policy.paused ? 0.0 : frame.date.timeIntervalSinceReferenceDate
            let clampedLevel = Double(min(1.0, max(0.0, level)))
            Canvas(rendersAsynchronously: true) { context, size in
                renderNebula(context: &context, size: size, t: t, level: clampedLevel)
            }
        }
        .frame(width: diameter, height: diameter)
        .scaleEffect(dynamicScale)
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: dynamicScale)
        .animation(.easeInOut(duration: 0.35), value: state)
        .accessibilityHidden(true)
    }

    // MARK: - Palette & Motion Parameters per State

    private struct NebulaTheme {
        let primary: Color
        let secondary: Color
        let accent: Color
        let core: Color
        let swirlSpeed: Double
        let driftAmp: Double
        let glowStrength: Double
        let showRipples: Bool
        let showStardust: Bool
    }

    private var theme: NebulaTheme {
        switch state {
        case .idle:
            return NebulaTheme(
                primary: Color(red: 0.14, green: 0.66, blue: 0.88),
                secondary: Color(red: 0.12, green: 0.32, blue: 0.68),
                accent: Color(red: 0.30, green: 0.92, blue: 0.88),
                core: Color(red: 0.70, green: 0.96, blue: 1.0),
                swirlSpeed: 0.42,
                driftAmp: 0.11,
                glowStrength: 0.62,
                showRipples: false,
                showStardust: true
            )
        case .listening(let cancelling):
            if cancelling {
                return NebulaTheme(
                    primary: Color(red: 1.0, green: 0.46, blue: 0.24),
                    secondary: Color(red: 0.92, green: 0.22, blue: 0.30),
                    accent: Color(red: 1.0, green: 0.72, blue: 0.34),
                    core: Color(red: 1.0, green: 0.90, blue: 0.82),
                    swirlSpeed: 1.1,
                    driftAmp: 0.13,
                    glowStrength: 0.86,
                    showRipples: false,
                    showStardust: false
                )
            }
            return NebulaTheme(
                primary: Color(red: 0.16, green: 0.95, blue: 0.78),
                secondary: Color(red: 0.14, green: 0.76, blue: 0.98),
                accent: Color(red: 0.56, green: 1.0, blue: 0.92),
                core: Color.white,
                swirlSpeed: 1.35,
                driftAmp: 0.14,
                glowStrength: 0.92,
                showRipples: true,
                showStardust: true
            )
        case .working(let kind, _):
            switch kind {
            case .thinking:
                return NebulaTheme(
                    primary: Color(red: 0.46, green: 0.38, blue: 1.0),
                    secondary: Color(red: 0.18, green: 0.76, blue: 0.98),
                    accent: Color(red: 0.72, green: 0.44, blue: 1.0),
                    core: Color(red: 0.84, green: 0.92, blue: 1.0),
                    swirlSpeed: 1.75,
                    driftAmp: 0.18,
                    glowStrength: 0.92,
                    showRipples: false,
                    showStardust: true
                )
            case .acting:
                return NebulaTheme(
                    primary: Color(red: 0.26, green: 0.58, blue: 1.0),
                    secondary: Color(red: 0.20, green: 0.90, blue: 0.82),
                    accent: Color(red: 0.58, green: 0.40, blue: 1.0),
                    core: Color(red: 0.86, green: 0.98, blue: 1.0),
                    swirlSpeed: 2.15,
                    driftAmp: 0.20,
                    glowStrength: 0.95,
                    showRipples: false,
                    showStardust: true
                )
            case .looking:
                return NebulaTheme(
                    primary: Color(red: 0.08, green: 0.84, blue: 0.92),
                    secondary: Color(red: 0.24, green: 0.88, blue: 0.66),
                    accent: Color(red: 0.42, green: 0.48, blue: 1.0),
                    core: Color(red: 0.84, green: 1.0, blue: 0.98),
                    swirlSpeed: 1.85,
                    driftAmp: 0.17,
                    glowStrength: 0.92,
                    showRipples: true,
                    showStardust: true
                )
            case .drawing:
                return NebulaTheme(
                    primary: Color(red: 0.90, green: 0.36, blue: 0.78),
                    secondary: Color(red: 0.46, green: 0.42, blue: 1.0),
                    accent: Color(red: 0.28, green: 0.88, blue: 0.98),
                    core: Color(red: 1.0, green: 0.94, blue: 0.86),
                    swirlSpeed: 2.05,
                    driftAmp: 0.20,
                    glowStrength: 0.96,
                    showRipples: false,
                    showStardust: true
                )
            }
        case .speaking:
            return NebulaTheme(
                primary: Color(red: 1.0, green: 0.78, blue: 0.36),
                secondary: Color(red: 0.36, green: 0.86, blue: 0.98),
                accent: Color(red: 1.0, green: 0.62, blue: 0.32),
                core: Color(red: 1.0, green: 0.97, blue: 0.88),
                swirlSpeed: 1.45,
                driftAmp: 0.16,
                glowStrength: 0.94,
                showRipples: true,
                showStardust: true
            )
        case .offlineOrWarning:
            return NebulaTheme(
                primary: Color(red: 0.86, green: 0.56, blue: 0.24),
                secondary: Color(red: 0.32, green: 0.38, blue: 0.48),
                accent: Color(red: 0.95, green: 0.70, blue: 0.34),
                core: Color(red: 0.96, green: 0.84, blue: 0.68),
                swirlSpeed: 0.35,
                driftAmp: 0.07,
                glowStrength: 0.48,
                showRipples: false,
                showStardust: false
            )
        }
    }

    // MARK: - Multi-Layer Canvas Nebula Renderer

    private func renderNebula(
        context: inout GraphicsContext,
        size: CGSize,
        t: Double,
        level: Double
    ) {
        let th = theme
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let baseR = min(size.width, size.height) * 0.34
        let phase = t * th.swirlSpeed
        let breath = 1.0 + 0.055 * sin(t * (th.swirlSpeed * 0.9 + 0.6))
        let energy: Double
        switch state {
        case .listening(let cancelling):
            energy = cancelling ? 0.35 : max(0.24, level)
        case .speaking:
            energy = max(0.28, level)
        case .working:
            energy = 0.55 + 0.18 * sin(t * 2.1)
        case .idle:
            energy = 0.10
        case .offlineOrWarning:
            energy = 0.06
        }

        // 1. Ambient outer cosmic halo
        let haloRadius = baseR * (1.42 + 0.16 * energy) * breath
        let haloRect = CGRect(
            x: center.x - haloRadius,
            y: center.y - haloRadius,
            width: haloRadius * 2,
            height: haloRadius * 2
        )
        context.fill(
            Path(ellipseIn: haloRect),
            with: .radialGradient(
                Gradient(colors: [
                    th.primary.opacity(0.30 * th.glowStrength),
                    th.secondary.opacity(0.14 * th.glowStrength),
                    Color.clear
                ]),
                center: center,
                startRadius: baseR * 0.1,
                endRadius: haloRadius
            )
        )

        // 2. Listening / Speaking expanding acoustic wave ripples
        if th.showRipples {
            let rippleCount = 3
            for idx in 0..<rippleCount {
                let progress = (t * (0.58 + energy * 0.38) + Double(idx) / Double(rippleCount))
                    .truncatingRemainder(dividingBy: 1.0)
                let radius = baseR * (0.76 + progress * (0.62 + energy * 0.24))
                let alpha = (1.0 - progress) * (1.0 - progress) * (0.28 + energy * 0.38)
                let rippleRect = CGRect(
                    x: center.x - radius,
                    y: center.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                context.stroke(
                    Path(ellipseIn: rippleRect),
                    with: .color(th.accent.opacity(alpha)),
                    lineWidth: 1.2 + (1.0 - progress) * 1.4
                )
            }
        }

        // 3. Soft additive volumetric nebula layers (broken into helpers for fast Swift type-checking)
        context.drawLayer { layer in
            layer.blendMode = .plusLighter
            drawNebulaLobes(layer: &layer, theme: th, center: center, baseR: baseR, phase: phase, breath: breath, energy: energy)
            drawFluidRibbons(layer: &layer, theme: th, center: center, baseR: baseR, phase: phase, breath: breath, energy: energy)
            drawInnerCore(layer: &layer, theme: th, center: center, baseR: baseR, breath: breath, energy: energy)
            if th.showStardust {
                drawStardust(layer: &layer, theme: th, center: center, baseR: baseR, t: t, phase: phase, energy: energy)
            }
        }
    }

    private func drawNebulaLobes(
        layer: inout GraphicsContext,
        theme th: NebulaTheme,
        center: CGPoint,
        baseR: CGFloat,
        phase: Double,
        breath: Double,
        energy: Double
    ) {
        let lobeColors: [Color] = [th.primary, th.secondary, th.accent, th.primary, th.accent, th.secondary, th.core]
        let lobeCount = lobeColors.count
        for i in 0..<lobeCount {
            let fi = Double(i)
            let dir: Double = i.isMultiple(of: 2) ? 0.85 : -0.68
            let angle = phase * dir + fi * (2.0 * .pi / Double(lobeCount))
            let orbit = baseR * CGFloat(th.driftAmp + 0.14 * sin(phase * 0.63 + fi * 1.7) + 0.08 * energy)
            let cx = center.x + CGFloat(cos(angle)) * orbit
            let cy = center.y + CGFloat(sin(angle * 1.15 + fi * 0.5)) * orbit * 0.92
            let stretch = 1.0 + 0.18 * sin(phase * 0.9 + fi * 2.1)
            let rx = baseR * CGFloat((0.58 + 0.12 * energy) * stretch * breath)
            let ry = baseR * CGFloat((0.54 + 0.10 * energy) / sqrt(stretch) * breath)
            let lobeCenter = CGPoint(x: cx, y: cy)
            let lobeRect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
            let baseAlpha: Double = (i == lobeCount - 1) ? 0.34 : 0.42
            let alpha = baseAlpha * th.glowStrength
            let color = lobeColors[i]
            layer.fill(
                Path(ellipseIn: lobeRect),
                with: .radialGradient(
                    Gradient(colors: [
                        color.opacity(alpha),
                        color.opacity(alpha * 0.38),
                        Color.clear
                    ]),
                    center: lobeCenter,
                    startRadius: 0,
                    endRadius: max(rx, ry)
                )
            )
        }
    }

    private func drawFluidRibbons(
        layer: inout GraphicsContext,
        theme th: NebulaTheme,
        center: CGPoint,
        baseR: CGFloat,
        phase: Double,
        breath: Double,
        energy: Double
    ) {
        let ribbonCount = state.isBusy ? 3 : 2
        let segments = 72
        for rIdx in 0..<ribbonCount {
            let v = Double(rIdx) / Double(max(1, ribbonCount - 1))
            let ribbonRadius = Double(baseR) * (0.64 + 0.18 * v + 0.10 * energy) * breath
            var path = Path()
            for s in 0...segments {
                let a = Double(s) * 2.0 * .pi / Double(segments)
                let h1 = sin(a * 3.0 + phase * 1.25 + v * 2.4)
                let h2 = 0.52 * cos(a * 5.0 - phase * 1.55 + v * 3.1)
                let h3 = 0.25 * sin(a * 2.0 + phase * 0.8 - v * 1.9)
                let wobble = (h1 + h2 + h3) * Double(baseR) * (0.075 + 0.085 * energy)
                let rad = ribbonRadius + wobble
                let pt = CGPoint(x: center.x + CGFloat(rad * cos(a)), y: center.y + CGFloat(rad * sin(a)))
                if s == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            let strokeColor: Color = rIdx == 0 ? th.accent : (rIdx == 1 ? th.primary : th.secondary)
            layer.stroke(path, with: .color(strokeColor.opacity(0.22 * th.glowStrength)), lineWidth: 5.5)
            layer.stroke(path, with: .color(strokeColor.opacity(0.55 * th.glowStrength)), lineWidth: 1.4)
        }
    }

    private func drawInnerCore(
        layer: inout GraphicsContext,
        theme th: NebulaTheme,
        center: CGPoint,
        baseR: CGFloat,
        breath: Double,
        energy: Double
    ) {
        let pressBoost: Double = isPressed ? 0.08 : 0.0
        let coreRadius = baseR * CGFloat((0.44 + 0.14 * energy + pressBoost) * breath)
        let coreRect = CGRect(
            x: center.x - coreRadius,
            y: center.y - coreRadius,
            width: coreRadius * 2,
            height: coreRadius * 2
        )
        layer.fill(
            Path(ellipseIn: coreRect),
            with: .radialGradient(
                Gradient(colors: [
                    th.core.opacity(0.85 * th.glowStrength),
                    th.accent.opacity(0.45 * th.glowStrength),
                    Color.clear
                ]),
                center: center,
                startRadius: 0,
                endRadius: coreRadius
            )
        )
    }

    private func drawStardust(
        layer: inout GraphicsContext,
        theme th: NebulaTheme,
        center: CGPoint,
        baseR: CGFloat,
        t: Double,
        phase: Double,
        energy: Double
    ) {
        let moteCount = state.isBusy ? 12 : 8
        let sizeFactor = Double(diameter / 180.0).clamped(to: 0.72...1.15)
        for m in 0..<moteCount {
            let fm = Double(m)
            let speedMod = 0.55 + 0.12 * fm.truncatingRemainder(dividingBy: 3.0)
            let orbitAngle = phase * speedMod + fm * 1.13
            let radialFactor = 0.42 + 0.46 * (0.5 + 0.5 * sin(phase * 0.7 + fm * 2.3))
            let dist = Double(baseR) * radialFactor * (1.0 + 0.15 * energy)
            let mx = center.x + CGFloat(cos(orbitAngle) * dist)
            let my = center.y + CGFloat(sin(orbitAngle) * dist)
            let pulse = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * 2.6 + fm * 1.9))
            let moteSize = CGFloat((1.6 + 1.4 * pulse) * sizeFactor)
            let moteRect = CGRect(
                x: mx - moteSize * 0.5,
                y: my - moteSize * 0.5,
                width: moteSize,
                height: moteSize
            )
            layer.fill(
                Path(ellipseIn: moteRect),
                with: .color(th.core.opacity(0.55 * pulse * th.glowStrength))
            )
        }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, self))
    }
}
