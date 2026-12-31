import Foundation

extension ToolCall {
    public var desktopStep: Step? {
        switch action {
        case .click: .click(text)
        case .type: .type(text)
        case .enter: .enter
        default: nil
        }
    }
}

public enum DesktopRoutine {
    public static func tencent(_ title: String, play: Bool) -> [Step] {
        var steps: [Step] = [.click("顶部搜索框"), .type(title), .enter]
        if play { steps.append(.click("片名完全等于「\(title)」的原版正片播放入口（没有播放按钮时点同名电视剧海报中心，跳过续集、预告、解说及预约）")) }
        return steps
    }

    public static func needsReview(_ step: Step, in bundle: String, automatic: Bool,
                                   search: Bool = false) -> Bool {
        guard automatic else { return true }
        let app = bundle.lowercased()
        if ["terminal","iterm","password","keychain","systempreferences","scripteditor","wallet"].contains(where:app.contains) {
            return true
        }
        switch step {
        case .enter:
            // Only a search that we initiated may press Return without a review.
            return !(search && bundle == "com.tencent.tenvideo")
        case .type(let text):
            return text.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue! < 32 })
        case .click(let label):
            let normalized = label.lowercased().filter { !$0.isWhitespace }
            if ["支付","购买","付款","下单","订阅","充值","汇款","转账","删除","清空","卸载","移除","关闭账户",
                "提交","发送","发布","分享","授权","允许","同意","确认","确定","登录","退出","运行","执行",
                "send","delete","confirm","approve","allow","pay","buy","submit","publish","checkout"]
                .contains(where:normalized.contains) { return true }
            return !["搜索","查找","输入框","文本框","播放","暂停","音量","全屏","上一","下一","进度","返回",
                       "片名","电影","电视剧","选集","放大镜","菜单","标签页","search","play","pause"]
                .contains(where:normalized.contains)
        }
    }

    // Return at the first review boundary. Never reuse a frame across steps.
    @MainActor public static func drive(_ steps: [Step], in bundle: String, automatic: Bool, search: Bool,
        perform: ([Step], Bool) async throws -> Void) async throws {
        for index in steps.indices {
            try Task.checkCancellation()
            let review = needsReview(steps[index], in:bundle, automatic:automatic, search:search)
            try await perform(Array(steps[index...]),review)
            if review { return }
        }
    }
}
