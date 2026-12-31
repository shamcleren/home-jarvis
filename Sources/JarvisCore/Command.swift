import Foundation

public enum Command: Sendable, Equatable {
    case pause, resume, previous, next, seek(Int)
    public static let forward30 = Self.seek(30)
    public static let back10 = Self.seek(-10)

    public static func parse(_ text: String) -> Self? {
        // Match the entire utterance. Never extract a command from a negative or compound sentence.
        guard text.count <= 240, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let sentence = text.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        switch sentence {
        case "暂停", "暂停一下", "停一下", "先暂停": return .pause
        case "继续播放", "播放", "恢复播放": return .resume
        case "下一曲","下一首": return .next
        case "上一曲","上一首": return .previous
        default: break
        }
        guard sentence.hasSuffix("秒") else { return nil }
        let direction: Int
        switch sentence.prefix(2) {
        case "快进", "前进": direction = 1
        case "倒退", "后退": direction = -1
        default: return nil
        }
        let number = String(sentence.dropFirst(2).dropLast())
        guard !number.isEmpty else { return nil }
        let seconds: Int
        if number.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(number) {
            seconds = value
        } else {
            let chinese = number.replacingOccurrences(of: "两百", with: "二百")
                .replacingOccurrences(of: "两千", with: "二千")
            let normalized = chinese == "两" ? "二" : chinese
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.numberStyle = .spellOut
            guard let value = formatter.number(from: normalized),
                  formatter.string(from: value) == normalized else { return nil }
            seconds = value.intValue
        }
        guard (1...3600).contains(seconds) else { return nil }
        return .seek(direction * seconds)
    }
}
