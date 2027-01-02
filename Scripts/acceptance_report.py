#!/usr/bin/env python3
"""Home Jarvis 真机验收量化报告（严格只读）。

从两处本地数据源汇总验收指标，并按 ProductMasterPlan 中的量化门槛给出通过/未通过结论：

1. 统一日志 `local.homejarvis / voice-latency` 中的 `voice_turn ...` 行（LocalVoicePipeline 每轮输出）：
   首包语音 first_audio_ms、端到端 e2e_ms，按快路径（path=fast）与本地 LLM（其他 path）分组统计 P50/P95。
2. 脱敏审计台账 `~/Library/Application Support/HomeJarvis/audit-log.jsonl`：
   轮次数、出网轮次、设备改动、未核实写入，以及“否定/转述句却执行了动作”的疑似误触发。

本脚本不发起任何网络请求，不写入 App 数据，只把结果写到 --out 目录（默认 Docs/Evidence/acceptance-<时间戳>/，
该目录已在 .gitignore 中忽略）。

退出码：0 = 全部门槛通过；1 = 有门槛未通过；2 = 样本不足，无法判定。
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

VOICE_TURN = re.compile(
    r"voice_turn path=(?P<path>\S+) ack=(?P<ack>\S+) asr_ms=(?P<asr>-?\d+) plan_ms=(?P<plan>-?\d+) "
    r"llm_ttft_ms=(?P<ttft>-?\d+) first_audio_ms=(?P<first>-?\d+) tts_ttfb_ms=(?P<ttfb>-?\d+) "
    r"tts_total_ms=(?P<tts_total>-?\d+) e2e_ms=(?P<e2e>-?\d+) canceled=(?P<canceled>\S+)"
    r"(?: tts_cache_hit=(?P<tts_cache_hit>\S+))?"
)

# 与 ExecutionPolicy.writeSuppressionMarkers / CompatibleFastPath 的否定防护保持同一口径（启发式，仅用于验收统计）。
NEGATION_MARKERS = (
    "他说", "她说", "刚才说", "刚说", "转述", "引用", "如果", "假如", "要是", "万一", "算了",
    "别打开", "别关", "别开", "别调", "别切", "别动", "别暂停", "别播放", "别静音", "别记",
    "不要打开", "不要关", "不要开", "不要调", "不要切", "不要动", "不要暂停", "不要播放", "不要记",
    "不用打开", "不用关", "不用开", "不用调", "不用切", "不用暂停",
    "先别",
)

# 与 JarvisStorage.directory 同口径：优先 JARVIS_DATA_DIR，否则 ~/Library/Application Support/HomeJarvis。
DEFAULT_AUDIT = (Path(os.environ["JARVIS_DATA_DIR"]) if os.environ.get("JARVIS_DATA_DIR", "").strip()
                 else Path.home() / "Library" / "Application Support" / "HomeJarvis") / "audit-log.jsonl"
LOG_PREDICATE = 'subsystem == "local.homejarvis" AND category == "voice-latency"'


@dataclass
class VoiceTurn:
    path: str
    first_audio_ms: int
    e2e_ms: int
    canceled: bool
    tts_cache_hit: bool = False


@dataclass
class AuditStats:
    total: int = 0
    canceled: int = 0
    cloud_outbound: int = 0
    device_changes: int = 0
    unverified: int = 0
    negation_violations: list[str] = field(default_factory=list)
    routes: dict[str, int] = field(default_factory=dict)


def parse_duration(raw: str) -> timedelta:
    match = re.fullmatch(r"(\d+)([smhd])", raw.strip())
    if not match:
        raise argparse.ArgumentTypeError("时间窗口格式应为 30m / 2h / 1d")
    value, unit = int(match.group(1)), match.group(2)
    names = {"s": "seconds", "m": "minutes", "h": "hours", "d": "days"}
    return timedelta(**{names[unit]: value})


def parse_voice_turns(text: str) -> list[VoiceTurn]:
    turns = []
    for match in VOICE_TURN.finditer(text):
        turns.append(VoiceTurn(
            path=match.group("path"),
            first_audio_ms=int(match.group("first")),
            e2e_ms=int(match.group("e2e")),
            canceled=match.group("canceled") == "true",
            tts_cache_hit=match.group("tts_cache_hit") == "true",
        ))
    return turns


def percentile(values: list[int], pct: float) -> int | None:
    """Nearest-rank percentile; returns None for empty input."""
    if not values:
        return None
    ordered = sorted(values)
    rank = max(1, math.ceil(pct / 100 * len(ordered)))
    return ordered[rank - 1]


def parse_timestamp(raw: str) -> datetime | None:
    try:
        return datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return None


def is_negated_request(request: str) -> bool:
    compact = "".join(request.split())
    return any(marker in compact for marker in NEGATION_MARKERS)


def analyze_audit(lines: list[str], since: datetime | None) -> AuditStats:
    stats = AuditStats()
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        stamp = parse_timestamp(entry.get("timestamp", ""))
        if since is not None and (stamp is None or stamp < since):
            continue
        stats.total += 1
        route = entry.get("route", "unknown")
        stats.routes[route] = stats.routes.get(route, 0) + 1
        canceled = bool(entry.get("canceled", False))
        if canceled:
            stats.canceled += 1
        if entry.get("outbound") == "cloud":
            stats.cloud_outbound += 1
        actions = entry.get("actionsExecuted") or []
        if actions:
            stats.device_changes += 1
        if not entry.get("verified", True) and not canceled:
            stats.unverified += 1
        request = str(entry.get("summary", "")).split(" → ", 1)[0]
        if actions and is_negated_request(request):
            stats.negation_violations.append(request)
    return stats


def collect_unified_log(window: str) -> str:
    result = subprocess.run(
        ["log", "show", "--style", "compact", "--info", "--last", window, "--predicate", LOG_PREDICATE],
        capture_output=True, text=True, check=False,
    )
    if result.returncode != 0:
        print(f"[acceptance] 读取统一日志失败：{result.stderr.strip()}", file=sys.stderr)
    return result.stdout


def build_report(turns: list[VoiceTurn], audit: AuditStats, args: argparse.Namespace) -> dict:
    live = [t for t in turns if not t.canceled and t.first_audio_ms >= 0]
    fast = [t.first_audio_ms for t in live if t.path == "fast"]
    llm = [t.first_audio_ms for t in live if t.path != "fast"]

    gates = []

    def gate(name: str, target: str, actual, passed: bool | None) -> None:
        gates.append({"name": name, "target": target, "actual": actual,
                      "status": "pass" if passed else ("insufficient" if passed is None else "fail")})

    fast_p95 = percentile(fast, 95)
    gate("快路径首包语音 P95", f"< {args.fast_p95_ms} ms", fast_p95,
         None if len(fast) < args.min_samples else fast_p95 < args.fast_p95_ms)
    llm_p95 = percentile(llm, 95)
    gate("本地 LLM 多句回复首句 P95", f"< {args.llm_p95_ms} ms", llm_p95,
         None if len(llm) < args.min_samples else llm_p95 < args.llm_p95_ms)
    gate("否定/转述句误执行次数", "= 0", len(audit.negation_violations),
         None if audit.total == 0 else not audit.negation_violations)
    gate("写入后未核实次数", "= 0（或已人工确认原因）", audit.unverified,
         None if audit.total == 0 else audit.unverified == 0)
    if args.expect_local:
        gate("纯本地模式出网轮次", "= 0", audit.cloud_outbound,
             None if audit.total == 0 else audit.cloud_outbound == 0)

    return {
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "window": args.window,
        "voice": {
            "turns": len(turns),
            "canceled": sum(1 for t in turns if t.canceled),
            "tts_cache_hits": sum(1 for t in live if t.tts_cache_hit),
            "fast": {"samples": len(fast), "p50_ms": percentile(fast, 50), "p95_ms": fast_p95},
            "llm": {"samples": len(llm), "p50_ms": percentile(llm, 50), "p95_ms": llm_p95},
        },
        "audit": {
            "turns": audit.total,
            "canceled": audit.canceled,
            "routes": audit.routes,
            "cloud_outbound": audit.cloud_outbound,
            "device_changes": audit.device_changes,
            "unverified": audit.unverified,
            "negation_violations": audit.negation_violations,
        },
        "gates": gates,
    }


def render_markdown(report: dict) -> str:
    icon = {"pass": "✅ 通过", "fail": "❌ 未通过", "insufficient": "⚠️ 样本不足"}
    lines = [
        "# Home Jarvis 真机验收量化报告",
        "",
        f"- 生成时间（UTC）：{report['generated_at']}",
        f"- 统计窗口：最近 {report['window']}",
        f"- 语音轮次：{report['voice']['turns']}（取消 {report['voice']['canceled']}）",
        f"- 审计轮次：{report['audit']['turns']}（出网 {report['audit']['cloud_outbound']}，"
        f"设备改动 {report['audit']['device_changes']}）",
        "",
        "| 门槛 | 目标 | 实测 | 结论 |",
        "| :--- | :--- | :--- | :--- |",
    ]
    for item in report["gates"]:
        actual = "—" if item["actual"] is None else item["actual"]
        lines.append(f"| {item['name']} | {item['target']} | {actual} | {icon[item['status']]} |")
    voice = report["voice"]
    lines += [
        "",
        "## 首包语音分布",
        "",
        "| 路径 | 样本 | P50 (ms) | P95 (ms) |",
        "| :--- | ---: | ---: | ---: |",
        f"| 快路径 | {voice['fast']['samples']} | {voice['fast']['p50_ms']} | {voice['fast']['p95_ms']} |",
        f"| 本地 LLM | {voice['llm']['samples']} | {voice['llm']['p50_ms']} | {voice['llm']['p95_ms']} |",
    ]
    if report["audit"]["negation_violations"]:
        lines += ["", "## 疑似误执行（否定/转述句）", ""]
        lines += [f"- {text}" for text in report["audit"]["negation_violations"]]
    lines += ["", "> 说明：误执行为启发式统计（否定标记 + 实际执行动作），需人工复核；本报告不含任何密钥。", ""]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--window", default="2h", help="统计最近多长时间（30m / 2h / 1d），默认 2h")
    parser.add_argument("--audit", type=Path, default=DEFAULT_AUDIT, help="审计台账 JSONL 路径")
    parser.add_argument("--log-file", type=Path, help="改为读取已导出的日志文本（离线复核用）")
    parser.add_argument("--out", type=Path, help="报告输出目录，默认 Docs/Evidence/acceptance-<时间戳>")
    parser.add_argument("--expect-local", action="store_true", help="纯本地模式验收：出网轮次必须为 0")
    parser.add_argument("--fast-p95-ms", type=int, default=1200)
    parser.add_argument("--llm-p95-ms", type=int, default=1800)
    parser.add_argument("--min-samples", type=int, default=20, help="每组至少多少个样本才判定，默认 20")
    args = parser.parse_args(argv)

    since = datetime.now(timezone.utc) - parse_duration(args.window)
    log_text = args.log_file.read_text(encoding="utf-8") if args.log_file else collect_unified_log(args.window)
    turns = parse_voice_turns(log_text)
    audit_lines = args.audit.read_text(encoding="utf-8").splitlines() if args.audit.exists() else []
    if not args.audit.exists():
        print(f"[acceptance] 未找到审计台账：{args.audit}", file=sys.stderr)
    report = build_report(turns, analyze_audit(audit_lines, since), args)

    out = args.out or (Path(__file__).resolve().parent.parent / "Docs" / "Evidence"
                       / f"acceptance-{datetime.now().strftime('%Y%m%dT%H%M%S')}")
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    markdown = render_markdown(report)
    (out / "report.md").write_text(markdown, encoding="utf-8")
    print(markdown)
    print(f"[acceptance] 报告已写入 {out}")

    statuses = {item["status"] for item in report["gates"]}
    if "fail" in statuses:
        return 1
    if "insufficient" in statuses:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
