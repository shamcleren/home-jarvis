import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A bounded UI history, separate from the much smaller context sent to the planner.
public struct Timeline: Sendable {
    public static let maxRetainedAttachmentBytes = 48 * 1024 * 1024

    public struct Turn: Identifiable, Sendable {
        public let id: UUID
        let time = Date()
        public var request: String
        public var actions: [String] = []
        public var answer: String?
        public var stage: String?
        public var activity: JarvisActivity?
        public var observing: String?
        public var provider: String?
        public var confidence: String?
        public var usage: String?
        public var warning = false
        public var pending = false
        public var attachments: [MediaAttachment] = []

        public init(id: UUID = UUID(), request: String, actions: [String] = [],
                    answer: String? = nil, stage: String? = nil,
                    activity: JarvisActivity? = nil, observing: String? = nil,
                    provider: String? = nil, confidence: String? = nil,
                    usage: String? = nil, warning: Bool = false, pending: Bool = false,
                    attachments: [MediaAttachment] = []) {
            self.id = id
            self.request = request
            self.actions = actions
            self.answer = answer
            self.stage = stage
            self.activity = activity
            self.observing = observing
            self.provider = provider
            self.confidence = confidence
            self.usage = usage
            self.warning = warning
            self.pending = pending
            self.attachments = attachments
        }
    }
    public private(set) var turns: [Turn] = []
    public private(set) var revision = 0
    public init() {}

    public mutating func begin(_ text: String) {
        if !turns.isEmpty && turns[turns.count-1].pending {
            turns[turns.count-1].pending = false
            turns[turns.count-1].answer = "确认已结束"
        }
        turns.append(Turn(request:text,stage:"稍等一下…"))
        if turns.count > 30 { turns.removeFirst() }
        revision += 1
    }

    public mutating func beginTurn(id: UUID, request: String = "正在听…", stage: String = "我在听…",
                                   activity: JarvisActivity = .listening) {
        if !turns.isEmpty && turns[turns.count-1].pending {
            turns[turns.count-1].pending = false
            turns[turns.count-1].answer = "确认已结束"
        }
        if let idx = turns.firstIndex(where: { $0.id == id }) {
            turns[idx].request = request
            turns[idx].stage = stage
            turns[idx].activity = activity
        } else {
            turns.append(Turn(id: id, request: request, stage: stage, activity: activity))
            if turns.count > 30 { turns.removeFirst() }
        }
        revision += 1
    }

    public mutating func updateUserTranscript(id: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[idx].request = trimmed
        revision += 1
    }

    public mutating func appendAssistantDelta(id: UUID, delta: String) {
        guard !delta.isEmpty, let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[idx].answer = (turns[idx].answer ?? "") + delta
        if turns[idx].activity == .listening || turns[idx].activity == .thinking {
            turns[idx].stage = nil
            turns[idx].activity = nil
        }
        revision += 1
    }

    public mutating func recordToolStatus(id: UUID, label: String, activity: JarvisActivity,
                                          completed: Bool, observing: String? = nil) {
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[idx].activity = activity
        turns[idx].observing = observing
        if completed {
            if turns[idx].actions.last != label {
                turns[idx].actions.append(label)
            }
        }
        turns[idx].stage = label
        revision += 1
    }

    public mutating func appendAttachment(id: UUID, attachment: MediaAttachment) {
        if let idx = turns.firstIndex(where: { $0.id == id }) {
            if !turns[idx].attachments.contains(where: { $0.id == attachment.id }) {
                turns[idx].attachments.append(attachment)
            }
        } else {
            turns.append(Turn(id: id, request: "媒体消息", attachments: [attachment]))
            if turns.count > 30 { turns.removeFirst() }
        }
        evictOldAttachmentsIfNeeded(keepingTurnID: id)
        revision += 1
    }

    private mutating func evictOldAttachmentsIfNeeded(keepingTurnID: UUID? = nil) {
        var total = turns.reduce(0) { sum, t in
            sum + t.attachments.reduce(0) { $0 + $1.data.count }
        }
        guard total > Self.maxRetainedAttachmentBytes else { return }
        for i in turns.indices {
            if total <= Self.maxRetainedAttachmentBytes { break }
            if let keepingTurnID, turns[i].id == keepingTurnID { continue }
            guard !turns[i].attachments.isEmpty else { continue }
            let freed = turns[i].attachments.reduce(0) { $0 + $1.data.count }
            turns[i].attachments.removeAll()
            total -= freed
        }
    }

    public mutating func finishTurn(id: UUID, feedback: Feedback) {
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        var turn = turns[idx]
        if let original = feedback.transcript, !original.isEmpty { turn.request = original }
        if let confidence = feedback.confidence { turn.confidence = confidence }
        if let actions = feedback.actions, !actions.isEmpty { turn.actions = actions }
        turn.usage = feedback.usage ?? turn.usage
        turn.provider = feedback.provider ?? turn.provider
        turn.stage = nil
        turn.activity = nil
        turn.observing = nil
        let finalAnswer = feedback.answer ?? turn.answer ?? feedback.message
        if !finalAnswer.isEmpty { turn.answer = finalAnswer }
        turn.pending = feedback.pending != nil
        turn.warning = feedback.warning == true
        if let incoming = feedback.attachments, !incoming.isEmpty {
            for att in incoming where !turn.attachments.contains(where: { $0.id == att.id }) {
                turn.attachments.append(att)
            }
        }
        turns[idx] = turn
        evictOldAttachmentsIfNeeded(keepingTurnID: id)
        revision += 1
    }

    public mutating func update(_ reply: Feedback) {
        guard var turn = turns.last else { return }
        if let original = reply.transcript, !original.isEmpty { turn.request = original }
        if let confidence = reply.confidence { turn.confidence = confidence }
        if let actions = reply.actions { turn.actions = actions }
        turn.usage = reply.usage ?? turn.usage
        turn.provider = reply.provider ?? turn.provider
        if let incoming = reply.attachments, !incoming.isEmpty {
            for att in incoming where !turn.attachments.contains(where: { $0.id == att.id }) {
                turn.attachments.append(att)
            }
        }
        if reply.inProgress == true {
            turn.activity = reply.activity
            turn.observing = reply.observing
            if reply.message == turn.actions.last {
                turn.stage = reply.activity == .preview || reply.activity == .searchReady ? "我还在听…" : "我再看看…"
            } else {
                turn.stage = reply.message
            }
        } else {
            turn.stage = nil
            turn.activity = nil
            turn.observing = nil
            turn.answer = reply.answer ?? reply.message
            turn.pending = reply.pending != nil
            turn.warning = reply.warning == true
        }
        turns[turns.count-1] = turn
        evictOldAttachmentsIfNeeded(keepingTurnID: turn.id)
        revision += 1
    }
}

public struct ConversationList: View {
    private let history: Timeline
    @State private var followLatest = true
    public init(_ history: Timeline) { self.history = history }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(history.turns) { ConversationTurn(item: $0) }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.horizontal, 16).padding(.top, 12)
            }.scrollDismissesKeyboard(.interactively)
            #if os(macOS)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // Ignore initial idle layout and content changes during a streamed answer.
            .onScrollPhaseChange { previous, phase, context in
                if phase == .interacting { followLatest = false }
                if phase == .idle && (previous == .interacting || previous == .decelerating) {
                    let geometry = context.geometry
                    followLatest = geometry.visibleRect.maxY >= geometry.contentSize.height - 24
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !followLatest && !history.turns.isEmpty {
                    Button {
                        followLatest = true
                        proxy.scrollTo("end", anchor: .bottom)
                    } label: {
                        Label("回到最新", systemImage: "arrow.down")
                    }.buttonStyle(.bordered).controlSize(.small).padding(12)
                }
            }
            #endif
            .onChange(of: history.revision, initial: true) {
                if history.turns.isEmpty { followLatest = true }
                else if followLatest { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}

private struct ConversationTurn: View {
    let item: Timeline.Turn

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label("我", systemImage: "person.fill").font(.caption.bold()).foregroundStyle(.secondary).fixedSize()
                Text(item.request).font(.body.weight(.medium)).textSelection(.enabled)
                Spacer(minLength: 0)
                Text(item.time, style: .time).monospacedDigit().font(.caption)
                    .foregroundStyle(.secondary).fixedSize()
            }
            if !item.actions.isEmpty || item.stage != nil {
                events
            }
            if let answer = item.answer {
                Divider()
                HStack(spacing: 8) {
                    Label { Text("Jarvis").fontWeight(.semibold) } icon: {
                        Image(systemName: "waveform").foregroundStyle(.tint)
                    }
                    if item.pending || item.warning {
                        Label(item.pending ? "待确认" : "请注意", systemImage: item.pending ? "clock" : "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }.font(.callout)
                Text(answer).lineSpacing(3).textSelection(.enabled)
                if !item.attachments.isEmpty {
                    MacAttachmentGallery(attachments: item.attachments)
                }
                if item.provider != nil || item.usage != nil || item.confidence != nil {
                    DisclosureGroup("本轮详情") {
                        VStack(alignment: .leading, spacing: 4) {
                            if let provider = item.provider { Text(provider) }
                            if let confidence = item.confidence { Text(confidence) }
                            if let usage = item.usage { Text("用量 · " + usage) }
                        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            } else if !item.attachments.isEmpty {
                Divider()
                MacAttachmentGallery(attachments: item.attachments)
            }
        }
        .padding(14)
        .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
    }

    private var events: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(item.actions.indices, id: \.self) { index in
                Label(item.actions[index], systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            if let stage = item.stage, stage != item.actions.last {
                HStack(spacing: 7) {
                    JarvisSignal(item.activity).frame(width: 44, height: 18)
                    Text(stage).fontWeight(.medium)
                }
            }
            if let name = item.observing {
                Label(name, systemImage: "eye").foregroundStyle(.secondary)
            }
        }
        .font(.callout).textSelection(.enabled)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct MacAttachmentGallery: View {
    let attachments: [MediaAttachment]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(attachments) { attachment in
                #if os(macOS)
                MacAttachmentCard(attachment: attachment)
                #else
                HStack(spacing: 8) {
                    Image(systemName: attachment.kind == .image ? "photo" : "doc.fill")
                    Text(attachment.filename).lineLimit(1)
                    Spacer()
                    Text(attachment.formattedByteCount).font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                #endif
            }
        }
    }
}

#if os(macOS)
private struct MacAttachmentCard: View {
    let attachment: MediaAttachment

    var body: some View {
        if attachment.kind == .image, let image = NSImage(data: attachment.data) {
            VStack(alignment: .leading, spacing: 6) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 360, maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
                    .onTapGesture { openInSystemPreview() }

                HStack(spacing: 8) {
                    Text(attachment.caption ?? attachment.filename)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("· \(attachment.formattedByteCount)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    Button("打开预览") { openInSystemPreview() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    Button("另存为") { saveToDisk() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        } else {
            HStack(spacing: 10) {
                Image(systemName: fileIconName(for: attachment.filename))
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(attachment.formattedByteCount)
                        if let caption = attachment.caption {
                            Text("· \(caption)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("打开") { openInSystemPreview() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("另存为") { saveToDisk() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func fileIconName(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "md", "txt", "rtf": return "doc.text"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "mp4", "mov", "mkv": return "film"
        case "mp3", "m4a", "wav", "flac": return "music.note"
        case "zip", "tar", "gz": return "archivebox"
        default: return "doc.fill"
        }
    }

    private func openInSystemPreview() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("JarvisMacMediaPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("\(attachment.id.uuidString)-\(attachment.filename)")
        if (try? attachment.data.write(to: target, options: .atomic)) != nil {
            NSWorkspace.shared.open(target)
        }
    }

    private func saveToDisk() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.filename
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? attachment.data.write(to: url, options: .atomic)
        }
    }
}
#endif

/// A compact counterpart to the voice halo. Only the active turn has a clock.
public struct JarvisSignal: View {
    let activity: JarvisActivity
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme

    public init(_ activity: JarvisActivity?) {
        self.activity = activity ?? .thinking
    }

    private var rhythm: (speed:Double, cycles:Double, hue:Double) {
        switch activity {
        case .listening, .preview, .searchReady: (5.5, 3.8, 0.46)
        case .thinking: (1.9, 1.4, 0.54)
        case .looking: (3.0, 2.1, 0.58)
        case .acting: (4.5, 2.6, 0.48)
        }
    }

    public var body: some View {
        let style = rhythm
        let dark = scheme == .dark
        TimelineView(.animation(minimumInterval:1/24,paused:still)) { tick in
            let t = still ? 0 : tick.date.timeIntervalSinceReferenceDate * style.speed
            Canvas { context, size in
                let w = size.width, h = size.height
                let samples = min(140,max(40,Int(w / 2)))
                let focus = 0.5 + 0.24 * sin(t * 0.65)
                for layer in 0..<12 {
                    let v = Double(layer) / 11
                    let ink = Color(hue:style.hue + 0.15 * v, saturation:dark ? 0.68 : 0.9,
                                    brightness:dark ? 1 : 0.72)
                    var curve = Path()
                    for i in 0...samples {
                        let x = Double(i) / Double(samples)
                        let envelope = sin(.pi * x) * (0.42 + 0.58 * exp(-20 * (x-focus) * (x-focus)))
                        let phase = x * 2 * .pi * style.cycles - t + v * 2.7
                        let wave = sin(phase) + 0.36 * sin(phase * 1.7 + t * 1.4 + v * 3)
                        let point = CGPoint(x:x*w,y:h * (0.5 + 0.35 * envelope * wave))
                        if i == 0 { curve.move(to:point) } else { curve.addLine(to:point) }
                    }
                    let rim = layer == 0 || layer == 11
                    context.stroke(curve,with:.color(ink.opacity(rim ? 0.98 : 0.43)),lineWidth:rim ? 1.45 : 0.75)
                }
            }
        }.accessibilityHidden(true)
    }
}
