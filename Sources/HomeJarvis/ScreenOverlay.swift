import AppKit
import JarvisCore
import QuartzCore

/// On-demand, click-through screen overlay for subtle click ripples and optional bottom captions.
/// Unlike a permanent full-screen Metal canvas, panels are created lazily and hidden immediately when idle.
@MainActor final class ScreenOverlay {
    private var ripplePanel: NSPanel?
    private var rippleHideWork: DispatchWorkItem?
    private var captionPanel: NSPanel?
    private var captionLabel: NSTextField?
    private var captionHideWork: DispatchWorkItem?

    func showClickRipple(at displayPoint: CGPoint) {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else { return }
        let size: CGFloat = 96
        let screenPoint = Self.cocoaPoint(fromDisplayPoint: displayPoint)
        let frame = NSRect(x: screenPoint.x - size / 2, y: screenPoint.y - size / 2, width: size, height: size)

        let panel = ripplePanel ?? makeOverlayPanel(frame: frame)
        ripplePanel = panel
        panel.setFrame(frame, display: true)

        let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        let ring = CAShapeLayer()
        let center = CGPoint(x: size / 2, y: size / 2)
        let startPath = CGPath(ellipseIn: CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12), transform: nil)
        let endPath = CGPath(ellipseIn: CGRect(x: center.x - 38, y: center.y - 38, width: 76, height: 76), transform: nil)
        ring.path = endPath
        ring.fillColor = NSColor.systemCyan.withAlphaComponent(0.16).cgColor
        ring.strokeColor = NSColor.systemCyan.withAlphaComponent(0.9).cgColor
        ring.lineWidth = 2.5

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath
        pathAnim.toValue = endPath
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [pathAnim, opacityAnim]
        group.duration = 0.55
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        host.layer?.addSublayer(ring)
        panel.contentView = host
        panel.orderFrontRegardless()

        rippleHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.ripplePanel?.orderOut(nil)
        }
        rippleHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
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

        let panel = captionPanel ?? makeOverlayPanel(frame: frame)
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
        captionHideWork?.cancel()
        ripplePanel?.orderOut(nil)
        captionPanel?.orderOut(nil)
    }

    private func makeOverlayPanel(frame: NSRect) -> NSPanel {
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
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    /// Converts top-left CoreGraphics display coordinates into bottom-left Cocoa screen coordinates.
    private static func cocoaPoint(fromDisplayPoint point: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        return CGPoint(x: point.x, y: primaryHeight - point.y)
    }
}
