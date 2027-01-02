import AppKit
import Carbon.HIToolbox
import JarvisCore
import QuartzCore

/// Deterministic pure-Swift state machine for the Mac autonomous desktop agent HUD & visual perception overlay.
struct DesktopAgentHUDState: Equatable, Sendable {
    var isVisible: Bool = false
    var isRunning: Bool = false
    var phase: DesktopAgentVisualEvent.Phase? = nil
    var stepIndex: Int = 0
    var maxSteps: Int = 0
    var goal: String = ""
    var summary: String = ""
    var actionKind: String = ""
    var targetPoint: CGPoint? = nil
    var targetRect: CGRect? = nil

    static let terminalFadeDelaySeconds: TimeInterval = 1.2

    var showsStopButton: Bool {
        isVisible && isRunning
    }

    var showsTargetHighlight: Bool {
        guard isVisible, let phase else { return false }
        return (phase == .highlighting || phase == .acting) && (targetPoint != nil || targetRect != nil)
    }

    var resolvedFocusPoint: CGPoint? {
        if let targetPoint {
            return targetPoint
        }
        if let targetRect, !targetRect.isNull, !targetRect.isEmpty {
            return CGPoint(x: targetRect.midX, y: targetRect.midY)
        }
        return nil
    }

    var shouldTriggerClickRipple: Bool {
        guard isVisible, phase == .acting else { return false }
        return resolvedFocusPoint != nil
    }

    var autoHideDelaySeconds: TimeInterval? {
        guard isVisible, let phase else { return nil }
        switch phase {
        case .completed, .cancelled, .failed:
            return Self.terminalFadeDelaySeconds
        case .started, .highlighting, .acting:
            return nil
        }
    }

    var bannerText: String {
        guard let phase else { return "" }
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = cleanSummary.isEmpty ? (cleanGoal.isEmpty ? "准备执行" : cleanGoal) : cleanSummary

        switch phase {
        case .started, .highlighting, .acting:
            if stepIndex > 0 && maxSteps > 0 {
                return "Jarvis 操控中 · 第 \(stepIndex)/\(maxSteps) 步：\(detail) · 按 Esc 随时接管"
            }
            return "Jarvis 操控中 · \(detail) · 按 Esc 随时接管"
        case .completed:
            return cleanSummary.isEmpty ? "Jarvis 操控已完成" : "Jarvis 操控已完成 · \(cleanSummary)"
        case .cancelled:
            return cleanSummary.isEmpty ? "已交还控制权" : "已交还控制权 · \(cleanSummary)"
        case .failed:
            return cleanSummary.isEmpty ? "Jarvis 操控已停止" : "Jarvis 操控已停止 · \(cleanSummary)"
        }
    }

    mutating func apply(_ event: DesktopAgentVisualEvent) {
        phase = event.phase
        stepIndex = event.stepIndex
        maxSteps = event.maxSteps
        goal = event.goal
        summary = event.summary
        actionKind = event.actionKind
        isVisible = true

        switch event.phase {
        case .started:
            isRunning = true
            targetPoint = event.targetPoint
            targetRect = event.targetRect
        case .highlighting, .acting:
            isRunning = true
            targetPoint = event.targetPoint
            targetRect = event.targetRect
        case .completed, .cancelled, .failed:
            isRunning = false
            targetPoint = nil
            targetRect = nil
        }
    }

    mutating func applyEscapeTakeover(summary: String = "已停止桌面操控") {
        phase = .cancelled
        isVisible = true
        isRunning = false
        self.summary = summary
        actionKind = "cancelled"
        targetPoint = nil
        targetRect = nil
    }

    mutating func dismiss() {
        isVisible = false
        isRunning = false
        phase = nil
        stepIndex = 0
        maxSteps = 0
        goal = ""
        summary = ""
        actionKind = ""
        targetPoint = nil
        targetRect = nil
    }
}

/// On-demand, click-through screen overlay providing:
/// - Subtle click ripples and optional bottom captions;
/// - Mac autonomous desktop agent top-center non-activating HUD banner (click-through text + clickable Stop button);
/// - Target highlight bounding box / reticle + soft cursor halo + glowing click ripple;
/// - Scoped local & global `Esc` takeover listener active ONLY during `MacDesktopAgent` runs
///   (strictly gated by `JarvisStorage.allowsLiveGUISideEffects()` so unit tests spawn 0 windows and 0 event monitors).
@MainActor final class ScreenOverlay {
    private var ripplePanel: NSPanel?
    private var rippleHideWork: DispatchWorkItem?
    private var captionPanel: NSPanel?
    private var captionLabel: NSTextField?
    private var captionHideWork: DispatchWorkItem?

    // Desktop Agent Visual Perception Layer
    private(set) var hudState = DesktopAgentHUDState()
    var onHUDStateChanged: ((DesktopAgentHUDState) -> Void)?
    var onEscapeTakeoverRequested: (() -> Void)?

    private var hudBannerPanel: NSPanel?
    private var hudStopPanel: NSPanel?
    private var targetHighlightPanel: NSPanel?
    private var hudHideWork: DispatchWorkItem?
    nonisolated(unsafe) private var globalEscMonitor: Any?
    nonisolated(unsafe) private var localEscMonitor: Any?

    var isEscapeMonitorInstalled: Bool {
        globalEscMonitor != nil || localEscMonitor != nil
    }

    var hasVisibleHUDPanels: Bool {
        hudBannerPanel?.isVisible == true
            || hudStopPanel?.isVisible == true
            || targetHighlightPanel?.isVisible == true
    }

    deinit {
        if let mon = globalEscMonitor {
            NSEvent.removeMonitor(mon)
        }
        if let mon = localEscMonitor {
            NSEvent.removeMonitor(mon)
        }
    }

    // MARK: - Desktop Agent Visual Perception Entry Point

    func handleDesktopAgentVisualEvent(_ event: DesktopAgentVisualEvent) {
        // Avoid overwriting an already-triggered local Esc takeover banner with a redundant cancelled event
        // unless it brings a more specific summary.
        if event.phase == .cancelled && hudState.phase == .cancelled && !hudState.isRunning && hudState.isVisible {
            teardownEscapeMonitor()
            return
        }

        hudState.apply(event)
        onHUDStateChanged?(hudState)

        if hudState.isRunning {
            hudHideWork?.cancel()
            hudHideWork = nil
            installEscapeMonitorIfAllowed()
            renderDesktopAgentHUDIfAllowed()
            if hudState.showsTargetHighlight {
                renderTargetHighlightIfAllowed(
                    point: hudState.targetPoint,
                    rect: hudState.targetRect,
                    isActing: event.phase == .acting
                )
            } else {
                hideTargetHighlightPanel()
            }
            if hudState.shouldTriggerClickRipple, let pt = hudState.resolvedFocusPoint {
                showClickRipple(at: pt)
            }
        } else {
            teardownEscapeMonitor()
            hideTargetHighlightPanel()
            hudStopPanel?.orderOut(nil)
            renderDesktopAgentHUDIfAllowed()
            scheduleHUDTerminalFadeOut(delay: hudState.autoHideDelaySeconds ?? DesktopAgentHUDState.terminalFadeDelaySeconds)
        }
    }

    /// Triggers immediate user takeover on `Esc` or Stop button press. Idempotent when not running.
    @discardableResult
    func triggerEscapeTakeover(notifyCallback: Bool = true) -> Bool {
        guard hudState.isRunning else { return false }
        teardownEscapeMonitor()
        hideTargetHighlightPanel()
        hudStopPanel?.orderOut(nil)

        hudState.applyEscapeTakeover()
        onHUDStateChanged?(hudState)
        renderDesktopAgentHUDIfAllowed()
        scheduleHUDTerminalFadeOut(delay: DesktopAgentHUDState.terminalFadeDelaySeconds)

        if notifyCallback {
            onEscapeTakeoverRequested?()
        }
        return true
    }

    // MARK: - Click Ripple & Captions

    func showClickRipple(at displayPoint: CGPoint) {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else { return }
        let size: CGFloat = 104
        let screenPoint = Self.cocoaPoint(fromDisplayPoint: displayPoint)
        let frame = NSRect(x: screenPoint.x - size / 2, y: screenPoint.y - size / 2, width: size, height: size)

        let panel = ripplePanel ?? makeOverlayPanel(frame: frame, ignoresMouse: true)
        ripplePanel = panel
        panel.setFrame(frame, display: true)

        let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        let center = CGPoint(x: size / 2, y: size / 2)

        // Outer expanding luminous ripple ring
        let ring = CAShapeLayer()
        let startPath = CGPath(ellipseIn: CGRect(x: center.x - 7, y: center.y - 7, width: 14, height: 14), transform: nil)
        let endPath = CGPath(ellipseIn: CGRect(x: center.x - 42, y: center.y - 42, width: 84, height: 84), transform: nil)
        ring.path = endPath
        ring.fillColor = NSColor(srgbRed: 0.28, green: 0.90, blue: 1.0, alpha: 0.18).cgColor
        ring.strokeColor = NSColor(srgbRed: 0.36, green: 0.94, blue: 1.0, alpha: 0.95).cgColor
        ring.lineWidth = 2.6

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath
        pathAnim.toValue = endPath
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [pathAnim, opacityAnim]
        group.duration = 0.58
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        // Inner soft glowing pulse dot
        let coreDot = CAShapeLayer()
        coreDot.path = CGPath(ellipseIn: CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12), transform: nil)
        coreDot.fillColor = NSColor.white.withAlphaComponent(0.92).cgColor
        let dotFade = CABasicAnimation(keyPath: "opacity")
        dotFade.fromValue = 0.95
        dotFade.toValue = 0.0
        dotFade.duration = 0.42
        dotFade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dotFade.isRemovedOnCompletion = false
        dotFade.fillMode = .forwards
        coreDot.add(dotFade, forKey: "dotFade")

        host.layer?.addSublayer(ring)
        host.layer?.addSublayer(coreDot)
        panel.contentView = host
        panel.orderFrontRegardless()

        rippleHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.ripplePanel?.orderOut(nil)
        }
        rippleHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62, execute: work)
    }

    func showCaption(_ text: String) {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxWidth = min(720, visible.width - 96)

        let label = captionLabel ?? {
            let field = NSTextField(wrappingLabelWithString: "")
            field.font = NSFont.systemFont(ofSize: 16, weight: .medium)
            field.textColor = .white
            field.alignment = .center
            field.maximumNumberOfLines = 4
            field.lineBreakMode = .byTruncatingTail
            return field
        }()
        captionLabel = label
        label.stringValue = trimmed

        let textSize = label.sizeThatFits(NSSize(width: maxWidth - 36, height: 180))
        let panelWidth = min(maxWidth, max(180, ceil(textSize.width) + 36))
        let panelHeight = max(44, ceil(textSize.height) + 22)
        let frame = NSRect(
            x: visible.midX - panelWidth / 2,
            y: visible.minY + 96,
            width: panelWidth,
            height: panelHeight
        )

        let panel = captionPanel ?? makeOverlayPanel(frame: frame, ignoresMouse: true)
        captionPanel = panel
        panel.setFrame(frame, display: true)

        let container = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        container.material = .hudWindow
        container.state = .active
        container.blendingMode = .behindWindow
        container.wantsLayer = true
        container.layer?.cornerRadius = 14
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        label.frame = NSRect(x: 18, y: (panelHeight - textSize.height) / 2, width: panelWidth - 36, height: textSize.height)
        container.addSubview(label)
        panel.contentView = container
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        captionHideWork?.cancel()
        let duration = max(3.5, min(10.0, Double(trimmed.count) * 0.14 + 2.0))
        let work = DispatchWorkItem { [weak self] in
            self?.captionPanel?.orderOut(nil)
        }
        captionHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func hideAll() {
        rippleHideWork?.cancel()
        rippleHideWork = nil
        captionHideWork?.cancel()
        captionHideWork = nil
        hudHideWork?.cancel()
        hudHideWork = nil

        teardownEscapeMonitor()

        ripplePanel?.orderOut(nil)
        captionPanel?.orderOut(nil)
        hudBannerPanel?.orderOut(nil)
        hudStopPanel?.orderOut(nil)
        targetHighlightPanel?.orderOut(nil)

        if hudState.isVisible || hudState.isRunning {
            hudState.dismiss()
            onHUDStateChanged?(hudState)
        }
    }

    // MARK: - HUD Banner & Target Highlight Rendering (Strictly Guarded for Live GUI)

    private func renderDesktopAgentHUDIfAllowed() {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else { return }
        guard hudState.isVisible else {
            hudBannerPanel?.orderOut(nil)
            hudStopPanel?.orderOut(nil)
            return
        }

        let text = hudState.bannerText
        guard !text.isEmpty else { return }

        let screen = NSScreen.screens.first ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let stopReservedWidth: CGFloat = hudState.showsStopButton ? 68 : 0
        let maxBannerWidth = min(760, max(320, visible.width - 120))

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        let fitted = label.sizeThatFits(NSSize(width: maxBannerWidth - 52 - stopReservedWidth, height: 22))
        let textWidth = min(maxBannerWidth - 52 - stopReservedWidth, ceil(fitted.width))
        let panelWidth = max(240, textWidth + 46 + stopReservedWidth)
        let panelHeight: CGFloat = 38
        let bannerFrame = Self.hudBannerFrame(width: panelWidth, height: panelHeight, in: visible, topInset: 14)

        let bannerPanel = hudBannerPanel ?? makeOverlayPanel(frame: bannerFrame, ignoresMouse: true)
        hudBannerPanel = bannerPanel
        bannerPanel.ignoresMouseEvents = true
        bannerPanel.setFrame(bannerFrame, display: true)

        let container = NSVisualEffectView(frame: NSRect(origin: .zero, size: bannerFrame.size))
        container.material = .hudWindow
        container.state = .active
        container.blendingMode = .behindWindow
        container.wantsLayer = true
        container.layer?.cornerRadius = panelHeight / 2
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1.0
        container.layer?.borderColor = hudAccentColor(for: hudState.phase).withAlphaComponent(0.45).cgColor

        // Subtle status dot
        let dot = NSView(frame: NSRect(x: 15, y: (panelHeight - 8) / 2, width: 8, height: 8))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = hudAccentColor(for: hudState.phase).cgColor
        container.addSubview(dot)

        label.frame = NSRect(x: 31, y: (panelHeight - 18) / 2, width: textWidth + 4, height: 18)
        container.addSubview(label)

        bannerPanel.contentView = container
        bannerPanel.alphaValue = 1.0
        bannerPanel.orderFrontRegardless()

        if hudState.showsStopButton {
            let stopWidth: CGFloat = 56
            let stopHeight: CGFloat = 24
            let stopFrame = NSRect(
                x: bannerFrame.maxX - stopWidth - 8,
                y: bannerFrame.midY - stopHeight / 2,
                width: stopWidth,
                height: stopHeight
            )
            let stopPanel = hudStopPanel ?? makeOverlayPanel(frame: stopFrame, ignoresMouse: false)
            hudStopPanel = stopPanel
            stopPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            stopPanel.ignoresMouseEvents = false
            stopPanel.setFrame(stopFrame, display: true)

            let stopHost = NSView(frame: NSRect(origin: .zero, size: stopFrame.size))
            stopHost.wantsLayer = true
            stopHost.layer?.backgroundColor = NSColor.clear.cgColor

            let btn = HUDStopActionButton(frame: stopHost.bounds)
            btn.title = "停止"
            btn.onClick = { [weak self] in
                _ = self?.triggerEscapeTakeover(notifyCallback: true)
            }
            stopHost.addSubview(btn)
            stopPanel.contentView = stopHost
            stopPanel.alphaValue = 1.0
            stopPanel.orderFrontRegardless()
        } else {
            hudStopPanel?.orderOut(nil)
        }
    }

    private func renderTargetHighlightIfAllowed(point: CGPoint?, rect: CGRect?, isActing: Bool) {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else { return }
        let primaryScreen = NSScreen.screens.first ?? NSScreen.main
        let primaryHeight = primaryScreen?.frame.height ?? 900
        let screenFrame = primaryScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let panel = targetHighlightPanel ?? makeOverlayPanel(frame: screenFrame, ignoresMouse: true)
        targetHighlightPanel = panel
        panel.ignoresMouseEvents = true
        panel.setFrame(screenFrame, display: true)

        let host = NSView(frame: NSRect(origin: .zero, size: screenFrame.size))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        let accent = isActing
            ? NSColor(srgbRed: 0.32, green: 0.94, blue: 1.0, alpha: 1.0)
            : NSColor(srgbRed: 0.56, green: 0.52, blue: 1.0, alpha: 1.0)

        if let rect, !rect.isNull, rect.width > 2, rect.height > 2 {
            let cocoaRect = Self.cocoaRect(fromDisplayRect: rect, primaryHeight: primaryHeight)
            let localRect = CGRect(
                x: cocoaRect.minX - screenFrame.minX,
                y: cocoaRect.minY - screenFrame.minY,
                width: cocoaRect.width,
                height: cocoaRect.height
            ).insetBy(dx: -4, dy: -4)

            let boxLayer = CAShapeLayer()
            boxLayer.path = CGPath(roundedRect: localRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            boxLayer.fillColor = accent.withAlphaComponent(isActing ? 0.16 : 0.10).cgColor
            boxLayer.strokeColor = accent.withAlphaComponent(0.95).cgColor
            boxLayer.lineWidth = isActing ? 2.5 : 2.0
            boxLayer.shadowColor = accent.cgColor
            boxLayer.shadowRadius = 8
            boxLayer.shadowOpacity = 0.65
            boxLayer.shadowOffset = .zero
            host.layer?.addSublayer(boxLayer)
        }

        let focusDisplayPoint = point ?? rect.map { CGPoint(x: $0.midX, y: $0.midY) }
        if let focusDisplayPoint {
            let cocoaPt = Self.cocoaPoint(fromDisplayPoint: focusDisplayPoint, primaryHeight: primaryHeight)
            let localPt = CGPoint(x: cocoaPt.x - screenFrame.minX, y: cocoaPt.y - screenFrame.minY)

            // Reticle halo when no bounding rect (or subtle cursor indicator inside box)
            let ringRadius: CGFloat = rect == nil ? 22 : 12
            let reticle = CAShapeLayer()
            reticle.path = CGPath(
                ellipseIn: CGRect(
                    x: localPt.x - ringRadius,
                    y: localPt.y - ringRadius,
                    width: ringRadius * 2,
                    height: ringRadius * 2
                ),
                transform: nil
            )
            reticle.fillColor = accent.withAlphaComponent(0.14).cgColor
            reticle.strokeColor = accent.withAlphaComponent(0.92).cgColor
            reticle.lineWidth = rect == nil ? 2.2 : 1.5
            host.layer?.addSublayer(reticle)

            // Soft glowing cursor core dot
            let cursorDot = CAShapeLayer()
            cursorDot.path = CGPath(
                ellipseIn: CGRect(x: localPt.x - 4.5, y: localPt.y - 4.5, width: 9, height: 9),
                transform: nil
            )
            cursorDot.fillColor = NSColor.white.withAlphaComponent(0.95).cgColor
            cursorDot.shadowColor = accent.cgColor
            cursorDot.shadowRadius = 6
            cursorDot.shadowOpacity = 0.85
            cursorDot.shadowOffset = .zero
            host.layer?.addSublayer(cursorDot)
        }

        panel.contentView = host
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    private func hideTargetHighlightPanel() {
        targetHighlightPanel?.orderOut(nil)
    }

    private func scheduleHUDTerminalFadeOut(delay: TimeInterval) {
        hudHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.hudState.isRunning else { return }
            if NSApp != nil, JarvisStorage.allowsLiveGUISideEffects(), let banner = self.hudBannerPanel, banner.isVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    banner.animator().alphaValue = 0
                } completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, !self.hudState.isRunning else { return }
                        self.hudBannerPanel?.orderOut(nil)
                        self.hudBannerPanel?.alphaValue = 1.0
                        self.hudStopPanel?.orderOut(nil)
                        self.hudState.dismiss()
                        self.onHUDStateChanged?(self.hudState)
                    }
                }
            } else {
                self.hudBannerPanel?.orderOut(nil)
                self.hudStopPanel?.orderOut(nil)
                self.hudState.dismiss()
                self.onHUDStateChanged?(self.hudState)
            }
        }
        hudHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func hudAccentColor(for phase: DesktopAgentVisualEvent.Phase?) -> NSColor {
        switch phase {
        case .completed:
            return NSColor(srgbRed: 0.22, green: 0.86, blue: 0.56, alpha: 1.0)
        case .cancelled:
            return NSColor(srgbRed: 0.98, green: 0.72, blue: 0.26, alpha: 1.0)
        case .failed:
            return NSColor(srgbRed: 0.96, green: 0.42, blue: 0.36, alpha: 1.0)
        case .acting:
            return NSColor(srgbRed: 0.28, green: 0.92, blue: 0.98, alpha: 1.0)
        case .started, .highlighting, .none:
            return NSColor(srgbRed: 0.52, green: 0.48, blue: 1.0, alpha: 1.0)
        }
    }

    // MARK: - Scoped Esc Monitor (Active Only During MacDesktopAgent Run, Blocked in Tests)

    private func installEscapeMonitorIfAllowed() {
        guard JarvisStorage.allowsLiveGUISideEffects() else { return }
        if globalEscMonitor == nil {
            globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return }
                Task { @MainActor [weak self] in
                    _ = self?.triggerEscapeTakeover(notifyCallback: true)
                }
            }
        }
        if localEscMonitor == nil {
            localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return event }
                Task { @MainActor [weak self] in
                    _ = self?.triggerEscapeTakeover(notifyCallback: true)
                }
                return event
            }
        }
    }

    private func teardownEscapeMonitor() {
        if let mon = globalEscMonitor {
            NSEvent.removeMonitor(mon)
            globalEscMonitor = nil
        }
        if let mon = localEscMonitor {
            NSEvent.removeMonitor(mon)
            localEscMonitor = nil
        }
    }

    // MARK: - Panel Factory & Coordinate Helpers

    private func makeOverlayPanel(frame: NSRect, ignoresMouse: Bool) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = ignoresMouse
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    /// Converts top-left CoreGraphics display coordinates into bottom-left Cocoa screen coordinates.
    static func cocoaPoint(fromDisplayPoint point: CGPoint, primaryHeight: CGFloat? = nil) -> CGPoint {
        let resolvedHeight = primaryHeight ?? (NSScreen.screens.first?.frame.height ?? 900)
        return CGPoint(x: point.x, y: resolvedHeight - point.y)
    }

    /// Converts a top-left CoreGraphics display rect into bottom-left Cocoa screen coordinates.
    static func cocoaRect(fromDisplayRect rect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let resolvedHeight = primaryHeight ?? (NSScreen.screens.first?.frame.height ?? 900)
        return CGRect(
            x: rect.minX,
            y: resolvedHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Computes top-center safe-area placement for the autonomous desktop agent HUD banner.
    static func hudBannerFrame(width: CGFloat, height: CGFloat, in visibleFrame: CGRect, topInset: CGFloat = 14) -> CGRect {
        CGRect(
            x: max(visibleFrame.minX + 12, visibleFrame.midX - width / 2),
            y: max(visibleFrame.minY + 12, visibleFrame.maxY - height - topInset),
            width: width,
            height: height
        )
    }
}

/// Compact non-activating Stop pill button mounted inside the clickable HUD Stop micro-panel.
@MainActor
private final class HUDStopActionButton: NSButton {
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = frameRect.height / 2
        layer?.backgroundColor = NSColor(srgbRed: 0.92, green: 0.26, blue: 0.26, alpha: 0.92).cgColor
        font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        contentTintColor = .white
        target = self
        action = #selector(handleClick)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var title: String {
        didSet {
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: NSColor.white,
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                ]
            )
        }
    }

    @objc private func handleClick() {
        onClick?()
    }
}
