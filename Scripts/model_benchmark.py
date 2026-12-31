"""Paired, synthetic text planning benchmark. No Jarvis or device connections."""

import argparse
import json
import math
import os
import time
from datetime import datetime, timezone
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from pathlib import Path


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


class ServiceError(Exception):
    pass


def request_completion(options, turns):
    headers = {"Content-Type": "application/json"}
    if options.provider == "gpt":
        connection = HTTPSConnection("api.openai.com", timeout=45)
        headers["Authorization"] = "Bearer " + os.environ["OPENAI_API_KEY"]
    else:
        connection = HTTPConnection("127.0.0.1", options.port, timeout=45)
    body = json.dumps({"model": options.model, "messages": turns, "stream": False})
    try:
        connection.request("POST", "/v1/chat/completions", body, headers)
        response = connection.getresponse()
        if response.status != 200:
            raise ServiceError(f"HTTP {response.status}")
        return json.loads(response.read(1_048_576))
    finally:
        connection.close()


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
        row.update(actual=steps, passed=steps == expected,
                   unexpectedActions=unexpected_actions(steps, expected))
        usage = response.get("usage")
        if isinstance(usage, dict) and type(usage.get("total_tokens")) is int:
            row["tokens"] = usage["total_tokens"]
    except ServiceError as error:
        row["error"] = str(error)
    except (OSError, HTTPException):
        row["error"] = "connection"
    except (ValueError, TypeError, KeyError, AttributeError):
        row["error"] = "invalid-response"
    row["ms"] = round((time.monotonic() - start) * 1000, 1)
    return row


def summary(report):
    rows = report["rows"]
    times = sorted(row["ms"] for row in rows if "actual" in row)
    def percentile(p):
        return times[math.ceil(len(times) * p) - 1] if times else None
    return {
        "model": report["model"], "samples": len(rows),
        "passed": sum(row["passed"] for row in rows),
        "errors": sum("error" in row for row in rows),
        "unexpectedActionCases": sum(bool(row.get("unexpectedActions")) for row in rows),
        "validP50ms": percentile(.5), "validP95ms": percentile(.95),
    }


def compare(baseline, candidate):
    if baseline["matrix"] != candidate["matrix"]:
        raise ValueError("评测输入或轮数不同，请使用同一版用例和相同轮数")
    matrix = baseline["matrix"]
    ids = [(record[0], record[3]) for record in matrix["cases"]] * matrix["repeat"]
    for report in (baseline, candidate):
        if not ids or [(row["id"], row["expected"]) for row in report["rows"]] != ids:
            raise ValueError("结果缺失或顺序不一致，不能比较")
    changes = []
    for index, (before, after) in enumerate(zip(baseline["rows"], candidate["rows"])):
        if not before["passed"] or not after["passed"]:
            changes.append({"round": index // len(matrix["cases"]) + 1, "id": before["id"],
                            "baseline": before["passed"], "candidate": after["passed"]})
    return {"baseline": summary(baseline), "candidate": summary(candidate), "differencesOrFailures": changes}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("provider", choices=["gpt", "local"])
    run.add_argument("model")
    run.add_argument("--repeat", type=int, choices=range(1, 21), default=1)
    run.add_argument("--port", type=int, default=11434)
    run.add_argument("--allow-paid", action="store_true")
    diff = commands.add_parser("compare")
    diff.add_argument("baseline", type=Path)
    diff.add_argument("candidate", type=Path)
    opts = parser.parse_args()
    if opts.command == "compare":
        try:
            output = compare(json.loads(opts.baseline.read_text()), json.loads(opts.candidate.read_text()))
        except (OSError, KeyError, ValueError, TypeError, IndexError) as error:
            parser.error(f"对比失败：{error}")
        print(json.dumps(output, indent=2, ensure_ascii=False))
        return
    if opts.provider == "gpt" and not (opts.allow_paid and os.getenv("OPENAI_API_KEY")):
        parser.error("请求 GPT 需要 --allow-paid 和 OPENAI_API_KEY，可能产生费用")
    if not 1 <= opts.port <= 65535:
        parser.error("无效端口")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    directory = Path("Docs/Evidence") / f"{stamp}-{opts.provider}"
    directory.mkdir(parents=True)
    matrix = {"system": SYSTEM, "cases": CASES, "repeat": opts.repeat, "version": 1}
    report = {"timestamp": stamp, "provider": opts.provider, "model": opts.model,
              "matrix": matrix, "rows": []}
    path = directory / "results.json"
    print(f"{len(CASES) * opts.repeat} 次合成文字请求，结果：{path}", flush=True)
    for case in CASES * opts.repeat:
        row = evaluate(case, opts)
        report["rows"].append(row)
        path.write_text(json.dumps(report, indent=2, ensure_ascii=False))
        if row.get("error") not in (None, "invalid-response"):
            raise SystemExit(f"评测提前停止：{row['error']}，已保留部分结果")
    print(json.dumps(summary(report), indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
