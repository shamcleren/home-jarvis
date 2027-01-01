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

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors:[Palette.aqua.opacity(active ? 0.30 : 0.18),.cyan.opacity(0.06),.clear],
                                          center:.center,startRadius:0,endRadius:130))
            Circle().fill(LinearGradient(colors:[.cyan.opacity(0.16),Palette.ink,.blue.opacity(0.16)],
                                           startPoint:.topLeading,endPoint:.bottomTrailing)).padding(42)
            TimelineView(.animation(minimumInterval: 1/24, paused: still || !active)) { frame in
                let t = (still || !active) ? 0.0 : frame.date.timeIntervalSinceReferenceDate
                let energy = active ? max(0.15, Double(level)) : 0.0
                Canvas { context, size in
                    let center = CGPoint(x: size.width/2, y: size.height/2)
                    context.translateBy(x: center.x, y: center.y)
                    let ringCount = active ? 10 : 6
                    let segments = active ? 96 : 64
                    for ring in 0..<ringCount {
                        let v = Double(ring) / Double(max(1, ringCount - 1))
                        let r = 72 + 34 * v
                        var curve = Path()
                        for i in 0...segments {
                            let a = Double(i) * 2 * .pi / Double(segments)
                            let wave = sin(a*3 + t*1.1 + v*3.5) + 0.45 * cos(5*a - t*1.3 + v*2.6)
                            let radius = r + wave * (active ? (4 + 14 * energy) : 2.5)
                            let p = CGPoint(x: radius*cos(a), y: radius*sin(a))
                            if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
                        }
                        curve.closeSubpath()
                        let color = Color(hue: 0.47 + v*0.15, saturation: 0.68, brightness: 1)
                        context.stroke(curve, with: .color(color.opacity((active ? 0.78 : 0.46) - v*0.42)),
                                       lineWidth: ring == 0 ? 1.8 : 0.75)
                    }
                    let baseHeights: [Double] = [44, 26, 36, 18, 12, 6]
                    for i in -5...5 {
                        let x = Double(i)
                        let amp = active
                            ? (0.28 + 0.72 * energy) * (0.72 + 0.28 * sin(8 * t + x * 1.4))
                            : 0.42
                        let h = 6 + amp * baseHeights[abs(i)]
                        let frame = CGRect(x: x*7.5 - 2.1, y: -h/2, width: 4.2, height: h)
                        context.fill(Path(roundedRect: frame, cornerRadius: 3),
                                     with: .color(i.isMultiple(of: 2) ? .white : Palette.aqua))
                    }
                }
            }
        }.frame(width: 260, height: 260).accessibilityHidden(true)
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

struct RemoteThread: View {
    let history: Timeline
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 24) {
                    ForEach(history.turns) { turn in TurnView(turn: turn) }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(.top, 14).padding(.bottom, 6)
            }.scrollDismissesKeyboard(.interactively)
            .onChange(of: history.revision, initial: true) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
}

private struct TurnView: View {
    let turn: Timeline.Turn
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
