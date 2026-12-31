// Adapted from MiG-NJU/MiniSkydive b7c2c19 under Apache-2.0.
// HomeJarvis modifications: native iPhone session, local permissions and Chinese controls.
import AppKit
import MiniSkydiveKit
import JarvisLink
import SwiftUI

// MARK: - MiniSkydive Adaptive Design Tokens (Light/Dark macOS Material + Indigo/Cyan/Emerald Spectrum)

enum MSDesign {
    static func adaptive(_ lightHex: UInt32, _ darkHex: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            let isDark = app.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
            return isDark ? NSColor(hex: darkHex, alpha: darkAlpha) : NSColor(hex: lightHex, alpha: lightAlpha)
        })
    }

    static let indigo = adaptive(0x4F46E5, 0x6366F1)
    static let indigoHi = adaptive(0x6366F1, 0x818CF8)
    static let sky = adaptive(0x06B6D4, 0x22D3EE)
    static let emerald = adaptive(0x059669, 0x10B981)
    static let amber = adaptive(0xD97706, 0xF59E0B)
    static let rose = adaptive(0xE11D48, 0xFB7185)
    static let purple = adaptive(0x7C3AED, 0xA855F7)
}

struct IndigoSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? MSDesign.indigo : Color.primary.opacity(0.16))
                    .frame(width: 34, height: 19)
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                    .frame(width: 15, height: 15)
                    .padding(.horizontal, 2)
            }
            .animation(.spring(response: 0.22, dampingFraction: 0.82), value: configuration.isOn)
            .onTapGesture { configuration.isOn.toggle() }
        }
    }
}

struct MSSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.14 : 0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 0.8)
            )
    }
}

// MARK: - MiniSkydive Floating Companion Bar (560pt Frosted Material Capsule + Indigo/Cyan Gradient Border)

struct FloatingCompanionView: View {
    @ObservedObject var vm: MiniSkydiveViewModel
    var openSettings: () -> Void
    var openHistory: () -> Void
    var closeBar: () -> Void
    var onHeightChange: (CGFloat) -> Void
    var onMove: (CGPoint) -> Void

    @FocusState private var inputFocused: Bool
    @State private var drawer: DrawerKind = .none

    enum DrawerKind { case none, ink }

    private let barWidth: CGFloat = 560

    var body: some View {
        VStack(alignment: .center, spacing: 10) {
            if let b = vm.bubble, !b.usesScreenCaption {
                liveResponseCard(b)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            switch drawer {
            case .none:
                EmptyView()
            case .ink:
                inkDrawerCard
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            mainFloatingBar
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(width: barWidth + 36)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { onHeightChange(geo.size.height) }
                    .onChange(of: geo.size.height) { _, h in onHeightChange(h) }
            }
        )
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: drawer)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: vm.bubble?.id)
    }

    // MARK: - Phase Badge Info

    private var phaseDisplay: (label: String, color: Color, busy: Bool) {
        if vm.controller.pending != nil { return ("待确认", MSDesign.amber,true) }
        if vm.controller.busy { return ("执行中", MSDesign.sky,true) }
        return vm.liveEnabled ? ("在线",MSDesign.emerald,false) : ("离线",MSDesign.amber,false)
    }

    // MARK: - Main Slim 52pt Floating Bar

    private var mainFloatingBar: some View {
        let info = phaseDisplay
        let hasText = !vm.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 10) {
            FloatingBarDragHandle(onMove: onMove)
                .frame(width: 24, height: 40)

            Button {
                vm.controller.showConsole?()
                vm.controller.showCode = vm.liveEnabled
            } label: {
                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(vm.liveEnabled ? info.color.opacity(0.18) : Color.primary.opacity(0.08))
                            .frame(width: 30, height: 30)
                        if vm.liveEnabled {
                            BarWaveform(speaking: vm.isSpeaking || vm.controller.busy, level: Double(vm.micLevel), color: info.color)
                        } else {
                            Image(systemName: "mic.slash.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(info.label)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(vm.liveEnabled ? info.color : .secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 116, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.trailing, 4)
                }
                .padding(.leading, 3)
                .padding(.trailing, 6)
                .frame(height: 36)
                .background(Capsule().fill(vm.liveEnabled ? info.color.opacity(0.15) : Color.primary.opacity(0.08)))
                .overlay(Capsule().strokeBorder(vm.liveEnabled ? info.color.opacity(0.72) : Color.primary.opacity(0.30), lineWidth: 1.2))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("iPhone 配对与连接状态")

            // Center: Direct inline prompt input
            TextField(info.busy ? "输入更正，回车打断…" : "输入指令，或用 iPhone 说话…", text: $vm.draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(.primary)
                .focused($inputFocused)
                .disabled(vm.controller.pending != nil)
                .onSubmit {
                    if hasText { vm.submitDraft() }
                }

            // Primary action: Stop (when running) OR Send (when text entered)
            if info.busy {
                Button { vm.stopCurrentTask() } label: {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 7, height: 7)
                        Text("停止").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Capsule().fill(MSDesign.rose))
                }
                .buttonStyle(.plain)
                .help("停止当前动作（Esc）")
            } else if hasText {
                Button { vm.submitDraft() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(
                                LinearGradient(colors: [MSDesign.indigo, MSDesign.sky], startPoint: .topLeading, endPoint: .bottomTrailing)
                            )
                        )
                }
                .buttonStyle(.plain)
            }

            // Subtle divider
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 0.8, height: 20)

            // Right: Compact drawer toggles
            HStack(spacing: 4) {
                barIconButton(
                    vm.ttsEnabled ? "speaker.wave.2.fill" : "speaker.slash",
                    active: vm.ttsEnabled,
                    help: vm.ttsEnabled
                        ? String(localized: "关闭语音回复")
                        : String(localized: "开启本机语音回复")
                ) {
                    vm.toggleTTS()
                }
                barIconButton(
                    "paintbrush.pointed",
                    active: drawer == .ink || vm.overlay.model.drawModeActive || vm.overlay.model.hasActiveInk,
                    help: "\(String(localized: "画笔和字幕")) (\(vm.shortcut(for: .toggleDraw).displayName))"
                ) {
                    drawer = (drawer == .ink) ? .none : .ink
                }
                barIconButton("list.bullet.rectangle",active:false,help:"对话与执行记录",action:openHistory)
                barIconButton("gearshape",active:false,help:"大脑设置",action:openSettings)
                barIconButton("xmark",active:false,help:"隐藏快捷栏（⌥ 空格）",action:closeBar)
            }
        }
        .contextMenu {
            Button("大脑设置",action:openSettings)
            Button("对话与执行记录",action:openHistory)
            Divider()
            Button("退出家庭助手") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 9)
        .frame(width: barWidth, height: 52)
        .background(
            Capsule()
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.22), radius: 10, y: 4)
        )
        .overlay(
            Capsule()
                .stroke(
                    LinearGradient(
                        colors: [
                            (vm.isSpeaking || inputFocused ? MSDesign.sky : MSDesign.indigo).opacity(vm.isSpeaking || inputFocused ? 0.95 : 0.72),
                            (vm.isSpeaking || inputFocused ? MSDesign.indigo : MSDesign.sky).opacity(vm.isSpeaking || inputFocused ? 0.90 : 0.60),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: vm.isSpeaking || inputFocused ? 1.8 : 1.5
                )
        )
    }

    private func barIconButton(_ icon: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? MSDesign.indigo : .secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(active ? MSDesign.indigo.opacity(0.14) : Color.clear))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Live Transcript / Assistant Reply Card

    private func liveResponseCard(_ b: LiveBubble) -> some View {
        let accent = b.isTranscript ? MSDesign.sky : MSDesign.indigo

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if b.isTranscript {
                    JarvisSignal(vm.controller.history.turns.last?.activity).frame(width:62,height:20)
                } else {
                    Circle().fill(accent).frame(width: 6, height: 6)
                }
                Text("JARVIS")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(accent)
                Spacer()
                Button { vm.dismissBubble() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
            }

            let content = Text(b.text)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(b.isTranscript ? .secondary : .primary)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if b.text.count > 260 {
                ScrollView { content }
                    .frame(height: 200)
            } else {
                content
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: barWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.20), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(accent.opacity(0.72), lineWidth: 1.4)
        )
    }

    // MARK: - Screen Ink & Captions Drawer

    private var inkDrawerCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Toggle("屏幕绘制 (\(vm.shortcut(for: .toggleDraw).displayName))", isOn: Binding(
                    get: { vm.overlay.model.drawModeActive },
                    set: { vm.overlay.setDrawMode($0) }
                ))
                .frame(width: 184)
                Spacer(minLength: 0)
                Picker("Tool", selection: Binding(
                    get: { vm.overlay.model.inkTool },
                    set: { vm.overlay.setDrawMode(vm.overlay.model.drawModeActive, tool: $0) }
                )) {
                    Text("画笔").tag(InkToolKind.pen)
                    Text("荧光笔").tag(InkToolKind.marker)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .tint(MSDesign.indigo)
                .frame(width: 118)
                HStack(spacing: 4) {
                    ForEach(InkPalette.names, id: \.self) { name in
                        inkSwatch(name)
                    }
                }
            }
            Divider()
            HStack(spacing: 10) {
                Toggle("回复显示为字幕", isOn: $vm.routeRepliesToCaptions)
                    .frame(width: 196)
                Spacer()
                Button { vm.overlay.clearInk() } label: {
                    Label("清除", systemImage: "eraser")
                }
                .buttonStyle(MSSecondaryButtonStyle())
                .help("清除标记与字幕（Esc）")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .toggleStyle(IndigoSwitchStyle())
        .padding(14)
        .frame(width: barWidth)
        .background(drawerSurface(stroke: MSDesign.indigo.opacity(0.58)))
    }

    private func inkSwatch(_ name: String) -> some View {
        let selected = vm.overlay.model.inkColor == name
        return Button {
            vm.overlay.setDrawMode(vm.overlay.model.drawModeActive, color: name)
        } label: {
            Circle()
                .fill(InkPalette.swiftUIColor(name))
                .overlay(Circle().stroke(.primary.opacity(0.2), lineWidth: 0.8))
                .frame(width: 17, height: 17)
                .frame(width: 24, height: 24)
                .overlay(Circle().stroke(selected ? MSDesign.indigo : .clear, lineWidth: 2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name.capitalized)
    }

    private func drawerSurface(stroke: Color) -> some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(.regularMaterial)
            .shadow(color: Color.black.opacity(0.20), radius: 10, y: 4)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(stroke, lineWidth: 1.4)
            )
    }

}

/// Compact 4-bar animated sine-wave + mic-boosted waveform inside the MiniSkydive Floating Bar.
private struct BarWaveform: View {
    let speaking: Bool
    let level: Double
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.08)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.2) {
                ForEach(0..<4, id: \.self) { i in
                    let w: [Double] = [0.55, 1.0, 0.82, 0.50]
                    let wave = 0.28 + 0.24 * abs(sin(t * (speaking ? 10.0 : 3.2) + Double(i) * 1.1))
                    let boost = min(1.0, level * 1.7 + (speaking ? 0.42 : 0.0))
                    let h = max(4, min(16, (wave + boost * 0.72) * w[i] * 16))
                    Capsule().fill(color).frame(width: 2.4, height: h)
                }
            }
        }
    }
}
