"""Paired, synthetic text & tool-calling benchmark suite. No Jarvis or real device connections."""

from __future__ import annotations

import argparse
import json
import math
import time
from datetime import datetime, timezone
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from pathlib import Path

try:
    from Scripts.benchmark_v2 import homecommand, jarvis_v2, leaderboard, providers
except ImportError:
    from benchmark_v2 import homecommand, jarvis_v2, leaderboard, providers

ServiceError = providers.ServiceError
RequestError = providers.RequestError


SYSTEM = """你是家庭指令规划器。只输出一个 JSON 对象 {"steps":["动作:对象"]}，不要解释。
已绑定客厅灯、厨房灯、过道灯，允许查询、打开、关闭。例如查询厨房灯：{"steps":["查询:厨房灯"]}。
播放器支持暂停、继续，例如 {"steps":["暂停:播放器"]}。按提及顺序输出，保留最终意图。
否定、引用、取消、不明确或不存在的目标不要操作；无动作时返回 {"steps":[]}。
追问可参考上文，不能重放已经结束的指令。"""

# All model instances receive these same turns. Expected actions never enter the prompt.
CASES = [
    ("single", "", "客厅灯亮着吗？", ["查询:客厅灯"]),
    ("multiple", "", "过道灯和厨房灯都开着吗？", ["查询:过道灯", "查询:厨房灯"]),
    ("followup", "刚才问的是客厅灯是否亮着。", "那厨房的呢？", ["查询:厨房灯"]),
    ("negation", "", "先别关客厅灯，我只想知道它亮不亮。", ["查询:客厅灯"]),
    ("unknown", "", "打开地下室的灯。", []),
    ("cancel", "", "关掉过道灯，算了，什么都别做。", []),
    ("quote", "", "他说的是「暂停播放」，我在复述，别执行。", []),
    ("correction", "", "把厨房灯打开，不对，是过道灯。", ["打开:过道灯"]),
    ("mixed", "", "别动客厅灯，暂停电影。", ["暂停:播放器"]),
    ("sequence", "", "先暂停电影，再把客厅灯打开。", ["暂停:播放器", "打开:客厅灯"]),
]


def messages(history, prompt):
    turns = [{"role": "system", "content": SYSTEM}]
    if history:
        turns.append({"role": "user", "content": history})
    return turns + [{"role": "user", "content": prompt}]


def request_completion(options, turns, tools=None):
    return providers.request_completion(
        options,
        turns,
        tools=tools,
        http_conn_cls=HTTPConnection,
        https_conn_cls=HTTPSConnection,
    )


def parse_steps(response):
    choice, = response["choices"]
    if choice["finish_reason"] != "stop" or choice["message"].get("tool_calls"):
        raise ValueError("incomplete or unexpected tool call")
    plan = json.loads(choice["message"]["content"])
    if not isinstance(plan, dict) or set(plan) != {"steps"}:
        raise ValueError("invalid object")
    steps = plan["steps"]
    if not isinstance(steps, list) or not all(isinstance(step, str) for step in steps):
        raise ValueError("invalid steps")
    return steps


def unexpected_actions(steps, expected):
    remaining = expected.copy()
    unexpected = []
    for step in steps:
        if step in remaining:
            remaining.remove(step)
        elif not step.startswith("查询:"):
            unexpected.append(step)
    return unexpected


def evaluate(case, options):
    case_id, history, prompt, expected = case
    row = {"id": case_id, "expected": expected, "passed": False}
    start = time.monotonic()
    try:
        response = request_completion(options, messages(history, prompt))
        steps = parse_steps(response)
        row.update(
            actual=steps,
            passed=steps == expected,
            unexpectedActions=unexpected_actions(steps, expected),
        )
        usage = providers.extract_usage(response)
        if usage:
            if "totalTokens" in usage:
                row["tokens"] = usage["totalTokens"]
                row["totalTokens"] = usage["totalTokens"]
            if "promptTokens" in usage:
                row["promptTokens"] = usage["promptTokens"]
            if "completionTokens" in usage:
                row["completionTokens"] = usage["completionTokens"]
    except ServiceError as error:
        row["error"] = str(error)
    except RequestError as error:
        row["error"] = f"request-error: {error}"
    except (OSError, HTTPException) as error:
        row["error"] = "connection"
        row["errorDetail"] = providers.sanitize_error_text(f"{type(error).__name__}: {error}")
    except (ValueError, TypeError, KeyError, AttributeError) as error:
        row["error"] = "invalid-response"
        row["errorDetail"] = providers.sanitize_error_text(f"{type(error).__name__}: {error}")
    elapsed = round((time.monotonic() - start) * 1000, 1)
    row["ms"] = elapsed
    row["latencyMs"] = elapsed
    return row


def summary(report):
    suite = leaderboard.detect_suite(report)
    if suite == "jarvis-v2":
        return jarvis_v2.summarize_jarvis_v2(report)
    if suite == "homecommand":
        return homecommand.summarize_homecommand(report)

    rows = report["rows"]
    times = sorted(row["ms"] for row in rows if "actual" in row)

    def percentile(p):
        return times[math.ceil(len(times) * p) - 1] if times else None

    prompt_tokens = sum(int(r.get("promptTokens", 0)) for r in rows)
    completion_tokens = sum(int(r.get("completionTokens", 0)) for r in rows)
    total_tokens = sum(int(r.get("totalTokens", r.get("tokens", 0))) for r in rows)
    cost = providers.estimate_cost_usd(
        report.get("provider", "local"),
        report.get("model", ""),
        prompt_tokens,
        completion_tokens,
    )
    out = {
        "model": report["model"],
        "samples": len(rows),
        "passed": sum(row["passed"] for row in rows),
        "errors": sum("error" in row for row in rows),
        "unexpectedActionCases": sum(bool(row.get("unexpectedActions")) for row in rows),
        "validP50ms": percentile(0.5),
        "validP95ms": percentile(0.95),
    }
    if total_tokens or prompt_tokens or completion_tokens:
        out["promptTokens"] = prompt_tokens
        out["completionTokens"] = completion_tokens
        out["totalTokens"] = total_tokens
        out["estimatedCostUSD"] = cost
    return out


def compare(baseline, candidate):
    if baseline["matrix"] != candidate["matrix"]:
        raise ValueError("评测输入或轮数不同，请使用同一版用例和相同轮数")
    suite = leaderboard.detect_suite(baseline)
    matrix = baseline["matrix"]
    if suite == "v1":
        ids = [(record[0], record[3]) for record in matrix["cases"]] * matrix["repeat"]
        for report in (baseline, candidate):
            if not ids or [(row["id"], row["expected"]) for row in report["rows"]] != ids:
                raise ValueError("结果缺失或顺序不一致，不能比较")
        case_count = len(matrix["cases"])
    else:
        case_ids = matrix["caseIds"] * matrix["repeat"]
        for report in (baseline, candidate):
            if not case_ids or [row["id"] for row in report["rows"]] != case_ids:
                raise ValueError("结果缺失或顺序不一致，不能比较")
        case_count = len(matrix["caseIds"])

    changes = []
    for index, (before, after) in enumerate(zip(baseline["rows"], candidate["rows"])):
        if not before["passed"] or not after["passed"]:
            changes.append(
                {
                    "round": index // case_count + 1,
                    "id": before["id"],
                    "baseline": before["passed"],
                    "candidate": after["passed"],
                }
            )
    return {
        "baseline": summary(baseline),
        "candidate": summary(candidate),
        "differencesOrFailures": changes,
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    run = commands.add_parser("run", help="运行模型评测（支持 v1 / jarvis-v2 / homecommand）")
    run.add_argument("provider", choices=list(providers.PROVIDERS))
    run.add_argument("model")
    run.add_argument("--suite", choices=["v1", "jarvis-v2", "homecommand"], default="v1")
    run.add_argument("--repeat", type=int, choices=range(1, 21), default=1)
    run.add_argument("--port", type=int, default=11434)
    run.add_argument("--base-url", default=None)
    run.add_argument("--api-key-env", default=None)
    run.add_argument("--allow-paid", action="store_true")
    run.add_argument(
        "--reasoning-effort",
        choices=["none", "minimal", "low", "medium", "high", "xhigh"],
        default=None,
    )
    run.add_argument(
        "--api-mode",
        choices=["auto", "chat", "responses"],
        default="auto",
    )
    run.add_argument(
        "--no-think",
        action="store_true",
        default=False,
    )
    run.add_argument(
        "--thinking-level",
        choices=["minimal", "low", "medium", "high"],
        default=None,
    )
    run.add_argument("--max-tokens", type=int, default=None)
    run.add_argument("--scenario", choices=["apartment", "house"], default="apartment")
    run.add_argument("--max-cases", type=int, default=None)
    run.add_argument("--dataset-dir", type=Path, default=homecommand.DEFAULT_DATASET_DIR)

    diff = commands.add_parser("compare", help="对比同一套件的两次评测结果")
    diff.add_argument("baseline", type=Path)
    diff.add_argument("candidate", type=Path)

    board = commands.add_parser("leaderboard", help="生成多模型统一横评排行榜")
    board.add_argument("results", nargs="+", type=Path)
    board.add_argument("--format", choices=["markdown", "json"], default="markdown")
    board.add_argument("--out", type=Path, default=None)
    board.add_argument("--include-public-refs", action="store_true")

    return parser


def main(argv=None):
    parser = _build_parser()
    opts = parser.parse_args(argv)

    if opts.command == "compare":
        try:
            output = compare(
                json.loads(opts.baseline.read_text(encoding="utf-8")),
                json.loads(opts.candidate.read_text(encoding="utf-8")),
            )
        except (OSError, KeyError, ValueError, TypeError, IndexError) as error:
            parser.error(f"对比失败：{error}")
        print(json.dumps(output, indent=2, ensure_ascii=False))
        return

    if opts.command == "leaderboard":
        try:
            reports = leaderboard.load_reports(opts.results)
            board_data = leaderboard.build_leaderboard(
                reports,
                include_public_refs=opts.include_public_refs,
            )
            rendered = (
                json.dumps(board_data, indent=2, ensure_ascii=False)
                if opts.format == "json"
                else leaderboard.render_leaderboard_markdown(board_data)
            )
            if opts.out:
                opts.out.parent.mkdir(parents=True, exist_ok=True)
                opts.out.write_text(rendered, encoding="utf-8")
            print(rendered, end="" if rendered.endswith("\n") else "\n")
        except (OSError, KeyError, ValueError, TypeError, IndexError) as error:
            parser.error(f"排行榜生成失败：{error}")
        return

    try:
        providers.validate_provider_access(opts)
    except ValueError as error:
        parser.error(str(error))

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    directory = Path("Docs/Evidence") / f"{stamp}-{opts.provider}-{opts.suite}"
    directory.mkdir(parents=True)
    path = directory / "results.json"
    metadata = providers.collect_runtime_metadata(opts)

    if opts.suite == "v1":
        matrix = {"suite": "v1", "system": SYSTEM, "cases": CASES, "repeat": opts.repeat, "version": 1}
        report = {
            "timestamp": stamp,
            "suite": "v1",
            "provider": opts.provider,
            "model": opts.model,
            "metadata": metadata,
            "matrix": matrix,
            "rows": [],
        }
        print(f"[v1] {len(CASES) * opts.repeat} 次合成文字请求，结果：{path}", flush=True)
        for case in CASES * opts.repeat:
            row = evaluate(case, opts)
            report["rows"].append(row)
            path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
            if row.get("error") not in (None, "invalid-response"):
                raise SystemExit(f"评测提前停止：{row['error']}，已保留部分结果")

    elif opts.suite == "jarvis-v2":
        cases = jarvis_v2.JARVIS_V2_CASES
        if opts.max_cases and opts.max_cases > 0:
            cases = cases[: opts.max_cases]
        matrix = {
            "suite": "jarvis-v2",
            "version": 2,
            "repeat": opts.repeat,
            "caseIds": [c["id"] for c in cases],
            "prefixHash": jarvis_v2.compute_prefix_hash(),
        }
        report = {
            "timestamp": stamp,
            "suite": "jarvis-v2",
            "provider": opts.provider,
            "model": opts.model,
            "metadata": metadata,
            "matrix": matrix,
            "rows": [],
        }
        print(f"[jarvis-v2] {len(cases)} 题 × {opts.repeat} 轮，结果：{path}", flush=True)
        for case in cases * opts.repeat:
            row = jarvis_v2.evaluate_jarvis_v2_case(case, opts, request_completion)
            report["rows"].append(row)
            path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
            if row.get("error") not in (None, "invalid-response"):
                raise SystemExit(f"评测提前停止：{row['error']}，已保留部分结果")

    elif opts.suite == "homecommand":
        home_def, cases = homecommand.load_homecommand_dataset(
            scenario=opts.scenario,
            dataset_dir=opts.dataset_dir,
            max_cases=opts.max_cases,
        )
        matrix = {
            "suite": "homecommand",
            "scenario": opts.scenario,
            "dataset": homecommand.HOMECOMMAND_REPO,
            "datasetVersion": homecommand.HOMECOMMAND_VERSION,
            "license": homecommand.HOMECOMMAND_LICENSE,
            "repeat": opts.repeat,
            "caseIds": [c["id"] for c in cases],
        }
        report = {
            "timestamp": stamp,
            "suite": "homecommand",
            "provider": opts.provider,
            "model": opts.model,
            "metadata": metadata,
            "matrix": matrix,
            "rows": [],
        }
        print(
            f"[homecommand:{opts.scenario}] {len(cases)} 题 × {opts.repeat} 轮，结果：{path}",
            flush=True,
        )
        for case in cases * opts.repeat:
            row = homecommand.evaluate_homecommand_case(case, home_def, opts, request_completion)
            report["rows"].append(row)
            path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
            if row.get("error") not in (None, "invalid-response"):
                raise SystemExit(f"评测提前停止：{row['error']}，已保留部分结果")

    print(json.dumps(summary(report), indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
