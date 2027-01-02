import AppKit
import SwiftUI

/// Lightweight, non-activating macOS floating canvas panel for displaying AI artwork,
/// local CoreGraphics sketches/reminder cards, and iPhone PencilKit annotations purely in RAM.
/// Hidden by default and created lazily so idle memory footprint is zero.
@MainActor
final class DesktopCanvasPanel {
    @MainActor @Observable
    final class StateModel {
        var imageData: Data?
        var title: String = "Jarvis 画板"
        var subtitle: String?
        var zoomScale: CGFloat = 1.0
        var isVisible: Bool = false
    }

    let state = StateModel()
    private var panel: NSPanel?

    var isVisible: Bool { state.isVisible }
    var currentImageData: Data? { state.imageData }

    func show(imageData: Data, title: String, subtitle: String? = nil) {
        guard !imageData.isEmpty else { return }
        state.imageData = imageData
        state.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Jarvis 画板" : title
        state.subtitle = subtitle
        state.zoomScale = 1.0
        state.isVisible = true

        // Skip instantiating real AppKit windows when running under headless `swift test`.
        guard NSApp != nil, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !CommandLine.arguments.contains(where: { $0.contains("xctest") || $0.contains("swiftpm-testing-helper") }) else {
            return
        }

        let panel = ensurePanel()
        positionIfNeeded(panel)
        panel.orderFrontRegardless()
    }

    func clear() {
        state.imageData = nil
        state.subtitle = nil
        state.zoomScale = 1.0
    }

    func close() {
        state.imageData = nil
        state.subtitle = nil
        state.zoomScale = 1.0
        state.isVisible = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let initialRect = NSRect(x: 0, y: 0, width: 640, height: 520)
        let created = NSPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = true
        created.level = .floating
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.minSize = NSSize(width: 360, height: 280)
        created.maxSize = NSSize(width: 1400, height: 1050)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = DesktopCanvasContentView(
            model: state,
            onClear: { [weak self] in self?.clear() },
            onClose: { [weak self] in self?.close() }
        )
        created.contentView = NSHostingView(rootView: rootView)
        panel = created
        return created
    }

    private func positionIfNeeded(_ panel: NSPanel) {
        guard !panel.isVisible else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.maxX - size.width - 36,
            y: visible.midY - size.height / 2
        )
        panel.setFrameOrigin(origin)
    }
}

private struct DesktopCanvasContentView: View {
    let model: DesktopCanvasPanel.StateModel
    let onClear: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.2)
            canvasBody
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
                if let sub = model.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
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
                saveImageToDisk()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(model.imageData == nil)
            .help("另存为图片")

            Button {
                onClear()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(model.imageData == nil)
            .help("清空画板")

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

    @ViewBuilder
    private var canvasBody: some View {
        if let data = model.imageData, let nsImage = NSImage(data: data) {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(model.zoomScale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "scribble.variable")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("画板已清空")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func saveImageToDisk() {
        guard let data = model.imageData else { return }
        let isPNG = data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
        let panel = NSSavePanel()
        panel.nameFieldStringValue = isPNG ? "jarvis-canvas.png" : "jarvis-canvas.jpg"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url, options: .atomic)
        }
    }
}
