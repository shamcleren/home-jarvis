import Foundation
import Observation

/// Accounting is local to this installation. No prompts, audio or image data.
public struct TokenUsage: Sendable, Codable {
    public var requests = 0, images = 0, unreported = 0
    public var input = 0, output = 0, cached = 0, ms = 0
    public var dollars = 0.0
    public var total: Int { input + output }
    public var summary: String {
        String(format:"%d 次 · %d 图 · %d 入 / %d 出 · 约 $%.4f · 均 %.2f 秒",
               requests,images,input,output,dollars,Double(ms)/1000/Double(max(1,requests))) +
            (unreported == 0 ? "" : " · \(unreported) 次用量未知")
    }

    static func report(_ data:Data, model:CloudModel) -> Self? {
        typealias JSON = [String:Any]
        guard let root = try? JSONSerialization.jsonObject(with:data) as? JSON,
              let usage = root[model.isGoogle ? "usageMetadata" : "usage"] as? JSON,
              let prompt = usage[model.isGoogle ? "promptTokenCount" : "input_tokens"] as? Int,
              let total = usage[model.isGoogle ? "totalTokenCount" : "total_tokens"] as? Int,
              (0...10_000_000).contains(total), (0...total).contains(prompt) else { return nil }
        var result = Self()
        result.input = prompt
        result.output = total - prompt // includes reasoning, don't double-count thoughts
        let cached = model.isGoogle ? usage["cachedContentTokenCount"] as? Int :
            (usage["input_tokens_details"] as? JSON)?["cached_tokens"] as? Int
        result.cached = min(prompt,max(0,cached ?? 0))
        // Standard short-context list prices per million, 2026-12-31.
        let rates: (Double,Double,Double) = switch model {
        case .helium: (1.50,7.50,0.075)
        case .neon: (3,15,0.15)
        case .luna: (0.1,0.5,0.01)
        case .terra: (1,5,0.05)
        case .astra: (8,40,0.40)
        }
        result.dollars = (Double(prompt-result.cached)*rates.0 + Double(result.output)*rates.1 +
                          Double(result.cached)*rates.2) / 1_000_000
        return result
    }
}

@MainActor @Observable public final class UsageMeter {
    public static let shared = UsageMeter(defaults:.standard)
    private let defaults: UserDefaults
    private let now: () -> Date
    private var day:Date
    private var records: [String:TokenUsage]
    public private(set) var last = ""
    init(defaults:UserDefaults,now:@escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        day = Calendar.current.startOfDay(for:now())
        records = (try? JSONDecoder().decode([String:TokenUsage].self,from:defaults.data(forKey:"jarvis.totals") ?? Data())) ?? [:]
        if defaults.object(forKey:"jarvis.day") as? Date != day { records = [:] }
    }
    private func rollover() {
        let next = Calendar.current.startOfDay(for:now())
        if day != next { records = [:]; day = next; last = "" }
    }
    public func usage(_ model: CloudModel) -> TokenUsage {
        guard day == Calendar.current.startOfDay(for:now()) else { return TokenUsage() }
        return records[model.rawValue] ?? TokenUsage()
    }
    public func snapshot() -> [CloudModel:TokenUsage] {
        Dictionary(uniqueKeysWithValues:CloudModel.allCases.map { ($0,usage($0)) })
    }
    public func receipt(since before:[CloudModel:TokenUsage]) -> String? {
        var lines = [String]()
        for model in CloudModel.allCases {
            let new = usage(model)
            let old = before[model] ?? TokenUsage()
            guard new.requests > old.requests else { continue }
            let time = Double(new.ms-old.ms)/1000
            let line = String(format:"%@ · %.2f 秒 · %d 入 / %d 出 · %d 图 · 约 $%.4f",
                              model.label,time,new.input-old.input,new.output-old.output,
                              new.images-old.images,new.dollars-old.dollars)
            lines.append(line + (new.unreported > old.unreported ? "（部分未知）" : ""))
        }
        return lines.isEmpty ? nil : lines.joined(separator:"\n")
    }

    func check(_ model:CloudModel) throws {
        rollover()
        let vendor = model.isGoogle ? "Gemini" : "OpenAI"
        let limit = defaults.integer(forKey:"jarvis.limit." + vendor)
        let tokens = CloudModel.allCases.filter { $0.isGoogle == model.isGoogle }.reduce(0) { $0 + usage($1).total }
        if limit > 0 && tokens >= limit {
            throw Problem.message("\(vendor) 已达本机每日 Token 上限，请在大脑设置中调整或切换服务。")
        }
    }
    func record(_ model:CloudModel,image:Bool,elapsed:Duration,report:TokenUsage?) {
        rollover()
        var u = usage(model)
        let t = elapsed.components
        let ms = Int(t.seconds*1000 + t.attoseconds/1_000_000_000_000_000)
        u.requests += 1
        u.ms += ms
        if image { u.images += 1 }
        if let report {
            u.input += report.input
            u.output += report.output
            u.cached += report.cached
            u.dollars += report.dollars
        } else { u.unreported += 1 }
        records[model.rawValue] = u
        last = model.label + (image ? " 视觉" : " 意图") + " · \(ms) ms · " +
            (report.map { "\($0.input) 入 / \($0.output) 出" } ?? "未返回用量")
        defaults.set(day,forKey:"jarvis.day")
        defaults.set(try? JSONEncoder().encode(records),forKey:"jarvis.totals")
    }
}
