import SwiftUI

enum Palette {
    static let aqua = Color(red:0.39,green:0.96,blue:0.89)
    static let ink = Color(red:0.025,green:0.055,blue:0.085)
    static let subtle = Color(red:0.61,green:0.69,blue:0.76)
    static let panel = Color(red:0.076,green:0.115,blue:0.166)
}

struct VoiceHalo: View {
    var active = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors:[Palette.aqua.opacity(0.25),.cyan.opacity(0.08),.clear],
                                          center:.center,startRadius:0,endRadius:130))
            Circle().fill(LinearGradient(colors:[.cyan.opacity(0.18),Palette.ink,.blue.opacity(0.18)],
                                           startPoint:.topLeading,endPoint:.bottomTrailing)).padding(42)
            TimelineView(.animation(minimumInterval:1/24,paused:still)) { frame in
                let t = still ? 0.0 : frame.date.timeIntervalSinceReferenceDate
                Canvas { context, size in
                    let center = CGPoint(x:size.width/2,y:size.height/2)
                    context.translateBy(x:center.x,y:center.y)
                    for ring in 0..<16 {
                        let v = Double(ring)/15
                        let r = 72 + 35*v
                        var curve = Path()
                        for i in 0...180 {
                            let a = Double(i) * .pi / 90
                            let wave = sin(a*3 + t*0.65 + v*4) + 0.5*cos(5*a - t*0.8 + v*3)
                            let radius = r + wave * (active ? 10 : 5)
                            let p = CGPoint(x:radius*cos(a),y:radius*sin(a))
                            if i == 0 { curve.move(to:p) } else { curve.addLine(to:p) }
                        }
                        curve.closeSubpath()
                        let color = Color(hue:0.47+v*0.15,saturation:0.68,brightness:1)
                        context.stroke(curve,with:.color(color.opacity(0.74 - v*0.61)),lineWidth:ring == 0 ? 1.8 : 0.7)
                    }
                    for i in -5...5 {
                        let x = Double(i)
                        let amp = active ? 0.65 + 0.35*sin(6*t + x*1.5) : 0.8 + 0.2*cos(t+x)
                        let h = 6 + amp * [47.0,25,39,17,12,0][abs(i)]
                        let frame = CGRect(x:x*7.5-2.1,y:-h/2,width:4.2,height:h)
                        context.fill(Path(roundedRect:frame,cornerRadius:3),with:.color(i.isMultiple(of:2) ? .white : Palette.aqua))
                    }
                }
            }
        }.frame(width:260,height:260).accessibilityHidden(true)
    }
}

struct RemoteThread: View {
    let history: Timeline
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:26) {
                    ForEach(history.turns) { turn in TurnView(turn:turn) }
                    Color.clear.frame(height:1).id("bottom")
                }.padding(.top,18).padding(.bottom,6)
            }.scrollDismissesKeyboard(.interactively)
            .onChange(of:history.revision,initial:true) { proxy.scrollTo("bottom",anchor:.bottom) }
        }
    }
}

private struct TurnView: View {
    let turn:Timeline.Turn
    @State private var details = false
    @ViewBuilder private var observation: some View {
        if let app = turn.observing {
            Label(app,systemImage:"eye").font(.caption).foregroundStyle(Palette.subtle)
                .accessibilityLabel("正在看" + app)
        }
    }
    private var replyColor: Color { turn.warning || turn.pending ? .orange : Palette.aqua }

    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            Text(turn.request)
                .padding(.horizontal,16).padding(.vertical,12)
                .background(Color(red:0.105,green:0.24,blue:0.275),in:UnevenRoundedRectangle(
                    topLeadingRadius:20,bottomLeadingRadius:20,bottomTrailingRadius:5,topTrailingRadius:20))
                .frame(maxWidth:.infinity,alignment:.trailing).padding(.leading,42).textSelection(.enabled)
            VStack(alignment:.leading,spacing:10) {
                HStack(spacing:7) {
                    Image(systemName:"waveform").foregroundStyle(replyColor)
                    Text("Jarvis").font(.subheadline.bold())
                    Text(turn.time,style:.time).font(.caption).foregroundStyle(Palette.subtle)
                    Spacer()
                    if turn.pending || turn.warning {
                        Text(turn.pending ? "待确认" : "已停止").font(.caption).foregroundStyle(replyColor)
                    }
                }
                if let stage = turn.stage {
                    if let latest = turn.actions.last {
                        Label(latest,systemImage:"checkmark.circle").foregroundStyle(Palette.subtle).font(.subheadline)
                    }
                    VStack(alignment:.leading,spacing:4) {
                        JarvisSignal(turn.activity).frame(height:56)
                        ViewThatFits(in:.horizontal) {
                            HStack(spacing:8) {
                                Text(stage).fixedSize()
                                Spacer(minLength:0)
                                observation
                            }
                            VStack(alignment:.leading,spacing:6) {
                                Text(stage)
                                observation
                            }
                        }.font(.body.weight(.medium)).foregroundStyle(Palette.aqua)
                    }
                    .padding(.horizontal,16).padding(.top,4).padding(.bottom,16)
                    .background(LinearGradient(colors:[Palette.aqua.opacity(0.075),Color.indigo.opacity(0.10)],
                                               startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:18))
                    .overlay(RoundedRectangle(cornerRadius:18).stroke(Palette.aqua.opacity(0.13)))
                }
                if let answer = turn.answer {
                    Text(answer).lineSpacing(4).textSelection(.enabled)
                }
                if !turn.actions.isEmpty || turn.answer != nil && (turn.provider != nil || turn.usage != nil || turn.confidence != nil) {
                    Button { withAnimation(.snappy) { details.toggle() } } label: {
                        HStack(spacing:6) {
                            if !turn.actions.isEmpty { Text("\(turn.actions.count) 步操作") }
                            Text("详情")
                            Image(systemName:"chevron.down").font(.caption2).rotationEffect(.degrees(details ? 180 : 0))
                        }.font(.caption).foregroundStyle(Palette.subtle).padding(.vertical,5).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if details {
                        VStack(alignment:.leading,spacing:9) {
                            ForEach(turn.actions.indices,id:\.self) { i in
                                Label(turn.actions[i],systemImage:"checkmark.circle.fill").font(.subheadline)
                            }
                            if let provider = turn.provider { Text(provider) }
                            if let confidence = turn.confidence { Text(confidence) }
                            if let usage = turn.usage { Text(usage) }
                        }.font(.caption).foregroundStyle(Palette.subtle)
                        .frame(maxWidth:.infinity,alignment:.leading).padding(14)
                        .background(Palette.panel,in:RoundedRectangle(cornerRadius:16))
                    }
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
