import SwiftUI

/// A bounded UI history, separate from the much smaller context sent to the planner.
public struct Timeline: Sendable {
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

        public init(id: UUID = UUID(), request: String, actions: [String] = [],
                    answer: String? = nil, stage: String? = nil,
                    activity: JarvisActivity? = nil, observing: String? = nil,
                    provider: String? = nil, confidence: String? = nil,
                    usage: String? = nil, warning: Bool = false, pending: Bool = false) {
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
        turns[idx] = turn
        revision += 1
    }

    public mutating func update(_ reply: Feedback) {
        guard var turn = turns.last else { return }
        if let original = reply.transcript, !original.isEmpty { turn.request = original }
        if let confidence = reply.confidence { turn.confidence = confidence }
        if let actions = reply.actions { turn.actions = actions }
        turn.usage = reply.usage ?? turn.usage
        turn.provider = reply.provider ?? turn.provider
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
        revision += 1
    }
}

public struct ConversationList: View {
    private let history: Timeline
    public init(_ history: Timeline) { self.history = history }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:16) {
                    ForEach(history.turns) { item in
                        VStack(alignment:.leading,spacing:10) {
                            HStack {
                                Text("我").bold()
                                Spacer()
                                Text(item.time,style:.time).monospacedDigit()
                            }.font(.caption).foregroundStyle(.secondary)
                            Text(item.request).font(.body.weight(.medium)).textSelection(.enabled)
                            if !item.actions.isEmpty || item.stage != nil {
                                VStack(alignment:.leading,spacing:7) {
                                    ForEach(item.actions.indices,id:\.self) { index in
                                        Label(item.actions[index],systemImage:"checkmark.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                    if let stage = item.stage {
                                        HStack(spacing:7) {
                                            JarvisSignal(item.activity).frame(width:72,height:28)
                                            Text(stage).fontWeight(.medium)
                                        }
                                    }
                                }.font(.callout)
                                .padding(.horizontal,12).padding(.vertical,9)
                                .frame(maxWidth:.infinity,alignment:.leading)
                                .background(.quaternary.opacity(0.65),in:RoundedRectangle(cornerRadius:10))
                            }
                            if let answer = item.answer {
                                HStack(spacing:6) {
                                    Label("Jarvis",systemImage:"waveform").bold().foregroundStyle(.mint)
                                    Spacer()
                                    Text(item.pending ? "待确认" : item.warning ? "已停止" : "已回复")
                                        .foregroundStyle(item.warning || item.pending ? Color.orange : Color.secondary)
                                }.font(.caption)
                                Text(answer).textSelection(.enabled)
                                if item.provider != nil || item.usage != nil || item.confidence != nil {
                                    DisclosureGroup("详情") {
                                        VStack(alignment:.leading,spacing:4) {
                                            if let provider = item.provider { Text(provider) }
                                            if let confidence = item.confidence { Text(confidence) }
                                            if let usage = item.usage { Text("云端用量 · " + usage) }
                                        }.frame(maxWidth:.infinity,alignment:.leading)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                        .padding(14).background(.background.opacity(0.62),in:RoundedRectangle(cornerRadius:16))
                        .overlay(RoundedRectangle(cornerRadius:16).stroke(.quaternary))
                    }
                    Color.clear.frame(height:1).id("end")
                }.padding(.horizontal,14).padding(.top,8)
            }.scrollDismissesKeyboard(.interactively)
            .onChange(of:history.revision,initial:true) { proxy.scrollTo("end",anchor:.bottom) }
        }
    }
}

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
