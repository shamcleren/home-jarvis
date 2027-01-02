import json
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from Scripts import acceptance_report as acc


def _audit(summary, actions=(), outbound="none", verified=True, canceled=False, minutes_ago=5):
    stamp = (datetime.now(timezone.utc) - timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return json.dumps({
        "id": "x", "timestamp": stamp, "memberName": "默认成员", "source": "iphone", "route": "fastPath",
        "outbound": outbound, "summary": summary, "actionsExecuted": list(actions),
        "verified": verified, "latencyMs": 100, "canceled": canceled,
    }, ensure_ascii=False)


def _turn(path, first, canceled=False, tts_cache_hit=None, level="N"):
    suffix = "" if tts_cache_hit is None else f" tts_cache_hit={'true' if tts_cache_hit else 'false'}"
    return (f"2027-01-01 10:00:00.000 {level} HomeJarvis[1:2] [local.homejarvis:voice-latency] voice_turn path={path} "
            f"ack=false asr_ms=200 plan_ms=10 llm_ttft_ms=-1 first_audio_ms={first} tts_ttfb_ms=90 "
            f"tts_total_ms=400 e2e_ms={first + 300} canceled={'true' if canceled else 'false'}{suffix}")


class AcceptanceReportTests(unittest.TestCase):
    def test_parses_voice_turn_lines_and_percentiles(self):
        text = "\n".join([
            _turn("fast", 500, tts_cache_hit=True, level="N"),
            _turn("fast", 900, tts_cache_hit=False, level="N"),
            _turn("llm", 1500, tts_cache_hit=None, level="I"),  # legacy line without tts_cache_hit
            _turn("fast", 100, True, tts_cache_hit=True, level="N"),
        ])
        turns = acc.parse_voice_turns(text)
        self.assertEqual(len(turns), 4)
        self.assertEqual([t.path for t in turns], ["fast", "fast", "llm", "fast"])
        self.assertEqual([t.tts_cache_hit for t in turns], [True, False, False, True])
        self.assertTrue(turns[3].canceled)
        self.assertEqual(acc.percentile([100, 200, 300, 400], 95), 400)
        self.assertEqual(acc.percentile([100, 200, 300, 400], 50), 200)
        self.assertIsNone(acc.percentile([], 95))

    def test_audit_counts_negation_violations_outbound_and_window(self):
        lines = [
            _audit("先别暂停 → 好的", actions=()),                          # negated, nothing executed: OK
            _audit("先别关客厅灯 → 已关闭", actions=["关闭客厅灯"]),          # negated but executed: violation
            _audit("打开客厅灯 → 已打开", actions=["打开客厅灯"]),
            _audit("今天天气 → 晴", outbound="cloud"),
            _audit("打开书房灯 → 没核实", actions=["打开书房灯"], verified=False),
            _audit("很久以前", actions=["关闭客厅灯"], minutes_ago=600),     # outside window
        ]
        stats = acc.analyze_audit(lines, datetime.now(timezone.utc) - timedelta(hours=2))
        self.assertEqual(stats.total, 5)
        self.assertEqual(stats.cloud_outbound, 1)
        self.assertEqual(stats.device_changes, 3)
        self.assertEqual(stats.unverified, 1)
        self.assertEqual(stats.negation_violations, ["先别关客厅灯"])

    def test_end_to_end_gates_and_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            log = tmp / "voice.log"
            log.write_text("\n".join(_turn("fast", 600) for _ in range(20)), encoding="utf-8")
            audit = tmp / "audit.jsonl"
            audit.write_text(_audit("打开客厅灯 → 已打开", actions=["打开客厅灯"]) + "\n", encoding="utf-8")
            out = tmp / "out"
            code = acc.main(["--log-file", str(log), "--audit", str(audit), "--out", str(out),
                             "--expect-local", "--min-samples", "20"])
            report = json.loads((out / "report.json").read_text(encoding="utf-8"))
            status = {g["name"]: g["status"] for g in report["gates"]}
            self.assertEqual(status["快路径首包语音 P95"], "pass")
            self.assertEqual(status["本地 LLM 多句回复首句 P95"], "insufficient")
            self.assertEqual(status["纯本地模式出网轮次"], "pass")
            self.assertEqual(code, 2)
            self.assertTrue((out / "report.md").exists())

            log.write_text("\n".join(_turn("fast", 1500) for _ in range(20)), encoding="utf-8")
            self.assertEqual(acc.main(["--log-file", str(log), "--audit", str(audit), "--out", str(out)]), 1)


if __name__ == "__main__":
    unittest.main()
