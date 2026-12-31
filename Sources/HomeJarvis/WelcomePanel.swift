import SwiftUI
import JarvisCore
import AVFoundation

struct WelcomePanel: View {
    let model: Controller
    @Environment(\.dismiss) private var dismiss
    @State private var ready: Bool?
    @State private var installing = false
    @State private var message = ""
    private var hasMic: Bool { AVCaptureDevice.default(for:.audio) != nil }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label("开始使用家庭助手",systemImage:"waveform.circle.fill").font(.title.bold())
            Text("先在播放器里播放一段视频，回到控制台输入「暂停」。本地媒体控制无需账号或模型密钥。")
            Divider()
            Label(hasMic ? "已检测到麦克风" : "未检测到麦克风，可用文字或配对手机",systemImage:hasMic ? "mic" : "mic.slash")
            HStack {
                Label(ready == true ? "普通话模型已就绪" : ready == nil ? "检查普通话模型…" : "需要设备端普通话模型",systemImage:"waveform")
                Spacer()
                if ready == false {
                    Button(installing ? "下载中…" : "从 Apple 下载") {
                        installing = true
                        message = ""
                        Task {
                            defer { installing = false }
                            do { try await Mandarin.install(); ready = true }
                            catch { message = error.localizedDescription }
                        }
                    }.disabled(installing)
                }
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.orange) }
            Text("点麦克风开始，第二次点按发送。按 Esc 或超时取消。也可以安装 iPhone 遥控器，在菜单栏选择「配对 iPhone」。").font(.callout).foregroundStyle(.secondary)
            Text("点「免按键」后说「贾维斯」，听到「我在」再提问。回答后 8 秒内可以直接追问。执行或播报时说「贾维斯，停一下」可以打断。说「结束对话」退出，或关闭控制台。免按键需要设备支持离线中文听写。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            Text("按需开启").font(.headline)
            Text("控制应用时开启「桌面控制」并按提示授权。使用云端大脑时，转写文字和上下文将发送给模型服务，开启云端视觉后可能发送目标窗口图像。")
            Text("米家需要自己的 Home Assistant 和云端大脑。请在「米家」里先测试连接，再绑定设备。")
            HStack {
                Link("使用指南",destination:URL(string:"https://github.com/shamcleren/home-jarvis#readme")!)
                Spacer()
                Button("回到控制台") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width:510).task { ready = await Mandarin.ready }
    }
}
