import SwiftUI

/// A bounded UI history, separate from the much smaller context sent to the planner.
public struct Timeline: Sendable {
    public struct Turn: Identifiable, Sendable {
        public let id = UUID()
        let time = Date()
        public var request: String
        public var actions: [String] = []
        public var answer: String?
        public var stage: String?
        public var provider: String?
        public var confidence: String?
        public var usage: String?
        public var warning = false
        public var pending = false
    }
    public private(set) var turns: [Turn] = []
    public private(set) var revision = 0
    public init() {}

    public mutating func begin(_ text: String) {
        if !turns.isEmpty && turns[turns.count-1].pending {
            turns[turns.count-1].pending = false
            turns[turns.count-1].answer = "确认已结束"
        }
        turns.append(Turn(request:text,stage:"正在连接…"))
        if turns.count > 30 { turns.removeFirst() }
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
            turn.stage = reply.message == turn.actions.last ? "正在核对结果…" : reply.message
        } else {
            turn.stage = nil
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
                            if let confidence = item.confidence {
                                Text(confidence).font(.caption2).foregroundStyle(.secondary)
                            }
                            if !item.actions.isEmpty || item.stage != nil {
                                VStack(alignment:.leading,spacing:7) {
                                    ForEach(item.actions.indices,id:\.self) { index in
                                        Label(item.actions[index],systemImage:"checkmark.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                    if let stage = item.stage {
                                        HStack(spacing:7) {
                                            ProgressView().controlSize(.small)
                                            Text(stage).foregroundStyle(.mint)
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
                                    if let provider = item.provider { Text(provider).foregroundStyle(.secondary) }
                                    Spacer()
                                    Text(item.pending ? "待确认" : item.warning ? "已停止" : "已回复")
                                        .foregroundStyle(item.warning || item.pending ? Color.orange : Color.secondary)
                                }.font(.caption)
                                Text(answer).textSelection(.enabled)
                                if let usage = item.usage {
                                    Text("云端用量 · " + usage).font(.caption2).foregroundStyle(.secondary)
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
