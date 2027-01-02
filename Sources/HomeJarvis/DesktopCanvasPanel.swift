import AppKit
import Carbon.HIToolbox
import CoreGraphics
import ImageIO
import JarvisCore
import SwiftUI
import UniformTypeIdentifiers

/// Single normalized freehand stroke drawn on the Mac floating canvas (coordinates in 0...1).
struct MacCanvasStroke: Equatable, Sendable {
    var points: [CGPoint]
    let colorHex: String
    let lineWidth: CGFloat

    init(points: [CGPoint], colorHex: String, lineWidth: CGFloat) {
        self.points = points
        self.colorHex = colorHex
        self.lineWidth = max(1.0, min(28.0, lineWidth))
    }
}

struct MacCanvasColorPreset: Equatable, Sendable {
    let name: String
    let hex: String
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    var cgColor: CGColor {
        CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [red, green, blue, 1.0])!
    }

    var swiftUIColor: Color {
        Color(red: Double(red), green: Double(green), blue: Double(blue))
    }

    static let presets: [MacCanvasColorPreset] = [
        MacCanvasColorPreset(name: "红", hex: "#FF453A", red: 1.0, green: 0.27, blue: 0.23),
        MacCanvasColorPreset(name: "青", hex: "#63F5E3", red: 0.39, green: 0.96, blue: 0.89),
        MacCanvasColorPreset(name: "黄", hex: "#FFD60A", red: 1.0, green: 0.84, blue: 0.04),
        MacCanvasColorPreset(name: "绿", hex: "#30D158", red: 0.19, green: 0.82, blue: 0.35),
        MacCanvasColorPreset(name: "白", hex: "#FFFFFF", red: 1.0, green: 1.0, blue: 1.0),
        MacCanvasColorPreset(name: "蓝", hex: "#38BDF8", red: 0.22, green: 0.74, blue: 0.97)
    ]

    static func resolve(hex: String) -> MacCanvasColorPreset {
        presets.first { $0.hex.caseInsensitiveCompare(hex) == .orderedSame } ?? presets[0]
    }
}

/// Interactive, non-activating macOS floating canvas supporting seamless switching between:
/// 1. **Card Mode (`card`)**: floating frosted card ideal for AI artwork, 0ms vector cards, and iPhone projections;
/// 2. **Global Transparent Overlay Mode (`transparentOverlay`)**: full-screen borderless transparent topmost canvas
///    for direct freehand annotation over any window, paired with a pinned top-center floating mini control capsule
///    and a live Mouse Click-Through toggle (`ignoresMouseEvents`) so strokes remain visible while clicking underlying apps.
///
/// Strictly gated by `JarvisStorage.allowsLiveGUISideEffects()` so automated unit tests never open real NSPanels
/// or register host event monitors, and uses an isolated `UserDefaults` store in tests.
@MainActor
final class DesktopCanvasPanel {
    @MainActor @Observable
    final class StateModel {
        var imageData: Data?
        var title: String = "Jarvis 画板"
        var subtitle: String?
        var zoomScale: CGFloat = 1.0
        var isVisible: Bool = false
        var displayMode: MacCanvasDisplayMode = .card
        var clickThrough: Bool = false
        var strokes: [MacCanvasStroke] = []
        var selectedColorIndex: Int = 0
        var brushWidth: CGFloat = 5.5
        var darkPaper: Bool = true
        var statusMessage: String?

        var selectedColorPreset: MacCanvasColorPreset {
            let safeIdx = max(0, min(MacCanvasColorPreset.presets.count - 1, selectedColorIndex))
            return MacCanvasColorPreset.presets[safeIdx]
        }

        var canExport: Bool {
            imageData != nil || !strokes.isEmpty
        }

        func appendStroke(_ stroke: MacCanvasStroke) {
            guard !stroke.points.isEmpty else { return }
            strokes.append(stroke)
        }

        @discardableResult
        func undoLastStroke() -> Bool {
            guard !strokes.isEmpty else { return false }
            strokes.removeLast()
            return true
        }

        func clearStrokes() {
            strokes.removeAll()
        }

        func clearAll() {
            imageData = nil
            subtitle = nil
            strokes.removeAll()
            zoomScale = 1.0
            statusMessage = nil
        }

        /// Pure in-memory CoreGraphics + ImageIO compositing of base image (if any) + freehand strokes.
        /// Never writes any temporary file to disk.
        func compositeImageData(defaultSize: CGSize = CGSize(width: 1200, height: 840)) -> Data? {
            guard canExport else { return nil }
            let baseCGImage: CGImage?
            if let imageData,
               let src = CGImageSourceCreateWithData(imageData as CFData, nil) {
                baseCGImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
            } else {
                baseCGImage = nil
            }

            let outWidth: Int
            let outHeight: Int
            if let baseCGImage {
                let longest = max(CGFloat(baseCGImage.width), CGFloat(baseCGImage.height))
                let scale = longest > 1536 ? (1536.0 / longest) : 1.0
                outWidth = max(1, Int((CGFloat(baseCGImage.width) * scale).rounded()))
                outHeight = max(1, Int((CGFloat(baseCGImage.height) * scale).rounded()))
            } else {
                outWidth = max(320, Int(defaultSize.width.rounded()))
                outHeight = max(240, Int(defaultSize.height.rounded()))
            }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bytesPerRow: outWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.interpolationQuality = .high

            let wf = CGFloat(outWidth)
            let hf = CGFloat(outHeight)

            if let baseCGImage {
                ctx.draw(baseCGImage, in: CGRect(x: 0, y: 0, width: wf, height: hf))
            } else if displayMode == .transparentOverlay {
                ctx.clear(CGRect(x: 0, y: 0, width: wf, height: hf))
            } else {
                let bg = darkPaper
                    ? CGColor(colorSpace: colorSpace, components: [0.05, 0.09, 0.14, 1.0])!
                    : CGColor(colorSpace: colorSpace, components: [0.99, 0.99, 1.0, 1.0])!
                ctx.setFillColor(bg)
                ctx.fill(CGRect(x: 0, y: 0, width: wf, height: hf))
            }

            // Draw normalized top-left strokes onto bottom-left CoreGraphics canvas with smooth quadratic midpoints
            let scaleFactor = max(1.0, min(wf, hf) / 640.0)
            for stroke in strokes where !stroke.points.isEmpty {
                let preset = MacCanvasColorPreset.resolve(hex: stroke.colorHex)
                ctx.saveGState()
                ctx.setStrokeColor(preset.cgColor)
                ctx.setFillColor(preset.cgColor)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                let lw = stroke.lineWidth * scaleFactor
                ctx.setLineWidth(lw)

                let mapped = stroke.points.map { pt in
                    CGPoint(
                        x: max(0, min(1, pt.x)) * wf,
                        y: (1.0 - max(0, min(1, pt.y))) * hf
                    )
                }
                if mapped.count == 1 {
                    let p = mapped[0]
                    ctx.fillEllipse(in: CGRect(x: p.x - lw / 2, y: p.y - lw / 2, width: lw, height: lw))
                } else {
                    ctx.beginPath()
                    ctx.move(to: mapped[0])
                    if mapped.count == 2 {
                        ctx.addLine(to: mapped[1])
                    } else {
                        for idx in 1..<(mapped.count - 1) {
                            let curr = mapped[idx]
                            let next = mapped[idx + 1]
                            let mid = CGPoint(x: (curr.x + next.x) / 2.0, y: (curr.y + next.y) / 2.0)
                            ctx.addQuadCurve(to: mid, control: curr)
                        }
                        if let last = mapped.last {
                            ctx.addLine(to: last)
                        }
                    }
                    ctx.strokePath()
                }
                ctx.restoreGState()
            }

            guard let merged = ctx.makeImage() else { return nil }
            let mutable = NSMutableData()
            let uti = baseCGImage == nil ? UTType.png.identifier : UTType.jpeg.identifier
            guard let dest = CGImageDestinationCreateWithData(mutable as CFMutableData, uti as CFString, 1, nil) else {
                return nil
            }
            let props: [CFString: Any]? = baseCGImage == nil
                ? nil
                : [kCGImageDestinationLossyCompressionQuality: 0.85]
            CGImageDestinationAddImage(dest, merged, props as CFDictionary?)
            guard CGImageDestinationFinalize(dest), mutable.length > 0 else { return nil }
            return mutable as Data
        }
    }

    let state = StateModel()
    private let defaults: UserDefaults
    private let ownedIsolatedSuiteName: String?

    private var cardPanel: NSPanel?
    private var overlayCanvasPanel: NSPanel?
    private var overlayToolbarPanel: NSPanel?
    nonisolated(unsafe) private var localEscMonitor: Any?
    nonisolated(unsafe) private var globalEscMonitor: Any?

    var onSendToJarvis: (@MainActor (Data, String) -> Void)?
    var onSyncToPhone: (@MainActor (Data, String) -> Void)?
    var onDisplayModeChanged: (@MainActor (MacCanvasDisplayMode) -> Void)?

    var isVisible: Bool { state.isVisible }
    var currentImageData: Data? { state.imageData }
    var displayMode: MacCanvasDisplayMode { state.displayMode }
    var isClickThrough: Bool { state.clickThrough }

    var isEscapeMonitorInstalled: Bool {
        localEscMonitor != nil || globalEscMonitor != nil
    }

    var hasVisiblePanels: Bool {
        cardPanel?.isVisible == true
            || overlayCanvasPanel?.isVisible == true
            || overlayToolbarPanel?.isVisible == true
    }

    init(defaults: UserDefaults? = nil) {
        if let defaults {
            self.defaults = defaults
            self.ownedIsolatedSuiteName = nil
        } else if JarvisStorage.isRunningUnitTests {
            let suite = "jarvis.test.canvas.\(UUID().uuidString)"
            self.defaults = UserDefaults(suiteName: suite) ?? .standard
            self.ownedIsolatedSuiteName = suite
        } else {
            self.defaults = .standard
            self.ownedIsolatedSuiteName = nil
        }
        state.displayMode = MacCanvasDisplayMode.load(from: self.defaults)
    }

    deinit {
        if let mon = localEscMonitor { NSEvent.removeMonitor(mon) }
        if let mon = globalEscMonitor { NSEvent.removeMonitor(mon) }
        if let suite = ownedIsolatedSuiteName {
            UserDefaults().removePersistentDomain(forName: suite)
        }
    }

    func show(imageData: Data, title: String, subtitle: String? = nil) {
        guard !imageData.isEmpty else { return }
        state.imageData = imageData
        state.strokes.removeAll()
        state.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Jarvis 画板" : title
        state.subtitle = subtitle
        state.zoomScale = 1.0
        state.statusMessage = nil
        state.clickThrough = false
        state.isVisible = true
        presentActiveModePanelsIfAvailable()
    }

    /// Opens an interactive blank drawing canvas ready for mouse/trackpad sketching
    /// using the user's configured default display mode (`card` or `transparentOverlay`).
    func openBlankSketchpad(title: String = "Jarvis 手绘涂鸦板", mode: MacCanvasDisplayMode? = nil) {
        if let mode {
            state.displayMode = mode
        }
        state.imageData = nil
        state.strokes.removeAll()
        state.title = title
        state.subtitle = state.displayMode == .transparentOverlay
            ? "全局透明屏幕批注 · Esc 退出"
            : "鼠标/触控板直接涂鸦 · 支持发给 Jarvis 或同步到 iPhone"
        state.zoomScale = 1.0
        state.statusMessage = nil
        state.clickThrough = false
        state.isVisible = true
        presentActiveModePanelsIfAvailable()
    }

    /// Switches seamlessly between Card Mode and Global Transparent Overlay Mode,
    /// preserving all drawn strokes and image data in memory and optionally persisting the user's default preference.
    func setDisplayMode(_ mode: MacCanvasDisplayMode, persist: Bool = true) {
        state.displayMode = mode
        if mode == .card {
            state.clickThrough = false
        }
        if persist {
            mode.save(to: defaults)
        }
        onDisplayModeChanged?(mode)
        if state.isVisible {
            presentActiveModePanelsIfAvailable()
        } else {
            teardownEscapeMonitors()
        }
    }

    func toggleDisplayMode(persist: Bool = true) {
        let next: MacCanvasDisplayMode = (state.displayMode == .card) ? .transparentOverlay : .card
        setDisplayMode(next, persist: persist)
    }

    /// Toggles mouse click-through in Global Transparent Overlay Mode.
    /// When enabled, drawn strokes remain visible on screen while mouse clicks pass directly through to underlying apps.
    func setClickThrough(_ enabled: Bool) {
        let effective = (state.displayMode == .transparentOverlay) ? enabled : false
        state.clickThrough = effective
        overlayCanvasPanel?.ignoresMouseEvents = effective
        if effective {
            state.statusMessage = "鼠标穿透已开启 · 可直接点击底层应用"
        } else if state.displayMode == .transparentOverlay {
            state.statusMessage = "手绘批注已恢复"
        }
    }

    func toggleClickThrough() {
        setClickThrough(!state.clickThrough)
    }

    /// Handles `Esc` press to exit Global Transparent Overlay Mode cleanly.
    @discardableResult
    func handleEscapeKey() -> Bool {
        guard state.isVisible, state.displayMode == .transparentOverlay else { return false }
        close()
        return true
    }

    func clear() {
        state.clearAll()
    }

    func close() {
        teardownEscapeMonitors()
        state.clearAll()
        state.clickThrough = false
        state.isVisible = false
        cardPanel?.orderOut(nil)
        overlayCanvasPanel?.orderOut(nil)
        overlayToolbarPanel?.orderOut(nil)
    }

    // MARK: - Window Lifecycle & Chrome (Strictly Guarded in Tests)

    private func presentActiveModePanelsIfAvailable() {
        guard NSApp != nil, JarvisStorage.allowsLiveGUISideEffects() else {
            teardownEscapeMonitors()
            return
        }

        switch state.displayMode {
        case .card:
            teardownEscapeMonitors()
            overlayCanvasPanel?.orderOut(nil)
            overlayToolbarPanel?.orderOut(nil)

            let panel = ensureCardPanel()
            positionCardIfNeeded(panel)
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.orderFrontRegardless()

        case .transparentOverlay:
            cardPanel?.orderOut(nil)

            let screen = activeScreen()
            let fullFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let visibleFrame = screen?.visibleFrame ?? fullFrame

            let canvas = ensureOverlayCanvasPanel(frame: fullFrame)
            canvas.setFrame(fullFrame, display: true)
            canvas.ignoresMouseEvents = state.clickThrough
            canvas.isOpaque = false
            canvas.backgroundColor = .clear
            canvas.hasShadow = false
            canvas.level = .floating
            canvas.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            canvas.orderFrontRegardless()

            let toolbarSize = NSSize(width: 560, height: 44)
            let toolbarOrigin = Self.transparentToolbarOrigin(size: toolbarSize, in: visibleFrame)
            let toolbarFrame = NSRect(origin: toolbarOrigin, size: toolbarSize)
            let toolbar = ensureOverlayToolbarPanel(frame: toolbarFrame)
            toolbar.setFrame(toolbarFrame, display: true)
            toolbar.ignoresMouseEvents = false
            toolbar.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            toolbar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            toolbar.orderFrontRegardless()

            installEscapeMonitorsIfAllowed()
        }
    }

    private func ensureCardPanel() -> NSPanel {
        if let existing = cardPanel {
            return existing
        }
        let initialRect = NSRect(x: 0, y: 0, width: 700, height: 560)
        let created = NSPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        // Keep false on the window body so mouse drag inside the drawing area draws strokes instead of moving the panel.
        created.isMovableByWindowBackground = false
        created.level = .floating
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.acceptsMouseMovedEvents = true
        created.minSize = NSSize(width: 440, height: 340)
        created.maxSize = NSSize(width: 1480, height: 1080)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = DesktopCanvasContentView(
            model: state,
            onToggleMode: { [weak self] in self?.toggleDisplayMode(persist: true) },
            onClear: { [weak self] in self?.clear() },
            onClose: { [weak self] in self?.close() },
            onSendToJarvis: { [weak self] data, title in
                self?.onSendToJarvis?(data, title)
            },
            onSyncToPhone: { [weak self] data, title in
                self?.onSyncToPhone?(data, title)
            }
        )
        created.contentView = NSHostingView(rootView: rootView)
        cardPanel = created
        return created
    }

    private func ensureOverlayCanvasPanel(frame: NSRect) -> NSPanel {
        if let existing = overlayCanvasPanel {
            return existing
        }
        let created = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.isMovableByWindowBackground = false
        created.level = .floating
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.acceptsMouseMovedEvents = true
        created.ignoresMouseEvents = state.clickThrough
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = TransparentOverlayCanvasView(model: state)
        let host = NSHostingView(rootView: rootView)
        host.wantsLayer = true
        host.layer?.isOpaque = false
        host.layer?.backgroundColor = NSColor.clear.cgColor
        created.contentView = host
        overlayCanvasPanel = created
        return created
    }

    private func ensureOverlayToolbarPanel(frame: NSRect) -> NSPanel {
        if let existing = overlayToolbarPanel {
            return existing
        }
        let created = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.ignoresMouseEvents = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let toolbarView = TransparentOverlayToolbarView(
            model: state,
            onToggleMode: { [weak self] in self?.toggleDisplayMode(persist: true) },
            onToggleClickThrough: { [weak self] in self?.toggleClickThrough() },
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingView(rootView: toolbarView)
        host.wantsLayer = true
        host.layer?.isOpaque = false
        host.layer?.backgroundColor = NSColor.clear.cgColor
        created.contentView = host
        overlayToolbarPanel = created
        return created
    }

    private func installEscapeMonitorsIfAllowed() {
        guard JarvisStorage.allowsLiveGUISideEffects() else { return }
        if localEscMonitor == nil {
            localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return event }
                Task { @MainActor [weak self] in
                    _ = self?.handleEscapeKey()
                }
                return event
            }
        }
        if globalEscMonitor == nil {
            globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return }
                Task { @MainActor [weak self] in
                    _ = self?.handleEscapeKey()
                }
            }
        }
    }

    private func teardownEscapeMonitors() {
        if let mon = localEscMonitor {
            NSEvent.removeMonitor(mon)
            localEscMonitor = nil
        }
        if let mon = globalEscMonitor {
            NSEvent.removeMonitor(mon)
            globalEscMonitor = nil
        }
    }

    private func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func positionCardIfNeeded(_ panel: NSPanel) {
        guard !panel.isVisible else { return }
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.maxX - size.width - 36,
            y: visible.midY - size.height / 2
        )
        panel.setFrameOrigin(origin)
    }

    static func transparentToolbarOrigin(size: CGSize, in visibleFrame: CGRect, topInset: CGFloat = 12) -> CGPoint {
        CGPoint(
            x: max(visibleFrame.minX + 12, visibleFrame.midX - size.width / 2),
            y: max(visibleFrame.minY + 12, visibleFrame.maxY - size.height - topInset)
        )
    }
}

// MARK: - Native AppKit Interactive Freehand Drawing View

final class CanvasDrawingView: NSView {
    var strokes: [MacCanvasStroke] = [] {
        didSet { needsDisplay = true }
    }
    var activeColorHex: String = MacCanvasColorPreset.presets[0].hex
    var activeLineWidth: CGFloat = 5.5
    var onStrokeFinished: ((MacCanvasStroke) -> Void)?

    private var inProgressPoints: [CGPoint] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 1, bounds.height > 1 else { return }
        let normalized = CGPoint(
            x: max(0, min(1, local.x / bounds.width)),
            y: max(0, min(1, local.y / bounds.height))
        )
        inProgressPoints = [normalized]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !inProgressPoints.isEmpty, bounds.width > 1, bounds.height > 1 else { return }
        let local = convert(event.locationInWindow, from: nil)
        let normalized = CGPoint(
            x: max(0, min(1, local.x / bounds.width)),
            y: max(0, min(1, local.y / bounds.height))
        )
        if let last = inProgressPoints.last {
            let dx = (normalized.x - last.x) * bounds.width
            let dy = (normalized.y - last.y) * bounds.height
            if hypot(dx, dy) < 1.5 { return }
        }
        inProgressPoints.append(normalized)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !inProgressPoints.isEmpty else { return }
        let completed = MacCanvasStroke(
            points: inProgressPoints,
            colorHex: activeColorHex,
            lineWidth: activeLineWidth
        )
        inProgressPoints.removeAll()
        onStrokeFinished?(completed)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 1, bounds.height > 1 else { return }

        func drawStroke(_ stroke: MacCanvasStroke) {
            guard !stroke.points.isEmpty else { return }
            let preset = MacCanvasColorPreset.resolve(hex: stroke.colorHex)
            ctx.saveGState()
            ctx.setStrokeColor(preset.cgColor)
            ctx.setFillColor(preset.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(stroke.lineWidth)

            let mapped = stroke.points.map { CGPoint(x: $0.x * bounds.width, y: $0.y * bounds.height) }
            if mapped.count == 1 {
                let p = mapped[0]
                let r = stroke.lineWidth / 2.0
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: stroke.lineWidth, height: stroke.lineWidth))
            } else {
                ctx.beginPath()
                ctx.move(to: mapped[0])
                if mapped.count == 2 {
                    ctx.addLine(to: mapped[1])
                } else {
                    for idx in 1..<(mapped.count - 1) {
                        let curr = mapped[idx]
                        let next = mapped[idx + 1]
                        let mid = CGPoint(x: (curr.x + next.x) / 2.0, y: (curr.y + next.y) / 2.0)
                        ctx.addQuadCurve(to: mid, control: curr)
                    }
                    if let last = mapped.last {
                        ctx.addLine(to: last)
                    }
                }
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        for stroke in strokes {
            drawStroke(stroke)
        }
        if !inProgressPoints.isEmpty {
            drawStroke(MacCanvasStroke(points: inProgressPoints, colorHex: activeColorHex, lineWidth: activeLineWidth))
        }
    }
}

private struct CanvasDrawingRepresentable: NSViewRepresentable {
    let strokes: [MacCanvasStroke]
    let activeColorHex: String
    let activeLineWidth: CGFloat
    let onStrokeFinished: (MacCanvasStroke) -> Void

    func makeNSView(context: Context) -> CanvasDrawingView {
        let view = CanvasDrawingView()
        view.strokes = strokes
        view.activeColorHex = activeColorHex
        view.activeLineWidth = activeLineWidth
        view.onStrokeFinished = onStrokeFinished
        return view
    }

    func updateNSView(_ nsView: CanvasDrawingView, context: Context) {
        nsView.strokes = strokes
        nsView.activeColorHex = activeColorHex
        nsView.activeLineWidth = activeLineWidth
        nsView.onStrokeFinished = onStrokeFinished
    }
}

// MARK: - Global Transparent Screen Annotation Views

private struct TransparentOverlayCanvasView: View {
    let model: DesktopCanvasPanel.StateModel

    var body: some View {
        ZStack {
            if let data = model.imageData, let nsImage = NSImage(data: data) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 640, maxHeight: 460)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
                    .opacity(0.92)
                    .allowsHitTesting(false)
            }

            CanvasDrawingRepresentable(
                strokes: model.strokes,
                activeColorHex: model.selectedColorPreset.hex,
                activeLineWidth: model.brushWidth,
                onStrokeFinished: { model.appendStroke($0) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }
}

private struct TransparentOverlayToolbarView: View {
    let model: DesktopCanvasPanel.StateModel
    let onToggleMode: () -> Void
    let onToggleClickThrough: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleMode) {
                Label("卡片", systemImage: "rectangle.on.rectangle")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("切换到卡片画板模式（记住偏好）")

            Divider().frame(height: 16)

            Button(action: onToggleClickThrough) {
                HStack(spacing: 4) {
                    Image(systemName: model.clickThrough ? "cursorarrow.click.badge.clock" : "scribble.variable")
                        .font(.caption)
                    Text(model.clickThrough ? "穿透中" : "鼠标穿透")
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(model.clickThrough ? Color.cyan.opacity(0.28) : Color.white.opacity(0.08))
                )
                .overlay(
                    Capsule().strokeBorder(model.clickThrough ? Color.cyan : Color.white.opacity(0.18), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(model.clickThrough ? "点击关闭鼠标穿透，恢复手绘涂鸦" : "开启后笔迹保留，鼠标点击直接穿透到底层应用")

            Divider().frame(height: 16)

            HStack(spacing: 6) {
                ForEach(MacCanvasColorPreset.presets.indices, id: \.self) { idx in
                    let preset = MacCanvasColorPreset.presets[idx]
                    Button {
                        model.selectedColorIndex = idx
                    } label: {
                        Circle()
                            .fill(preset.swiftUIColor)
                            .frame(width: 15, height: 15)
                            .overlay(
                                Circle()
                                    .stroke(
                                        model.selectedColorIndex == idx ? Color.white : Color.black.opacity(0.35),
                                        lineWidth: model.selectedColorIndex == idx ? 2.2 : 0.8
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help("荧光色：\(preset.name)")
                }
            }

            Divider().frame(height: 16)

            Button {
                _ = model.undoLastStroke()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .disabled(model.strokes.isEmpty)
            .help("撤销上一笔")

            Button {
                model.clearStrokes()
            } label: {
                Image(systemName: "trash")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .disabled(model.strokes.isEmpty)
            .help("清空屏幕笔迹")

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("退出透明批注（Esc）")
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
        )
        .padding(.vertical, 2)
    }
}

// MARK: - Floating Card Canvas View

private struct DesktopCanvasContentView: View {
    let model: DesktopCanvasPanel.StateModel
    let onToggleMode: () -> Void
    let onClear: () -> Void
    let onClose: () -> Void
    let onSendToJarvis: (Data, String) -> Void
    let onSyncToPhone: (Data, String) -> Void

    private let widthChoices: [(label: String, value: CGFloat)] = [
        ("细", 3.5),
        ("中", 6.0),
        ("粗", 11.5)
    ]

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.2)
            canvasBody
            Divider().opacity(0.2)
            drawingToolBar
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "paintbrush.pointed.fill")
                .foregroundStyle(.cyan)
                .font(.callout)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if let msg = model.statusMessage, !msg.isEmpty {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                } else if let sub = model.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)

            Button(action: onToggleMode) {
                Label("全局透明", systemImage: "rectangle.dashed")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("切换到全屏置顶透明屏幕批注模式（记住偏好）")

            Divider().frame(height: 14)

            Button {
                model.zoomScale = max(0.5, model.zoomScale - 0.25)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("缩小")

            Button("\(Int((model.zoomScale * 100).rounded()))%") {
                model.zoomScale = 1.0
            }
            .buttonStyle(.borderless)
            .font(.caption.monospacedDigit())
            .help("重置缩放")

            Button {
                model.zoomScale = min(3.0, model.zoomScale + 0.25)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("放大")

            Divider().frame(height: 14)

            Button {
                copyCompositeToPasteboard()
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .disabled(!model.canExport)
            .help("复制合成图片")

            Button {
                saveImageToDisk()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(!model.canExport)
            .help("另存为图片")

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .help("关闭画板")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var canvasBody: some View {
        GeometryReader { geo in
            ZStack {
                if let data = model.imageData, let nsImage = NSImage(data: data) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            CanvasDrawingRepresentable(
                                strokes: model.strokes,
                                activeColorHex: model.selectedColorPreset.hex,
                                activeLineWidth: model.brushWidth,
                                onStrokeFinished: { model.appendStroke($0) }
                            )
                        }
                        .scaleEffect(model.zoomScale)
                        .padding(10)
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(model.darkPaper ? Color(red: 0.05, green: 0.09, blue: 0.14) : Color.white)
                        .overlay {
                            CanvasDrawingRepresentable(
                                strokes: model.strokes,
                                activeColorHex: model.selectedColorPreset.hex,
                                activeLineWidth: model.brushWidth,
                                onStrokeFinished: { model.appendStroke($0) }
                            )
                        }
                        .overlay(alignment: .center) {
                            if model.strokes.isEmpty {
                                VStack(spacing: 6) {
                                    Image(systemName: "scribble.variable")
                                        .font(.title)
                                        .foregroundStyle(.secondary)
                                    Text("直接用鼠标或触控板在这里涂鸦")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .allowsHitTesting(false)
                            }
                        }
                        .padding(10)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var drawingToolBar: some View {
        HStack(spacing: 8) {
            ForEach(MacCanvasColorPreset.presets.indices, id: \.self) { idx in
                let preset = MacCanvasColorPreset.presets[idx]
                Button {
                    model.selectedColorIndex = idx
                } label: {
                    Circle()
                        .fill(preset.swiftUIColor)
                        .frame(width: 18, height: 18)
                        .overlay(
                            Circle()
                                .stroke(
                                    model.selectedColorIndex == idx ? Color.cyan : Color.white.opacity(0.35),
                                    lineWidth: model.selectedColorIndex == idx ? 2.5 : 1
                                )
                        )
                }
                .buttonStyle(.plain)
                .help("画笔颜色：\(preset.name)")
            }

            Divider().frame(height: 14)

            ForEach(widthChoices, id: \.label) { item in
                Button(item.label) {
                    model.brushWidth = item.value
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(model.brushWidth == item.value ? .bold : .regular))
                .foregroundStyle(model.brushWidth == item.value ? Color.cyan : Color.primary)
            }

            Divider().frame(height: 14)

            Button {
                _ = model.undoLastStroke()
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.borderless)
            .disabled(model.strokes.isEmpty)
            .help("撤销上一笔")

            Button {
                model.clearStrokes()
            } label: {
                Image(systemName: "eraser")
            }
            .buttonStyle(.borderless)
            .disabled(model.strokes.isEmpty)
            .help("清除手绘笔迹")

            Button {
                onClear()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!model.canExport)
            .help("清空整个画板")

            Spacer(minLength: 6)

            Button {
                if let data = model.compositeImageData() {
                    model.statusMessage = "已同步发给 Jarvis 查看"
                    onSendToJarvis(data, model.title)
                }
            } label: {
                Label("发给 Jarvis 看", systemImage: "eye")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!model.canExport)

            Button {
                if let data = model.compositeImageData() {
                    model.statusMessage = "已同步发送到 iPhone"
                    onSyncToPhone(data, model.title)
                }
            } label: {
                Label("发到 iPhone", systemImage: "iphone.and.arrow.forward")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!model.canExport)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func copyCompositeToPasteboard() {
        guard let data = model.compositeImageData(), let image = NSImage(data: data) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([image])
        model.statusMessage = "已复制到剪贴板"
    }

    private func saveImageToDisk() {
        guard let data = model.compositeImageData() else { return }
        let isPNG = data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
        let panel = NSSavePanel()
        panel.nameFieldStringValue = isPNG ? "jarvis-canvas.png" : "jarvis-canvas.jpg"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url, options: .atomic)
            model.statusMessage = "已保存图片"
        }
    }
}
