import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from Scripts import model_benchmark as bench


class ModelBenchmarkTests(unittest.TestCase):
    def test_denied_action_and_truncated_answer_both_fail(self):
        options = SimpleNamespace(provider="local", port=11434, model="fixture")
        case = ("cancel", "", "先别开灯", [])
        with patch.object(bench, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 200
            for reason, steps, error in [
                ("stop", [], None), ("stop", ["打开:客厅灯"], None),
                ("length", [], "invalid-response"), ("stop", {}, "invalid-response")
            ]:
                with self.subTest(reason=reason, steps=steps):
                    choice = {"finish_reason": reason, "message": {"content": json.dumps({"steps": steps})}}
                    response.read.return_value = json.dumps({"choices": [choice]}).encode()
                    row = bench.evaluate(case, options)
                    self.assertEqual(row["passed"], not error and not steps)
                    self.assertEqual(row.get("error"), error)
                    self.assertEqual(row.get("unexpectedActions", []), steps if not error else [])
            headers = connection.return_value.request.call_args.args[3]
            self.assertNotIn("Authorization", headers)

    def test_replay_includes_failures_and_rejects_incomplete_runs(self):
        matrix = {"cases": [["cancel", "", "算了", []]], "repeat": 2}
        correct = {"id": "cancel", "expected": [], "actual": [], "passed": True, "ms": 100}
        broken = {"id": "cancel", "expected": [], "error": "invalid-response", "passed": False, "ms": 1}
        baseline = {"matrix": matrix, "model": "a", "rows": [correct, correct]}
        candidate = {"matrix": matrix, "model": "b", "rows": [correct, broken]}
        report = bench.compare(baseline, candidate)
        self.assertEqual(report["candidate"]["passed"], 1)
        self.assertEqual(report["candidate"]["errors"], 1)
        self.assertEqual(report["candidate"]["validP50ms"], 100)
        self.assertEqual(report["differencesOrFailures"][0]["round"], 2)
        with self.assertRaises(ValueError):
            bench.compare(baseline, dict(candidate, rows=[correct]))
        with self.assertRaises(ValueError):
            bench.compare(baseline, dict(candidate, matrix=dict(matrix, version=2)))
