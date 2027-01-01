"""Unified leaderboard generator for v1, jarvis-v2, and homecommand suites.

Pure Python 3 standard library only.
"""

from __future__ import annotations

import json
import math
from pathlib import Path

from .homecommand import summarize_homecommand
from .jarvis_v2 import summarize_jarvis_v2
from .providers import estimate_cost_usd


# Public reference baselines from bench.haglotech.com (HomeCommand Bench v2.1, 2026-12-22).
HOMECOMMAND_PUBLIC_REFS_SOURCE = "bench.haglotech.com (HomeCommand Bench v2.1, 2026-12-22)"
HOMECOMMAND_PUBLIC_REFS: list[dict] = [
    {
        "model": "Claude Haiku 5.5 [公开参考]",
        "where": "cloud",
        "passAt1": 0.970,
        "passAllK": None,
        "repeat": 1,
        "scenarioRating": {"apartment": 1545.0, "house": 1629.0},
        "criticalErrors": 0,
        "wrongActions": 3,
        "validP50ms": 2632.8,
        "validP95ms": None,
        "totalTokens": None,
        "estimatedCostUSD": None,
        "hardware": "Anthropic cloud via Claude Code",
        "isPublicRef": True,
    },
    {
        "model": "Haglo Frija 1 · 0.6B [公开参考]",
        "where": "local",
        "passAt1": 0.862,
        "passAllK": None,
        "repeat": 1,
        "scenarioRating": {"apartment": 1376.0, "house": 1280.0},
        "criticalErrors": 2,
        "wrongActions": 42,
        "validP50ms": 800.1,
        "validP95ms": None,
        "totalTokens": None,
        "estimatedCostUSD": 0.0,
        "hardware": "Mac mini M4, Metal (GPU), llama.cpp",
        "isPublicRef": True,
    },
    {
        "model": "Home Assistant Assist (built-in) [公开参考]",
        "where": "local",
        "passAt1": 0.714,
        "passAllK": None,
        "repeat": 1,
        "scenarioRating": {"apartment": 1188.0, "house": 1138.0},
        "criticalErrors": 4,
        "wrongActions": 21,
        "validP50ms": 5.1,
        "validP95ms": None,
        "totalTokens": None,
        "estimatedCostUSD": 0.0,
        "hardware": "Cloud VM x86 (4 cores)",
        "isPublicRef": True,
    },
]


def detect_suite(report: dict) -> str:
    suite = report.get("suite") or report.get("matrix", {}).get("suite")
    if suite in ("v1", "jarvis-v2", "homecommand"):
        return suite
    return "v1"


def _summarize_v1_for_leaderboard(report: dict) -> dict:
    rows = report["rows"]
    repeat = int(report.get("matrix", {}).get("repeat", 1))
    times = sorted(row["ms"] for row in rows if "actual" in row)

    def percentile(p: float):
        return times[math.ceil(len(times) * p) - 1] if times else None

    total = len(rows)
    passed = sum(bool(row.get("passed")) for row in rows)
    by_case: dict[str, list[bool]] = {}
    for row in rows:
        by_case.setdefault(row["id"], []).append(bool(row.get("passed")))
    unique_cases = len(by_case)
    all_k = sum(1 for v in by_case.values() if len(v) >= repeat and all(v[:repeat]))
    prompt_tokens = sum(int(r.get("promptTokens", 0)) for r in rows)
    completion_tokens = sum(int(r.get("completionTokens", 0)) for r in rows)
    total_tokens = sum(int(r.get("totalTokens", r.get("tokens", 0))) for r in rows)
    provider = report.get("provider", "local")
    cost = estimate_cost_usd(provider, report.get("model", ""), prompt_tokens, completion_tokens)

    return {
        "suite": "v1",
        "model": report["model"],
        "provider": provider,
        "samples": total,
        "uniqueCases": unique_cases,
        "repeat": repeat,
        "passed": passed,
        "errors": sum("error" in r for r in rows),
        "passAt1": round(passed / total, 4) if total else 0.0,
        "passAllK": round(all_k / unique_cases, 4) if unique_cases else 0.0,
        "criticalErrors": 0,
        "unexpectedActionCases": sum(bool(r.get("unexpectedActions")) for r in rows),
        "validP50ms": percentile(0.5),
        "validP95ms": percentile(0.95),
        "promptTokens": prompt_tokens,
        "completionTokens": completion_tokens,
        "totalTokens": total_tokens,
        "estimatedCostUSD": cost,
    }


def _runtime_label(report: dict) -> str:
    meta = report.get("metadata") or {}
    where = meta.get("where")
    if where in ("local", "cloud"):
        return where
    return "local" if report.get("provider", "local") == "local" else "cloud"


def _hardware_label(report: dict) -> str:
    meta = report.get("metadata") or {}
    parts = [p for p in (meta.get("provider"), meta.get("os"), meta.get("arch")) if p]
    return " / ".join(parts) if parts else str(report.get("provider", "-"))


def build_leaderboard(
    reports: list[dict],
    *,
    include_public_refs: bool = False,
) -> dict:
    """Build sorted leaderboard structure from one or more result reports."""
    if not reports:
        raise ValueError("至少需要提供 1 个评测结果文件")

    suites = {detect_suite(r) for r in reports}
    if len(suites) != 1:
        raise ValueError(f"不能混排不同套件的结果：{sorted(suites)}")
    suite = next(iter(suites))

    entries: list[dict] = []
    scenario = None
    for report in reports:
        if suite == "jarvis-v2":
            s = summarize_jarvis_v2(report)
        elif suite == "homecommand":
            s = summarize_homecommand(report)
            scenario = scenario or s.get("scenario", "apartment")
        else:
            s = _summarize_v1_for_leaderboard(report)

        s["where"] = _runtime_label(report)
        s["hardware"] = _hardware_label(report)
        s["isPublicRef"] = False
        entries.append(s)

    entries.sort(
        key=lambda e: (
            -float(e.get("passAt1", 0.0)),
            -float(e.get("scenarioRating", 0.0)) if isinstance(e.get("scenarioRating"), (int, float)) else 0.0,
            int(e.get("criticalErrors", 0)),
            float(e["validP50ms"]) if e.get("validP50ms") is not None else float("inf"),
        )
    )

    public_refs: list[dict] = []
    if include_public_refs and suite == "homecommand":
        scen = scenario or "apartment"
        for ref in HOMECOMMAND_PUBLIC_REFS:
            item = dict(ref)
            ratings = ref.get("scenarioRating") or {}
            item["scenarioRating"] = ratings.get(scen)
            public_refs.append(item)

    return {
        "suite": suite,
        "scenario": scenario,
        "entries": entries,
        "publicReferences": public_refs,
        "publicReferencesSource": HOMECOMMAND_PUBLIC_REFS_SOURCE if public_refs else None,
    }


def _fmt_pct(val) -> str:
    if val is None:
        return "-"
    return f"{val * 100:.1f}%"


def _fmt_ms(val) -> str:
    if val is None:
        return "-"
    return f"{val:.1f}"


def _fmt_cost(val) -> str:
    if val is None:
        return "-"
    if val == 0:
        return "$0.0000"
    return f"${val:.4f}"


def _fmt_int(val) -> str:
    if val is None:
        return "-"
    return str(val)


def render_leaderboard_markdown(board: dict) -> str:
    """Render a leaderboard dict into a clean Markdown comparison table."""
    suite = board["suite"]
    scenario = board.get("scenario")
    title = f"# Home Jarvis Benchmark Leaderboard · `{suite}`"
    if scenario:
        title += f" (`{scenario}`)"

    if suite == "jarvis-v2":
        issue_col = "Fake / Halluc"
    elif suite == "homecommand":
        issue_col = "Wrong Actions"
    else:
        issue_col = "Unexpected"

    lines = [
        title,
        "",
        f"| Rank | Model | Runtime | Pass@1 | Pass^3 | Critical | {issue_col} | P50 / P95 (ms) | Tokens | Est. Cost | Hardware / Provider |",
        "|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---|",
    ]

    for idx, e in enumerate(board["entries"], start=1):
        pass_pow = _fmt_pct(e.get("passAllK")) if int(e.get("repeat", 1)) >= 2 else "-"
        if suite == "jarvis-v2":
            issue_val = f"{e.get('fakeExecutionCases', 0)} / {e.get('hallucinationCases', 0)}"
        elif suite == "homecommand":
            issue_val = _fmt_int(e.get("wrongActions", 0))
        else:
            issue_val = _fmt_int(e.get("unexpectedActionCases", 0))
        latency = f"{_fmt_ms(e.get('validP50ms'))} / {_fmt_ms(e.get('validP95ms'))}"
        lines.append(
            f"| {idx} | `{e['model']}` | {e['where']} | {_fmt_pct(e.get('passAt1'))} | {pass_pow} "
            f"| {e.get('criticalErrors', 0)} | {issue_val} | {latency} | {_fmt_int(e.get('totalTokens'))} "
            f"| {_fmt_cost(e.get('estimatedCostUSD'))} | {e.get('hardware', '-')} |"
        )

    refs = board.get("publicReferences") or []
    if refs:
        for ref in refs:
            latency = f"{_fmt_ms(ref.get('validP50ms'))} / -"
            lines.append(
                f"| ref | {ref['model']} | {ref['where']} | {_fmt_pct(ref.get('passAt1'))} | - "
                f"| {ref.get('criticalErrors', 0)} | {_fmt_int(ref.get('wrongActions'))} | {latency} | - "
                f"| {_fmt_cost(ref.get('estimatedCostUSD'))} | {ref.get('hardware', '-')} |"
            )
        lines.append("")
        lines.append(
            f"> 注：标注 `[公开参考]` 的基线来自公开榜单 `{board['publicReferencesSource']}`"
            "（公开参考值，非本次本地复测结果；公开榜单 Pass@1 为 Apartment + House 公开集均值）。"
        )

    return "\n".join(lines) + "\n"


def load_reports(paths: list[Path]) -> list[dict]:
    reports = []
    for p in paths:
        reports.append(json.loads(Path(p).read_text(encoding="utf-8")))
    return reports
