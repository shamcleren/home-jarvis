import PencilKit
import Photos
import QuickLook
import SwiftUI

enum Palette {
    static let aqua = Color(red:0.39,green:0.96,blue:0.89)
    static let ink = Color(red:0.025,green:0.055,blue:0.085)
    static let subtle = Color(red:0.61,green:0.69,blue:0.76)
    static let panel = Color(red:0.076,green:0.115,blue:0.166)
}

/// Low-power voice halo: completely pauses its animation clock while idle and drives amplitude from real RMS level when active.
struct VoiceHalo: View {
    var active = false
    var level: Float = 0
    @Environment(\.accessibilityReduceMotion) private var still

    private var outerGlow: RadialGradient {
        RadialGradient(
            colors: [Palette.aqua.opacity(active ? 0.30 : 0.18), Color.cyan.opacity(0.06), Color.clear],
            center: .center,
            startRadius: 0,
            endRadius: 130
        )
    }

    private var innerFill: LinearGradient {
        LinearGradient(
            colors: [Color.cyan.opacity(0.16), Palette.ink, Color.blue.opacity(0.16)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        ZStack {
            Circle().fill(outerGlow)
            Circle().fill(innerFill).padding(42)
            TimelineView(.animation(minimumInterval: 1/24, paused: still || !active)) { frame in
                let t = (still || !active) ? 0.0 : frame.date.timeIntervalSinceReferenceDate
                let energy = active ? max(0.15, Double(level)) : 0.0
                Canvas { context, size in
                    drawHalo(context: &context, size: size, t: t, energy: energy)
                }
            }
        }.frame(width: 260, height: 260).accessibilityHidden(true)
    }

    private func drawHalo(context: inout GraphicsContext, size: CGSize, t: Double, energy: Double) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        context.translateBy(x: center.x, y: center.y)
        let ringCount = active ? 10 : 6
        let segments = active ? 96 : 64
        for ring in 0..<ringCount {
            let v = Double(ring) / Double(max(1, ringCount - 1))
            let r = 72.0 + 34.0 * v
            var curve = Path()
            for i in 0...segments {
                let a = Double(i) * 2.0 * .pi / Double(segments)
                let wave = sin(a * 3.0 + t * 1.1 + v * 3.5) + 0.45 * cos(5.0 * a - t * 1.3 + v * 2.6)
                let amp: Double = active ? (4.0 + 14.0 * energy) : 2.5
                let radius = r + wave * amp
                let p = CGPoint(x: radius * cos(a), y: radius * sin(a))
                if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
            }
            curve.closeSubpath()
            let color = Color(hue: 0.47 + v * 0.15, saturation: 0.68, brightness: 1.0)
            let baseOpacity: Double = active ? 0.78 : 0.46
            context.stroke(
                curve,
                with: .color(color.opacity(baseOpacity - v * 0.42)),
                lineWidth: ring == 0 ? 1.8 : 0.75
            )
        }
        let baseHeights: [Double] = [44, 26, 36, 18, 12, 6]
        for i in -5...5 {
            let x = Double(i)
            let amp: Double = active
                ? (0.28 + 0.72 * energy) * (0.72 + 0.28 * sin(8.0 * t + x * 1.4))
                : 0.42
            let h = 6.0 + amp * baseHeights[abs(i)]
            let rect = CGRect(x: x * 7.5 - 2.1, y: -h / 2.0, width: 4.2, height: h)
            context.fill(
                Path(roundedRect: rect, cornerRadius: 3),
                with: .color(i.isMultiple(of: 2) ? .white : Palette.aqua)
            )
        }
    }
}

/// Compact live RMS level bars shown above the push-to-talk button during active recording.
struct VoiceLevelBar: View {
    let level: Float
    let cancelling: Bool

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { idx in
                let weight: [Float] = [0.55, 0.85, 1.0, 0.85, 0.55]
                let h = CGFloat(6 + max(0.08, min(1, level * weight[idx])) * 16)
                Capsule()
                    .fill(cancelling ? Color.orange : Palette.aqua)
                    .frame(width: 3.5, height: h)
            }
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}

/// Compact status / error banner for disconnect/reconnect and local ASR/TTS/LLM error feedback.
struct RemoteStatusBanner: View {
    let message: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "waveform")
                .font(.caption)
            Text(message)
                .font(.footnote)
                .lineLimit(2)
        }
        .foregroundStyle(isError ? Color.orange : Palette.aqua)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((isError ? Color.orange : Palette.aqua).opacity(0.10), in: Capsule())
    }
}

enum SketchDeliveryState: Equatable {
    case idle
    case sending
    case delivered
    case failed(String)
}

typealias AnnotatedImageSender = (_ question: String, _ jpeg: Data, _ onDelivery: @escaping (SketchDeliveryState) -> Void) -> Void

struct RemoteThread: View {
    let history: Timeline
    var onSendAnnotatedImage: AnnotatedImageSender? = nil
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 24) {
                    ForEach(history.turns) { turn in
                        TurnView(turn: turn, onSendAnnotatedImage: onSendAnnotatedImage)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(.top, 14).padding(.bottom, 6)
            }.scrollDismissesKeyboard(.interactively)
            .onChange(of: history.revision, initial: true) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
}

private struct TurnView: View {
    let turn: Timeline.Turn
    var onSendAnnotatedImage: AnnotatedImageSender? = nil
    @State private var details = false

    @ViewBuilder private var observation: some View {
        if let app = turn.observing {
            Label(app, systemImage: "eye").font(.caption).foregroundStyle(Palette.subtle)
                .accessibilityLabel("正在看" + app)
        }
    }
    private var replyColor: Color { turn.warning || turn.pending ? .orange : Palette.aqua }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(turn.request)
                .padding(.horizontal, 16).padding(.vertical, 11)
                .background(Color(red: 0.105, green: 0.24, blue: 0.275), in: UnevenRoundedRectangle(
                    topLeadingRadius: 20, bottomLeadingRadius: 20, bottomTrailingRadius: 5, topTrailingRadius: 20))
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 42).textSelection(.enabled)

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform").foregroundStyle(replyColor)
                    Text("Jarvis").font(.subheadline.bold())
                    Text(turn.time, style: .time).font(.caption).foregroundStyle(Palette.subtle)
                    Spacer()
                    if turn.pending || turn.warning {
                        Text(turn.pending ? "待确认" : "已停止").font(.caption).foregroundStyle(replyColor)
                    }
                }

                // Compact tool status chips while executing or after completion
                if !turn.actions.isEmpty && turn.stage != nil {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(turn.actions.indices, id: \.self) { i in
                                Label(turn.actions[i], systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Palette.aqua)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Palette.panel, in: Capsule())
                            }
                        }
                    }
                }

                if let stage = turn.stage {
                    VStack(alignment: .leading, spacing: 4) {
                        JarvisSignal(turn.activity).frame(height: 44)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text(stage).fixedSize()
                                Spacer(minLength: 0)
                                observation
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(stage)
                                observation
                            }
                        }.font(.subheadline.weight(.medium)).foregroundStyle(Palette.aqua)
                    }
                    .padding(.horizontal, 14).padding(.top, 4).padding(.bottom, 12)
                    .background(LinearGradient(colors: [Palette.aqua.opacity(0.075), Color.indigo.opacity(0.10)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.aqua.opacity(0.13)))
                }

                if let answer = turn.answer, !answer.isEmpty {
                    Text(answer).lineSpacing(4).textSelection(.enabled)
                }

                if !turn.attachments.isEmpty {
                    RichMediaAttachmentStack(
                        attachments: turn.attachments,
                        onSendAnnotatedImage: onSendAnnotatedImage
                    )
                }

                if !turn.actions.isEmpty || (turn.answer != nil && (turn.provider != nil || turn.usage != nil || turn.confidence != nil)) {
                    Button { withAnimation(.snappy) { details.toggle() } } label: {
                        HStack(spacing: 6) {
                            if !turn.actions.isEmpty { Text("\(turn.actions.count) 步操作") }
                            Text("详情")
                            Image(systemName: "chevron.down").font(.caption2).rotationEffect(.degrees(details ? 180 : 0))
                        }.font(.caption).foregroundStyle(Palette.subtle).padding(.vertical, 5).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if details {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(turn.actions.indices, id: \.self) { i in
                                Label(turn.actions[i], systemImage: "checkmark.circle.fill").font(.subheadline)
                            }
                            if let provider = turn.provider { Text(provider) }
                            if let confidence = turn.confidence { Text(confidence) }
                            if let usage = turn.usage { Text(usage) }
                        }.font(.caption).foregroundStyle(Palette.subtle)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Compact Multimodal Image Capture & Question Sheet

enum PhoneImageCompressor {
    /// Downscales an image to fit within `maxDimension` and compresses to bounded JPEG bytes for TLS-PSK delivery.
    static func compressJPEG(_ image: UIImage, maxDimension: CGFloat = 1024, maxBytes: Int = 700_000) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        for quality in [CGFloat(0.75), 0.58, 0.42] {
            if let data = resized.jpegData(compressionQuality: quality), data.count <= maxBytes {
                return data
            }
        }
        return resized.jpegData(compressionQuality: 0.30)
    }
}

struct CameraCaptureSheet: UIViewControllerRepresentable {
    let onPicked: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onPicked: (UIImage) -> Void
        let onCancel: () -> Void

        init(onPicked: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onPicked = onPicked
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onPicked(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}

struct ImageQuestionSheet: View {
    let image: UIImage
    @Binding var question: String
    let onCancel: () -> Void
    let onSend: () -> Void

    private let quickPresets: [(String, String)] = [
        ("药品说明", "帮我看看这个药品的用法用量和注意事项"),
        ("报错码", "帮我看看这个报错码是什么意思，怎么处理"),
        ("冰箱食材", "帮我看看这些食材能做什么家常菜")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.aqua.opacity(0.18)))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickPresets, id: \.0) { title, prompt in
                            Button(title) {
                                question = prompt
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.aqua)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Palette.panel, in: Capsule())
                        }
                    }
                }

                TextField("想问什么？（例如：这药怎么吃 / 报错码啥意思）", text: $question, axis: .vertical)
                    .lineLimit(1...3)
                    .padding(14)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))

                Text("图片将压缩后发给家中 Mac 中枢解答，遵循 Mac 端设定的本地/云端数据策略。")
                    .font(.caption)
                    .foregroundStyle(Palette.subtle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()
            }
            .padding(20)
            .background(Palette.ink.ignoresSafeArea())
            .navigationTitle("拍图提问")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送", action: onSend)
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Palette.aqua)
    }
}

// MARK: - Sandbox Rich Media Preview Cache & Native Bubbles (Image Viewer / QuickLook / Share / Photos)

enum RichMediaPreviewCache {
    static let maxTotalBytes: Int64 = 32 * 1024 * 1024
    private static let folderName = "JarvisMediaPreview"

    private static var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Writes `attachment` into the App sandbox cache directory and enforces the 32 MB ceiling by evicting oldest files.
    static func cachedURL(for attachment: MediaAttachment) -> URL? {
        guard let dir = cacheDirectory else { return nil }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let safeName = MediaAttachment.sanitizeFilename(
                attachment.filename,
                fallback: attachment.kind == .image ? "image.jpg" : "file.bin"
            )
            let fileURL = dir.appendingPathComponent("\(attachment.id.uuidString)_\(safeName)")
            if !fm.fileExists(atPath: fileURL.path) {
                try attachment.data.write(to: fileURL, options: .atomic)
            } else {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            }
            pruneIfNeeded(in: dir, keeping: fileURL)
            return fileURL
        } catch {
            return nil
        }
    }

    static func pruneIfNeeded(in directory: URL? = nil, keeping protectedURL: URL? = nil) {
        guard let dir = directory ?? cacheDirectory else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }
        var entries = [Entry]()
        var total: Int64 = 0
        for url in files {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, size: size, modified: date))
            total += size
        }
        guard total > maxTotalBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for item in entries {
            if total <= maxTotalBytes { break }
            if let protectedURL, item.url.standardizedFileURL == protectedURL.standardizedFileURL { continue }
            try? fm.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func clearAll() {
        guard let dir = cacheDirectory else { return }
        try? FileManager.default.removeItem(at: dir)
    }
}

private struct RichMediaAttachmentStack: View {
    let attachments: [MediaAttachment]
    var onSendAnnotatedImage: AnnotatedImageSender? = nil
    @State private var fullScreenAttachment: MediaAttachment?
    @State private var directAnnotateAttachment: MediaAttachment?
    @State private var quickLookURL: URL?
    @State private var toastMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(attachments) { attachment in
                if attachment.kind == .image {
                    imageBubble(attachment)
                } else {
                    fileCard(attachment)
                }
            }
            if let toastMessage {
                Text(toastMessage)
                    .font(.caption)
                    .foregroundStyle(Palette.aqua)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Palette.panel, in: Capsule())
            }
        }
        .fullScreenCover(item: $fullScreenAttachment) { attachment in
            FullScreenImageViewer(
                attachment: attachment,
                onSendAnnotatedImage: onSendAnnotatedImage
            ) {
                fullScreenAttachment = nil
            }
        }
        .fullScreenCover(item: $directAnnotateAttachment) { attachment in
            if let img = UIImage(data: attachment.data) {
                SketchAnnotationSheet(
                    baseImage: img,
                    onCancel: { directAnnotateAttachment = nil },
                    onSend: { question, jpeg, onDelivery in
                        guard let sender = onSendAnnotatedImage else {
                            onDelivery(.failed("发送通道未就绪，请重试。"))
                            return
                        }
                        sender(question, jpeg) { state in
                            onDelivery(state)
                            if case .delivered = state {
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(350))
                                    directAnnotateAttachment = nil
                                }
                            }
                        }
                    }
                )
            }
        }
        .sheet(isPresented: Binding(get: { quickLookURL != nil }, set: { if !$0 { quickLookURL = nil } })) {
            if let url = quickLookURL {
                QuickLookPreviewSheet(url: url)
                    .ignoresSafeArea()
            }
        }
    }

    @ViewBuilder
    private func imageBubble(_ attachment: MediaAttachment) -> some View {
        let uiImage = UIImage(data: attachment.data)
        let shareURL = RichMediaPreviewCache.cachedURL(for: attachment)
        VStack(alignment: .leading, spacing: 8) {
            if let uiImage {
                ZStack(alignment: .topTrailing) {
                    Button {
                        fullScreenAttachment = attachment
                    } label: {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: 260, maxHeight: 220)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Palette.aqua.opacity(0.22), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看图片 \(attachment.caption ?? attachment.filename)")

                    if onSendAnnotatedImage != nil {
                        Button {
                            directAnnotateAttachment = attachment
                        } label: {
                            Label("涂鸦标注", systemImage: "pencil.tip.crop.circle")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Palette.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Palette.aqua.opacity(0.92), in: Capsule())
                                .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                        .accessibilityLabel("直接涂鸦标注这张图片")
                    }
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.caption ?? attachment.filename)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Text(attachment.formattedByteCount)
                        .font(.caption2)
                        .foregroundStyle(Palette.subtle)
                }
                Spacer(minLength: 4)
                if uiImage != nil, onSendAnnotatedImage != nil {
                    Button {
                        directAnnotateAttachment = attachment
                    } label: {
                        Label("涂鸦", systemImage: "scribble.variable")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.aqua)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Palette.aqua.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    saveImageToPhotos(attachment)
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)

                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.07), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func fileCard(_ attachment: MediaAttachment) -> some View {
        let cached = RichMediaPreviewCache.cachedURL(for: attachment)
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.aqua.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: fileIconName(for: attachment.filename))
                    .font(.title3)
                    .foregroundStyle(Palette.aqua)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(attachment.filename)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(attachment.formattedByteCount)
                    if let caption = attachment.caption, caption != attachment.filename {
                        Text("· \(caption)")
                    }
                }
                .font(.caption)
                .foregroundStyle(Palette.subtle)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let cached {
                Button {
                    quickLookURL = cached
                } label: {
                    Image(systemName: "eye.fill")
                        .font(.callout)
                        .foregroundStyle(Palette.ink)
                        .frame(width: 34, height: 34)
                        .background(Palette.aqua, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览文件 \(attachment.filename)")

                ShareLink(item: cached) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.callout)
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分享文件 \(attachment.filename)")
            }
        }
        .padding(12)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Palette.aqua.opacity(0.15), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {
            if let cached {
                quickLookURL = cached
            }
        }
    }

    private func fileIconName(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "md", "markdown", "txt", "rtf": return "doc.text"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "ppt", "pptx", "key": return "play.rectangle"
        case "mp4", "mov", "mkv", "m4v": return "film"
        case "mp3", "m4a", "wav", "flac": return "music.note"
        case "zip", "tar", "gz", "7z": return "archivebox"
        case "jpg", "jpeg", "png", "heic", "webp": return "photo"
        default: return "doc.fill"
        }
    }

    private func saveImageToPhotos(_ attachment: MediaAttachment) {
        let imageData = attachment.data
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                showToast("请在系统设置中允许「家庭遥控」保存图片到相册")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: imageData, options: nil)
                }
                showToast("已保存到系统相册")
            } catch {
                showToast("保存相册失败，请稍后重试")
            }
        }
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if toastMessage == text {
                toastMessage = nil
            }
        }
    }
}

private struct FullScreenImageViewer: View {
    let attachment: MediaAttachment
    var onSendAnnotatedImage: AnnotatedImageSender? = nil
    let onClose: () -> Void

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var saveHint: String?
    @State private var showAnnotate = false

    var body: some View {
        let uiImage = UIImage(data: attachment.data)
        let shareURL = RichMediaPreviewCache.cachedURL(for: attachment)
        ZStack {
            Color.black.ignoresSafeArea()

            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                scale = max(1.0, min(5.0, lastScale * value.magnification))
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) {
                            scale = scale > 1.05 ? 1.0 : 2.5
                            lastScale = scale
                        }
                    }
            }

            VStack {
                HStack(spacing: 12) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    Spacer()
                    if uiImage != nil, onSendAnnotatedImage != nil {
                        Button {
                            showAnnotate = true
                        } label: {
                            Label("涂鸦", systemImage: "pencil.tip.crop.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Palette.ink)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .background(Palette.aqua, in: Capsule())
                        }
                    }
                    Button {
                        saveToPhotos()
                    } label: {
                        Label("存相册", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.16), in: Capsule())
                    }
                    if let shareURL {
                        ShareLink(item: shareURL) {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .background(.white.opacity(0.16), in: Capsule())
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                Spacer()

                VStack(spacing: 6) {
                    if let saveHint {
                        Text(saveHint)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.aqua)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.72), in: Capsule())
                    }
                    Text("\(attachment.caption ?? attachment.filename) · \(attachment.formattedByteCount)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                .padding(.bottom, 26)
            }
        }
        .preferredColorScheme(.dark)
        .tint(Palette.aqua)
        .fullScreenCover(isPresented: $showAnnotate) {
            if let uiImage {
                SketchAnnotationSheet(
                    baseImage: uiImage,
                    onCancel: { showAnnotate = false },
                    onSend: { question, jpeg, onDelivery in
                        guard let sender = onSendAnnotatedImage else {
                            onDelivery(.failed("发送通道未就绪，请重试。"))
                            return
                        }
                        sender(question, jpeg) { state in
                            onDelivery(state)
                            if case .delivered = state {
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(350))
                                    showAnnotate = false
                                    onClose()
                                }
                            }
                        }
                    }
                )
            }
        }
    }

    private func saveToPhotos() {
        let imageData = attachment.data
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                saveHint = "请在系统设置中允许访问相册"
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, data: imageData, options: nil)
                }
                saveHint = "已保存到系统相册"
            } catch {
                saveHint = "保存失败，请稍后重试"
            }
        }
    }
}

private struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Native PencilKit Annotation & Blank Sketchpad (Zero Disk Persistence)

@MainActor
private final class PencilKitCanvasController {
    weak var canvasView: PKCanvasView?

    func undo() {
        canvasView?.undoManager?.undo()
    }

    func clear() {
        canvasView?.drawing = PKDrawing()
    }
}

private struct PencilKitCanvasRepresentable: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    let inkColor: UIColor
    let strokeWidth: CGFloat
    let isEraser: Bool
    let controller: PencilKitCanvasController

    func makeCoordinator() -> Coordinator {
        Coordinator(drawing: $drawing)
    }

    func makeUIView(context: Context) -> PKCanvasView {
        let view = PKCanvasView()
        view.drawingPolicy = .anyInput
        view.backgroundColor = .clear
        view.isOpaque = false
        view.delegate = context.coordinator
        view.drawing = drawing
        view.tool = currentTool()
        controller.canvasView = view
        return view
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {
        controller.canvasView = uiView
        uiView.tool = currentTool()
        if uiView.drawing.dataRepresentation() != drawing.dataRepresentation() {
            uiView.drawing = drawing
        }
    }

    private func currentTool() -> PKTool {
        if isEraser {
            return PKEraserTool(.vector)
        }
        return PKInkingTool(.pen, color: inkColor, width: strokeWidth)
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        @Binding var drawing: PKDrawing
        init(drawing: Binding<PKDrawing>) { _drawing = drawing }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            drawing = canvasView.drawing
        }
    }
}

private enum SketchCompositor {
    /// Normalizes EXIF image orientation so camera/album photos align 1:1 with PencilKit strokes.
    static func normalizedOrientationImage(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up, image.size.width > 0, image.size.height > 0 else {
            return image
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    /// Computes aspect-fit image frame inside a given canvas viewport.
    static func aspectFitRect(imageSize: CGSize, in bounds: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    /// Pure in-memory compositing of optional base image + PencilKit strokes -> bounded JPEG (<= 4 MB).
    /// Expands capture rect to cover edge strokes so annotations drawn up to the border are never cropped.
    static func compositeJPEG(
        baseImage: UIImage?,
        drawing: PKDrawing,
        canvasSize: CGSize,
        darkPaper: Bool
    ) -> Data? {
        let safeSize = CGSize(width: max(1, canvasSize.width), height: max(1, canvasSize.height))
        let canvasBounds = CGRect(origin: .zero, size: safeSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0

        if let rawBase = baseImage {
            let upright = normalizedOrientationImage(rawBase)
            let fitRect = aspectFitRect(imageSize: upright.size, in: safeSize)
            let strokeBounds = drawing.bounds
            let sourceRect: CGRect
            if !strokeBounds.isEmpty && !strokeBounds.isNull {
                let padded = strokeBounds.insetBy(dx: -4, dy: -4).intersection(canvasBounds)
                sourceRect = padded.isNull ? fitRect : fitRect.union(padded)
            } else {
                sourceRect = fitRect
            }

            let baseScale = max(upright.size.width / max(1, fitRect.width), upright.size.height / max(1, fitRect.height))
            let rawOutW = sourceRect.width * baseScale
            let rawOutH = sourceRect.height * baseScale
            let longest = max(rawOutW, rawOutH)
            let clamp = longest > 1440.0 ? (1440.0 / longest) : 1.0
            let effectiveScale = baseScale * clamp

            let outSize = CGSize(
                width: max(1, (sourceRect.width * effectiveScale).rounded()),
                height: max(1, (sourceRect.height * effectiveScale).rounded())
            )
            let imageDrawRect = CGRect(
                x: (fitRect.minX - sourceRect.minX) * effectiveScale,
                y: (fitRect.minY - sourceRect.minY) * effectiveScale,
                width: fitRect.width * effectiveScale,
                height: fitRect.height * effectiveScale
            )
            let strokeImage = drawing.image(from: sourceRect, scale: max(1.0, effectiveScale))
            let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
            let merged = renderer.image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: outSize))
                upright.draw(in: imageDrawRect)
                strokeImage.draw(in: CGRect(origin: .zero, size: outSize))
            }
            return PhoneImageCompressor.compressJPEG(merged, maxDimension: 1440, maxBytes: MediaAttachment.maxImageBytes)
        }

        // Blank sketchpad mode: cover full viewport + any strokes near edges
        let targetLongest: CGFloat = 1280
        let scale = targetLongest / max(safeSize.width, safeSize.height)
        let outSize = CGSize(
            width: max(1, (safeSize.width * scale).rounded()),
            height: max(1, (safeSize.height * scale).rounded())
        )
        let strokeImage = drawing.image(from: canvasBounds, scale: max(1.0, scale))
        let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
        let merged = renderer.image { ctx in
            let bgColor = darkPaper ? UIColor(red: 0.05, green: 0.09, blue: 0.14, alpha: 1.0) : UIColor.white
            bgColor.setFill()
            ctx.fill(CGRect(origin: .zero, size: outSize))
            strokeImage.draw(in: CGRect(origin: .zero, size: outSize))
        }
        return PhoneImageCompressor.compressJPEG(merged, maxDimension: 1280, maxBytes: MediaAttachment.maxImageBytes)
    }
}

struct SketchAnnotationSheet: View {
    let baseImage: UIImage?
    let onCancel: () -> Void
    let onSend: AnnotatedImageSender

    @State private var drawing = PKDrawing()
    @State private var selectedColorIndex = 0
    @State private var strokeWidth: CGFloat = 6
    @State private var isEraser = false
    @State private var darkPaper = true
    @State private var note = ""
    @State private var canvasSize: CGSize = CGSize(width: 360, height: 420)
    @State private var controller = PencilKitCanvasController()
    @State private var deliveryState: SketchDeliveryState = .idle
    @State private var lastProjectToMac = false

    private let colorChoices: [(name: String, uiColor: UIColor, color: Color)] = [
        ("红", .systemRed, .red),
        ("青", UIColor(red: 0.39, green: 0.96, blue: 0.89, alpha: 1.0), Palette.aqua),
        ("黄", .systemYellow, .yellow),
        ("绿", .systemGreen, .green),
        ("白", .white, .white),
        ("黑", .black, .black)
    ]

    private let widthChoices: [(label: String, value: CGFloat)] = [
        ("细", 3.5),
        ("中", 6.5),
        ("粗", 12.0)
    ]

    private var isSendingNow: Bool {
        if case .sending = deliveryState { return true }
        return false
    }

    private var canSubmit: Bool {
        !isSendingNow && (baseImage != nil || !drawing.strokes.isEmpty)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GeometryReader { geo in
                    ZStack {
                        if let baseImage {
                            Color.black
                            Image(uiImage: baseImage)
                                .resizable()
                                .scaledToFit()
                                .frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(darkPaper ? Color(red: 0.05, green: 0.09, blue: 0.14) : Color.white)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Palette.aqua.opacity(0.22), lineWidth: 1)
                                )
                        }

                        PencilKitCanvasRepresentable(
                            drawing: $drawing,
                            inkColor: colorChoices[selectedColorIndex].uiColor,
                            strokeWidth: strokeWidth,
                            isEraser: isEraser,
                            controller: controller
                        )
                        .clipShape(RoundedRectangle(cornerRadius: baseImage == nil ? 18 : 12, style: .continuous))
                    }
                    .onAppear { canvasSize = geo.size }
                    .onChange(of: geo.size) { _, newSize in canvasSize = newSize }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

                statusFeedbackBanner

                toolBar

                TextField(
                    baseImage != nil
                        ? "可选说明（例如：红圈里的这是什么？）"
                        : "可选说明（例如：帮我看看画的是什么，或直接投到 Mac 屏幕）",
                    text: $note
                )
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
                .disabled(isSendingNow)

                HStack(spacing: 10) {
                    Button {
                        submit(projectToMac: true)
                    } label: {
                        Label(isSendingNow && lastProjectToMac ? "发送中…" : "投到 Mac 屏幕", systemImage: "macwindow.on.rectangle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Palette.panel, in: Capsule())
                            .overlay(Capsule().stroke(Palette.aqua.opacity(0.35), lineWidth: 1))
                            .foregroundStyle(Palette.aqua)
                    }
                    .disabled(!canSubmit)

                    Button {
                        submit(projectToMac: false)
                    } label: {
                        Label(isSendingNow && !lastProjectToMac ? "发送中…" : "发给 Jarvis", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Palette.aqua, in: Capsule())
                            .foregroundStyle(Palette.ink)
                    }
                    .disabled(!canSubmit)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .background(Palette.ink.ignoresSafeArea())
            .navigationTitle(baseImage != nil ? "涂鸦圈选批注" : "随手画板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                if baseImage == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button(darkPaper ? "白底" : "深色") {
                            darkPaper.toggle()
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Palette.aqua)
    }

    @ViewBuilder
    private var statusFeedbackBanner: some View {
        switch deliveryState {
        case .idle:
            EmptyView()
        case .sending:
            HStack(spacing: 8) {
                ProgressView()
                    .tint(Palette.aqua)
                    .controlSize(.small)
                Text("正在发送涂鸦到 Mac 中枢，画稿已保留…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.aqua)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.aqua.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        case .delivered:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("已送达 Mac 中枢")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer(minLength: 6)
                Button("重试发送") {
                    submit(projectToMac: lastProjectToMac)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Palette.aqua, in: Capsule())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var toolBar: some View {
        HStack(spacing: 8) {
            ForEach(colorChoices.indices, id: \.self) { idx in
                let choice = colorChoices[idx]
                Button {
                    isEraser = false
                    selectedColorIndex = idx
                } label: {
                    Circle()
                        .fill(choice.color)
                        .frame(width: 24, height: 24)
                        .overlay(
                            Circle()
                                .stroke(
                                    (!isEraser && selectedColorIndex == idx) ? Palette.aqua : .white.opacity(0.35),
                                    lineWidth: (!isEraser && selectedColorIndex == idx) ? 2.5 : 1
                                )
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("画笔颜色 \(choice.name)")
            }

            Spacer(minLength: 4)

            ForEach(widthChoices, id: \.label) { item in
                Button(item.label) {
                    isEraser = false
                    strokeWidth = item.value
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background((!isEraser && strokeWidth == item.value) ? Palette.aqua.opacity(0.25) : Palette.panel, in: Capsule())
                .foregroundStyle((!isEraser && strokeWidth == item.value) ? Palette.aqua : .white)
                .buttonStyle(.plain)
            }

            Button {
                isEraser.toggle()
            } label: {
                Image(systemName: "eraser.fill")
                    .font(.callout)
                    .foregroundStyle(isEraser ? Palette.ink : .white)
                    .frame(width: 32, height: 32)
                    .background(isEraser ? Palette.aqua : Palette.panel, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("橡皮擦")

            Button {
                controller.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Palette.panel, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("撤销")

            Button {
                controller.clear()
                drawing = PKDrawing()
                deliveryState = .idle
            } label: {
                Image(systemName: "trash")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(width: 32, height: 32)
                    .background(Palette.panel, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清空笔迹")
        }
        .padding(.horizontal, 4)
        .disabled(isSendingNow)
    }

    private func submit(projectToMac: Bool) {
        lastProjectToMac = projectToMac
        guard let jpeg = SketchCompositor.compositeJPEG(
            baseImage: baseImage,
            drawing: drawing,
            canvasSize: canvasSize,
            darkPaper: darkPaper
        ) else {
            deliveryState = .failed("图片合成失败，画稿已保留，请重试或缩小画幅。")
            return
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if projectToMac {
            prompt = trimmedNote.isEmpty ? "把这张涂鸦投到 Mac 屏幕" : "把这张涂鸦投到 Mac 屏幕：\(trimmedNote)"
        } else if !trimmedNote.isEmpty {
            prompt = trimmedNote
        } else if baseImage != nil {
            prompt = "请帮我看看图中标注或圈出来的位置是什么。"
        } else {
            prompt = "请帮我看看我画的这张涂鸦内容。"
        }
        deliveryState = .sending
        onSend(prompt, jpeg) { state in
            deliveryState = state
        }
    }
}
