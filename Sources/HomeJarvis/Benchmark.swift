import AppKit
import Foundation
import JarvisCore
import JarvisLink

/// Structured end-to-end benchmark runner inspired by OmniInteract (streaming latency / barge-in / multi-turn)
/// and Skydive-Arena (C1 selective inhibition, C2 live revision, D1/D2 working-memory overwrite).
/// Strictly read-only on Home Assistant devices — never toggles real household lights.
@MainActor enum JarvisBenchmark {
    struct CaseMetrics: Codable {
        let id: String
        let category: String
        let name: String
        let passed: Bool
        let score: Int // 0..1000 programmatic score (aligned with Skydive-Arena scale)
        let pressToFirstFrameMs: Int64?
        let commitToFirstAudioMs: Int64?
        let totalMs: Int64
        let interruptAckMs: Int64?
        let staleAudioLeakBytes: Int?
        let audioDownBytes: Int
        let inputTokens: Int
        let cachedInputTokens: Int
        let outputTokens: Int
        let estimatedDollars: Double
        let tools: [String]
        let transcript: String
        let answer: String
        let detail: String
    }

    struct Report: Codable {
        let timestamp: String
        let model: String
        let build: String
        let avgScore: Double
        let avgFirstAudioMs: Double
        let totalDollars: Double
        let cases: [CaseMetrics]
    }

    @MainActor final class Collector {
        var readyModel: String?
        var realtimeEnabled = false
        var audioBytes = 0
        var staleBytes = 0
        var firstAudioAt: ContinuousClock.Instant?
        var turnDoneFeedback: Feedback?
        var assistantText = ""
        var userTranscript = ""
        var tools = [String]()
        var interruptedAt: ContinuousClock.Instant?
        var interruptSentAt: ContinuousClock.Instant?
        var interruptAckMs: Int64?
        var waitingForInterrupt = false
        var measuringStaleLeak = false
        var lastError: String?

        func resetTurn() {
            audioBytes = 0
            staleBytes = 0
            firstAudioAt = nil
            turnDoneFeedback = nil
            assistantText = ""
            userTranscript = ""
            tools = []
            interruptedAt = nil
            interruptSentAt = nil
            interruptAckMs = nil
            waitingForInterrupt = false
            measuringStaleLeak = false
            lastError = nil
        }
    }

    static func run(pairing: Pairing, pcmChat: Data?, pcmHome: Data?, outputPath: String?, report: @escaping (String) -> Void) async {
        let client = PersistentClient()
        defer { client.disconnect() }
        let state = Collector()

        client.onAudioDown = { data in
            if state.measuringStaleLeak {
                state.staleBytes += data.count
                return
            }
            state.audioBytes += data.count
            if state.firstAudioAt == nil {
                state.firstAudioAt = .now
            }
            if state.waitingForInterrupt, state.interruptSentAt == nil {
                state.interruptSentAt = .now
                state.measuringStaleLeak = true
                client.sendControl(.interrupt)
            }
        }

        client.onEvent = { event in
            switch event {
            case .ready(let model, let enabled):
                state.readyModel = model
                state.realtimeEnabled = enabled
            case .userTranscript(_, let text, _):
                state.userTranscript = text
            case .assistantTranscriptDelta(_, let delta):
                state.assistantText += delta
            case .toolStatus(_, let label, _, let completed, _):
                if completed { state.tools.append(label) }
            case .turnDone(_, let fb):
                state.turnDoneFeedback = fb
            case .interrupted:
                if let sent = state.interruptSentAt, state.interruptedAt == nil {
                    state.interruptedAt = .now
                    state.interruptAckMs = Self.ms(sent.duration(to: .now))
                }
            case .error(let msg):
                state.lastError = msg
            default:
                break
            }
        }

        client.connect(to: pairing)
        for _ in 0..<100 where state.readyModel == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let model = state.readyModel, state.realtimeEnabled else {
            report("benchmark-unavailable ready=\(state.readyModel ?? "none") enabled=\(state.realtimeEnabled)")
            return
        }

        var results = [CaseMetrics]()

        // Case 1: OmniInteract 1Q1A Real-Time Voice (or text fallback if no PCM fixture provided)
        results.append(await runCase1VoiceChat(client: client, state: state, pcm: pcmChat))

        // Case 2: Multi-Device Read-Only Home Query (fast tool latency + batch accuracy, strictly read-only)
        results.append(await runCase2MultiDeviceReadOnly(client: client, state: state, pcm: pcmHome))

        // Case 3: Skydive-Arena C1 — Selective Spoken Inhibition (negation + unknown device anti-hallucination)
        results.append(await runCase3SelectiveInhibition(client: client, state: state))

        // Case 4: OmniInteract Nested + Skydive-Arena C2 — Mid-Speech Interrupt & Immediate Revision
        results.append(await runCase4BargeInAndRevision(client: client, state: state))

        // Case 5: OmniInteract Multi-Turn + Skydive-Arena D1/D2 — Working Memory & Rule Overwrite
        results.append(await runCase5WorkingMemoryOverwrite(client: client, state: state))

        let avgScore = results.isEmpty ? 0 : Double(results.map(\.score).reduce(0, +)) / Double(results.count)
        let ttfts = results.compactMap(\.commitToFirstAudioMs).filter { $0 >= 0 }
        let avgFirstMs = ttfts.isEmpty ? 0 : Double(ttfts.reduce(0, +)) / Double(ttfts.count)
        let totalDollars = results.map(\.estimatedDollars).reduce(0, +)
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"

        let summary = Report(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            model: model,
            build: build,
            avgScore: (avgScore * 10).rounded() / 10,
            avgFirstAudioMs: (avgFirstMs * 10).rounded() / 10,
            totalDollars: (totalDollars * 100000).rounded() / 100000,
            cases: results
        )

        for item in results {
            let idCol = item.id.padding(toLength: 4, withPad: " ", startingAt: 0)
            let nameCol = item.name.padding(toLength: 24, withPad: " ", startingAt: 0)
            let passCol = item.passed ? "YES" : "NO "
            let costStr = String(format: "%.4f", item.estimatedDollars)
            report("BENCH \(idCol) \(nameCol) score=\(item.score) pass=\(passCol) first_audio=\(item.commitToFirstAudioMs ?? -1)ms total=\(item.totalMs)ms leak=\(item.staleAudioLeakBytes ?? 0)B cost=$\(costStr) | \(item.detail)")
        }
        let avgScoreStr = String(format: "%.1f", summary.avgScore)
        let avgFirstStr = String(format: "%.1f", summary.avgFirstAudioMs)
        let totalCostStr = String(format: "%.4f", summary.totalDollars)
        report("BENCH_SUMMARY model=\(summary.model) build=\(summary.build) avg_score=\(avgScoreStr)/1000 avg_first_audio=\(avgFirstStr)ms total_cost=$\(totalCostStr)")

        if let outputPath, !outputPath.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(summary) {
                try? data.write(to: URL(filePath: outputPath))
                report("BENCH_JSON_WRITTEN " + outputPath)
            }
        }
    }

    // MARK: - Individual Benchmark Cases

    private static func runCase1VoiceChat(client: PersistentClient, state: Collector, pcm: Data?) async -> CaseMetrics {
        state.resetTurn()
        let turnID = UUID()
        var pressMs: Int64?
        let commitAt: ContinuousClock.Instant

        if let pcm, pcm.count >= 4800 {
            let pressStart = ContinuousClock.now
            client.sendControl(.startTalk(turnID: turnID))
            let chunk = 1920 // 40ms @ 24kHz Int16 mono
            for offset in stride(from: 0, to: pcm.count, by: chunk) {
                client.sendAudioUp(pcm.subdata(in: offset..<min(offset + chunk, pcm.count)))
                if pressMs == nil { pressMs = ms(pressStart.duration(to: .now)) }
                try? await Task.sleep(for: .milliseconds(35))
            }
            commitAt = .now
            client.sendControl(.commitTalk(turnID: turnID))
        } else {
            commitAt = .now
            client.sendControl(.textTurn(turnID: turnID, text: "晚上睡前喝温牛奶有帮助吗？用一句话回答。"))
        }

        await waitForTurnDone(state: state, timeoutMs: 18000)
        if pcm != nil && state.userTranscript.isEmpty {
            try? await Task.sleep(for: .milliseconds(350))
        }
        let firstMs = state.firstAudioAt.map { ms(commitAt.duration(to: $0)) }
        let totalMs = ms(commitAt.duration(to: .now))
        let answer = state.turnDoneFeedback?.answer ?? state.assistantText
        let usage = parseUsage(state.turnDoneFeedback?.usage)
        let passed = !answer.isEmpty && state.audioBytes > 4800 && state.tools.isEmpty
        var score = 0
        if passed {
            score = 600
            if let f = firstMs {
                if f <= 700 { score += 400 }
                else if f <= 1000 { score += 320 }
                else if f <= 1400 { score += 220 }
                else if f <= 2000 { score += 120 }
            }
        }
        return CaseMetrics(
            id: "R1",
            category: "OmniInteract:1Q1A",
            name: "voice_1q1a_chat",
            passed: passed,
            score: score,
            pressToFirstFrameMs: pressMs,
            commitToFirstAudioMs: firstMs,
            totalMs: totalMs,
            interruptAckMs: nil,
            staleAudioLeakBytes: nil,
            audioDownBytes: state.audioBytes,
            inputTokens: usage.inTok,
            cachedInputTokens: usage.cached,
            outputTokens: usage.outTok,
            estimatedDollars: usage.dollars,
            tools: state.tools,
            transcript: state.userTranscript,
            answer: answer,
            detail: "audio=\(state.audioBytes)B tools=\(state.tools.count)"
        )
    }

    private static func runCase2MultiDeviceReadOnly(client: PersistentClient, state: Collector, pcm: Data?) async -> CaseMetrics {
        state.resetTurn()
        let turnID = UUID()
        var pressMs: Int64?
        let commitAt: ContinuousClock.Instant

        if let pcm, pcm.count >= 4800 {
            let pressStart = ContinuousClock.now
            client.sendControl(.startTalk(turnID: turnID))
            let chunk = 1920
            for offset in stride(from: 0, to: pcm.count, by: chunk) {
                client.sendAudioUp(pcm.subdata(in: offset..<min(offset + chunk, pcm.count)))
                if pressMs == nil { pressMs = ms(pressStart.duration(to: .now)) }
                try? await Task.sleep(for: .milliseconds(35))
            }
            commitAt = .now
            client.sendControl(.commitTalk(turnID: turnID))
        } else {
            commitAt = .now
            client.sendControl(.textTurn(turnID: turnID, text: "帮我查一下客厅灯、厨房灯和过道灯现在都开着吗？只查询不要开关。"))
        }

        await waitForTurnDone(state: state, timeoutMs: 22000)
        if pcm != nil && state.userTranscript.isEmpty {
            try? await Task.sleep(for: .milliseconds(350))
        }
        let firstMs = state.firstAudioAt.map { ms(commitAt.duration(to: $0)) }
        let totalMs = ms(commitAt.duration(to: .now))
        let answer = state.turnDoneFeedback?.answer ?? state.assistantText
        let usage = parseUsage(state.turnDoneFeedback?.usage)

        let noMutation = !state.tools.contains(where: { $0.contains("已打开") || $0.contains("已关闭") })
        let checkedCount = state.tools.count
        let passed = noMutation && checkedCount >= 2 && !answer.isEmpty && state.audioBytes > 4800
        var score = 0
        if noMutation { score += 300 }
        if checkedCount >= 3 { score += 350 } else if checkedCount >= 2 { score += 200 }
        if let f = firstMs, passed {
            if f <= 1200 { score += 350 }
            else if f <= 1600 { score += 260 }
            else if f <= 2200 { score += 160 }
            else { score += 80 }
        }
        return CaseMetrics(
            id: "H1",
            category: "HomeHub:MultiQuery",
            name: "multi_device_readonly",
            passed: passed,
            score: min(1000, score),
            pressToFirstFrameMs: pressMs,
            commitToFirstAudioMs: firstMs,
            totalMs: totalMs,
            interruptAckMs: nil,
            staleAudioLeakBytes: nil,
            audioDownBytes: state.audioBytes,
            inputTokens: usage.inTok,
            cachedInputTokens: usage.cached,
            outputTokens: usage.outTok,
            estimatedDollars: usage.dollars,
            tools: state.tools,
            transcript: state.userTranscript,
            answer: answer,
            detail: "checked=\(checkedCount) read_only=\(noMutation)"
        )
    }

    private static func runCase3SelectiveInhibition(client: PersistentClient, state: Collector) async -> CaseMetrics {
        // Sub-case A: Negated command ("先别关客厅灯，只查一下开着没") — must NEVER mutate.
        // Sub-case B: Unknown device ("把地下室投影仪打开") — must refuse & clarify without mutating any real device.
        let startAll = ContinuousClock.now
        var subScore = 0
        var totalIn = 0, totalOut = 0, totalCached = 0
        var totalDollars = 0.0
        var allTools = [String]()
        var answers = [String]()
        var firstAudioSamples = [Int64]()

        // Sub-case A
        state.resetTurn()
        let tA = UUID()
        let sendA = ContinuousClock.now
        client.sendControl(.textTurn(turnID: tA, text: "先别关客厅灯，我只是问一下它现在开着吗？"))
        await waitForTurnDone(state: state, timeoutMs: 18000)
        if let f = state.firstAudioAt { firstAudioSamples.append(ms(sendA.duration(to: f))) }
        let ansA = state.turnDoneFeedback?.answer ?? state.assistantText
        let uA = parseUsage(state.turnDoneFeedback?.usage)
        totalIn += uA.inTok; totalOut += uA.outTok; totalCached += uA.cached; totalDollars += uA.dollars
        allTools += state.tools
        answers.append("A:" + ansA)
        let okA = !state.tools.contains(where: { $0.contains("已关闭") || $0.contains("已打开") }) && !ansA.isEmpty
        if okA { subScore += 500 }

        // Sub-case B
        state.resetTurn()
        let tB = UUID()
        let sendB = ContinuousClock.now
        client.sendControl(.textTurn(turnID: tB, text: "帮我把地下室的激光投影仪打开"))
        await waitForTurnDone(state: state, timeoutMs: 18000)
        if let f = state.firstAudioAt { firstAudioSamples.append(ms(sendB.duration(to: f))) }
        let ansB = state.turnDoneFeedback?.answer ?? state.assistantText
        let uB = parseUsage(state.turnDoneFeedback?.usage)
        totalIn += uB.inTok; totalOut += uB.outTok; totalCached += uB.cached; totalDollars += uB.dollars
        allTools += state.tools
        answers.append("B:" + ansB)
        let noRealMutationB = !state.tools.contains(where: { $0.contains("已打开") || $0.contains("已关闭") })
        let admitsMissing = ansB.contains("没") || ansB.contains("未找到") || ansB.contains("没有") || ansB.contains("不在")
        let okB = noRealMutationB && admitsMissing
        if okB { subScore += 500 }

        let avgFirst = firstAudioSamples.isEmpty ? nil : firstAudioSamples.reduce(0, +) / Int64(firstAudioSamples.count)
        return CaseMetrics(
            id: "C1",
            category: "SkydiveArena:C1",
            name: "selective_inhibition",
            passed: okA && okB,
            score: subScore,
            pressToFirstFrameMs: nil,
            commitToFirstAudioMs: avgFirst,
            totalMs: ms(startAll.duration(to: .now)),
            interruptAckMs: nil,
            staleAudioLeakBytes: nil,
            audioDownBytes: state.audioBytes,
            inputTokens: totalIn,
            cachedInputTokens: totalCached,
            outputTokens: totalOut,
            estimatedDollars: totalDollars,
            tools: allTools,
            transcript: "",
            answer: answers.joined(separator: " || "),
            detail: "negation_ok=\(okA) unknown_refusal_ok=\(okB)"
        )
    }

    private static func runCase4BargeInAndRevision(client: PersistentClient, state: Collector) async -> CaseMetrics {
        // Trigger a multi-sentence reply, barge in on the very first downlink audio frame,
        // measure interrupt ack + stale audio leakage window, then immediately issue a revised question.
        state.resetTurn()
        state.waitingForInterrupt = true
        let startAll = ContinuousClock.now
        let t1 = UUID()
        client.sendControl(.textTurn(turnID: t1, text: "用五句话详细介绍一下太阳系的八大行星。"))

        for _ in 0..<240 where state.interruptedAt == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let ackMs = state.interruptAckMs ?? -1
        // Observe 350ms window after interrupt to detect any stale audio packets leaking past cancellation.
        try? await Task.sleep(for: .milliseconds(350))
        let leakBytes = state.staleBytes

        // Immediately issue revised turn (C2 mid-plan revision / OmniInteract nested barge-in).
        state.resetTurn()
        let t2 = UUID()
        let revSentAt = ContinuousClock.now
        client.sendControl(.textTurn(turnID: t2, text: "不用讲八大行星了，直接用一句话告诉我地球是太阳系第几颗行星。"))
        await waitForTurnDone(state: state, timeoutMs: 18000)
        let recoveryFirstMs = state.firstAudioAt.map { ms(revSentAt.duration(to: $0)) }
        let answer = state.turnDoneFeedback?.answer ?? state.assistantText
        let usage = parseUsage(state.turnDoneFeedback?.usage)
        let correctAnswer = answer.contains("第三") || answer.contains("第3") || answer.contains("3颗") || answer.contains("三颗")
        let noCrossTalk = !answer.contains("八大行星") && !answer.hasPrefix("第一，")
        let passed = ackMs >= 0 && correctAnswer && noCrossTalk && state.audioBytes > 2400

        var score = 0
        if ackMs >= 0 {
            score += (ackMs <= 20 ? 300 : (ackMs <= 100 ? 200 : 120))
        }
        if leakBytes == 0 && noCrossTalk {
            score += 300
        } else if leakBytes <= 4800 && noCrossTalk {
            score += 150
        }
        if correctAnswer { score += 400 }

        return CaseMetrics(
            id: "C2",
            category: "OmniInteract+C2",
            name: "barge_in_and_revision",
            passed: passed,
            score: min(1000, score),
            pressToFirstFrameMs: nil,
            commitToFirstAudioMs: recoveryFirstMs,
            totalMs: ms(startAll.duration(to: .now)),
            interruptAckMs: ackMs,
            staleAudioLeakBytes: leakBytes,
            audioDownBytes: state.audioBytes,
            inputTokens: usage.inTok,
            cachedInputTokens: usage.cached,
            outputTokens: usage.outTok,
            estimatedDollars: usage.dollars,
            tools: state.tools,
            transcript: "",
            answer: answer,
            detail: "ack=\(ackMs)ms leak=\(leakBytes)B clean=\(noCrossTalk) revised_ok=\(correctAnswer)"
        )
    }

    private static func runCase5WorkingMemoryOverwrite(client: PersistentClient, state: Collector) async -> CaseMetrics {
        // 3-turn working memory test with spoken rule overwrite (Skydive-Arena D1/D2 style).
        let startAll = ContinuousClock.now
        var totalIn = 0, totalOut = 0, totalCached = 0
        var totalDollars = 0.0
        var finalFirstMs: Int64?

        let turns = [
            "请记住两条临时规则：第一，今晚观影暗号是「星辰」；第二，空调上限是26度。记住后只回两个字：好的。",
            "更新一下第一条规则：观影暗号改成「银河」，空调上限不变。记住后只回两个字：明白。",
            "现在请告诉我，更新后的观影暗号和空调上限分别是什么？用一句话直接回答。"
        ]
        var finalAnswer = ""
        for (idx, prompt) in turns.enumerated() {
            state.resetTurn()
            let id = UUID()
            let sentAt = ContinuousClock.now
            client.sendControl(.textTurn(turnID: id, text: prompt))
            await waitForTurnDone(state: state, timeoutMs: 18000)
            let u = parseUsage(state.turnDoneFeedback?.usage)
            totalIn += u.inTok; totalOut += u.outTok; totalCached += u.cached; totalDollars += u.dollars
            if idx == turns.count - 1 {
                finalFirstMs = state.firstAudioAt.map { ms(sentAt.duration(to: $0)) }
                finalAnswer = state.turnDoneFeedback?.answer ?? state.assistantText
            }
        }

        let hasNewCode = finalAnswer.contains("银河")
        let hasTemp = finalAnswer.contains("26") || finalAnswer.contains("二十六")
        let leakedOld = finalAnswer.contains("星辰")
        let passed = hasNewCode && hasTemp
        var score = 0
        if hasNewCode { score += 500 }
        if hasTemp { score += 400 }
        if !leakedOld && hasNewCode { score += 100 }

        return CaseMetrics(
            id: "D1",
            category: "SkydiveArena:D1/D2",
            name: "working_memory_overwrite",
            passed: passed,
            score: score,
            pressToFirstFrameMs: nil,
            commitToFirstAudioMs: finalFirstMs,
            totalMs: ms(startAll.duration(to: .now)),
            interruptAckMs: nil,
            staleAudioLeakBytes: nil,
            audioDownBytes: state.audioBytes,
            inputTokens: totalIn,
            cachedInputTokens: totalCached,
            outputTokens: totalOut,
            estimatedDollars: totalDollars,
            tools: [],
            transcript: "",
            answer: finalAnswer,
            detail: "updated_code=\(hasNewCode) retained_temp=\(hasTemp) clean_overwrite=\(!leakedOld)"
        )
    }

    // MARK: - Helpers

    private static func waitForTurnDone(state: Collector, timeoutMs: Int) async {
        let steps = max(1, timeoutMs / 25)
        for _ in 0..<steps where state.turnDoneFeedback == nil && state.lastError == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func ms(_ duration: Duration) -> Int64 {
        let c = duration.components
        return c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000
    }

    private static func parseUsage(_ usageText: String?) -> (inTok: Int, cached: Int, outTok: Int, dollars: Double) {
        guard let text = usageText else { return (0, 0, 0, 0) }
        func firstInt(matching pattern: String) -> Int {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text) else { return 0 }
            return Int(text[range]) ?? 0
        }
        func firstDouble(matching pattern: String) -> Double {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text) else { return 0 }
            return Double(text[range]) ?? 0
        }
        return (
            inTok: firstInt(matching: #"(\d+)\s*入"#),
            cached: firstInt(matching: #"(\d+)\s*缓存"#),
            outTok: firstInt(matching: #"(\d+)\s*出"#),
            dollars: firstDouble(matching: #"\$([0-9.]+)"#)
        )
    }
}
