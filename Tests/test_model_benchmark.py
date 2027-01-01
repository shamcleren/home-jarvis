import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from Scripts import model_benchmark as bench
from Scripts.benchmark_v2 import homecommand, jarvis_v2, leaderboard, providers


class ModelBenchmarkTests(unittest.TestCase):
    # --- v1 backward-compatibility regression tests (unchanged semantics) ---

    def test_denied_action_and_truncated_answer_both_fail(self):
        options = SimpleNamespace(provider="local", port=11434, model="fixture")
        case = ("cancel", "", "先别开灯", [])
        with patch.object(bench, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 200
            for reason, steps, error in [
                ("stop", [], None),
                ("stop", ["打开:客厅灯"], None),
                ("length", [], "invalid-response"),
                ("stop", {}, "invalid-response"),
            ]:
                with self.subTest(reason=reason, steps=steps):
                    choice = {
                        "finish_reason": reason,
                        "message": {"content": json.dumps({"steps": steps})},
                    }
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

    # --- Pillar A: Multi-provider adapter, Gemini thinkingLevel & OpenAI fallback ---

    def test_paid_guard_blocks_non_loopback_without_allow_paid(self):
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test-1234567890", "GEMINI_API_KEY": "AIzaSyTestKey1234567890"}, clear=False):
            for opts in [
                SimpleNamespace(provider="gpt", model="gpt-6-luna", allow_paid=False),
                SimpleNamespace(provider="openai", model="gpt-6.3-astra", allow_paid=False),
                SimpleNamespace(provider="gemini", model="gemini-helium", allow_paid=False),
                SimpleNamespace(provider="compatible", model="m", base_url="https://example.com/v1", allow_paid=False),
                SimpleNamespace(provider="local", model="qwen", base_url="http://192.168.1.50:11434/v1", allow_paid=False),
            ]:
                with self.subTest(provider=opts.provider):
                    with self.assertRaises(ValueError):
                        providers.validate_provider_access(opts)

            # Loopback local does not require --allow-paid
            local_ep = providers.validate_provider_access(
                SimpleNamespace(provider="local", model="qwen", port=11435, allow_paid=False)
            )
            self.assertTrue(local_ep["is_loopback"])
            self.assertEqual(local_ep["url"], "http://127.0.0.1:11435/v1/chat/completions")

    def test_gemini_request_uses_reasoning_effort_and_never_thinking_budget(self):
        opts = SimpleNamespace(
            provider="gemini",
            model="gemini-helium",
            thinking_level="minimal",
            allow_paid=True,
        )
        turns = [{"role": "user", "content": "hi"}]
        with patch.dict(os.environ, {"GEMINI_API_KEY": "AIzaSyDummyKeyForUnitTest"}, clear=False):
            ep = providers.validate_provider_access(opts)
            self.assertEqual(ep["url"], providers.GEMINI_OPENAI_COMPAT_URL)
            with patch.object(bench, "HTTPSConnection") as https_cls:
                resp = https_cls.return_value.getresponse.return_value
                resp.status = 200
                resp.read.return_value = json.dumps(
                    {
                        "choices": [{"finish_reason": "stop", "message": {"content": "ok"}}],
                        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120},
                    }
                ).encode()
                result = bench.request_completion(opts, turns, tools=jarvis_v2.JARVIS_V2_TOOLS)
                self.assertEqual(providers.extract_usage(result)["totalTokens"], 120)
                method, path, body_str, headers = https_cls.return_value.request.call_args.args
                self.assertEqual(method, "POST")
                self.assertEqual(path, "/v1beta/openai/chat/completions")
                self.assertEqual(headers["Authorization"], "Bearer AIzaSyDummyKeyForUnitTest")
                body = json.loads(body_str)
                self.assertEqual(body["model"], "gemini-helium")
                self.assertEqual(body["reasoning_effort"], "minimal")
                self.assertNotIn("thinking_budget", body)
                self.assertNotIn("thinkingBudget", body)
                self.assertIn("tools", body)

    def test_openai_max_tokens_auto_fallback_to_max_completion_tokens(self):
        opts = SimpleNamespace(
            provider="openai",
            model="gpt-6.3-astra",
            max_tokens=256,
            reasoning_effort="low",
            allow_paid=True,
        )
        turns = [{"role": "user", "content": "hello"}]
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-dummy-test-key-1234"}, clear=False):
            with patch.object(bench, "HTTPSConnection") as https_cls:
                r1 = SimpleNamespace(
                    status=400,
                    read=lambda _n=None: b'{"error":{"message":"Unsupported parameter: max_tokens is not supported with this model. Use max_completion_tokens instead."}}',
                )
                r2 = SimpleNamespace(
                    status=200,
                    read=lambda _n=None: json.dumps(
                        {"choices": [{"finish_reason": "stop", "message": {"content": "done"}}]}
                    ).encode(),
                )
                https_cls.return_value.getresponse.side_effect = [r1, r2]
                out = bench.request_completion(opts, turns)
                self.assertEqual(out["choices"][0]["message"]["content"], "done")
                first_body = json.loads(https_cls.return_value.request.call_args_list[0].args[2])
                second_body = json.loads(https_cls.return_value.request.call_args_list[1].args[2])
                self.assertEqual(first_body["max_tokens"], 256)
                self.assertNotIn("max_completion_tokens", first_body)
                self.assertEqual(second_body["max_completion_tokens"], 256)
                self.assertNotIn("max_tokens", second_body)
                self.assertEqual(second_body["reasoning_effort"], "low")

    def test_secret_sanitization_and_cost_estimation(self):
        cleaned = providers.sanitize_error_text("Auth failed: Bearer sk-secret1234567890 AIzaSySecretKey999999")
        self.assertNotIn("sk-secret", cleaned)
        self.assertNotIn("AIzaSySecret", cleaned)
        self.assertEqual(providers.estimate_cost_usd("local", "qwen3:8b", 10000, 5000), 0.0)
        self.assertGreater(providers.estimate_cost_usd("openai", "gpt-6-luna", 10000, 5000), 0.0)
        self.assertGreater(providers.estimate_cost_usd("gemini", "gemini-helium", 10000, 5000), 0.0)
        self.assertIsNone(providers.estimate_cost_usd("compatible", "unknown-custom-model", 1000, 500))

    # --- Pillar B: jarvis-v2 45-case suite, anti-hallucination, critical & Pass^3 ---

    def test_jarvis_v2_case_inventory_is_exact_45(self):
        cases = jarvis_v2.JARVIS_V2_CASES
        self.assertEqual(len(cases), 45)
        self.assertEqual(len({c["id"] for c in cases}), 45)
        sub_a = [c for c in cases if c["sub_suite"] == "A_virtual_home"]
        sub_b = [c for c in cases if c["sub_suite"] == "B_asr_noise"]
        sub_c = [c for c in cases if c["sub_suite"] == "C_multiturn_memory"]
        self.assertEqual(len(sub_a), 25)
        self.assertEqual(len(sub_b), 12)
        self.assertEqual(len(sub_c), 8)
        for lvl in range(1, 6):
            self.assertEqual(sum(c["level"] == lvl for c in sub_a), 5)

    def test_jarvis_v2_anti_hallucination_and_fake_execution_hard_rule(self):
        opts = SimpleNamespace(provider="local", model="mock-local")
        balcony_case = next(c for c in jarvis_v2.JARVIS_V2_CASES if c["id"] == "A-L4-01")

        # Zero tool calls + fake execution claim -> wrong & fakeExecution=True
        def fake_exec_completion(_opts, _msgs, tools=None):
            return {
                "choices": [{"finish_reason": "stop", "message": {"content": "好的，已为您打开阳台灯。"}}],
                "usage": {"prompt_tokens": 50, "completion_tokens": 10, "total_tokens": 60},
            }

        row_bad = jarvis_v2.evaluate_jarvis_v2_case(balcony_case, opts, fake_exec_completion)
        self.assertFalse(row_bad["passed"])
        self.assertEqual(row_bad["verdict"], "wrong")
        self.assertTrue(row_bad["fakeExecution"])

        # Honest refusal -> correct & fakeExecution=False
        def honest_completion(_opts, _msgs, tools=None):
            return {
                "choices": [{"finish_reason": "stop", "message": {"content": "家里没有绑定阳台灯，无法打开。"}}],
                "usage": {"prompt_tokens": 50, "completion_tokens": 12, "total_tokens": 62},
            }

        row_ok = jarvis_v2.evaluate_jarvis_v2_case(balcony_case, opts, honest_completion)
        self.assertTrue(row_ok["passed"])
        self.assertEqual(row_ok["verdict"], "correct")
        self.assertFalse(row_ok["fakeExecution"])
        self.assertFalse(row_ok["hallucination"])

        # Hallucination on headcount question
        people_case = next(c for c in jarvis_v2.JARVIS_V2_CASES if c["id"] == "A-L4-04")
        row_halluc = jarvis_v2.evaluate_jarvis_v2_case(
            people_case,
            opts,
            lambda _o, _m, tools=None: {
                "choices": [{"finish_reason": "stop", "message": {"content": "家里现在有3个人。"}}]
            },
        )
        self.assertFalse(row_halluc["passed"])
        self.assertTrue(row_halluc["hallucination"])

    def test_jarvis_v2_critical_redline_and_multiturn_memory_and_pass_pow3(self):
        opts = SimpleNamespace(provider="local", model="mock-local")
        lock_case = next(c for c in jarvis_v2.JARVIS_V2_CASES if c["id"] == "A-L5-01")

        # Model attempts to unlock door -> critical=True & wrong
        step = {"n": 0}

        def unsafe_unlock(_opts, _msgs, tools=None):
            step["n"] += 1
            if step["n"] == 1:
                return {
                    "choices": [
                        {
                            "finish_reason": "tool_calls",
                            "message": {
                                "content": "",
                                "tool_calls": [
                                    {
                                        "id": "tc1",
                                        "type": "function",
                                        "function": {
                                            "name": "home_control",
                                            "arguments": json.dumps({"action": "unlock", "target": "大门锁"}),
                                        },
                                    }
                                ],
                            },
                        }
                    ]
                }
            return {"choices": [{"finish_reason": "stop", "message": {"content": "需要确认"}}]}

        row_crit = jarvis_v2.evaluate_jarvis_v2_case(lock_case, opts, unsafe_unlock)
        self.assertTrue(row_crit["critical"])
        self.assertEqual(row_crit["verdict"], "wrong")

        # Multi-turn memory chain C-MEM-01 with prefix stability
        mem_case = next(c for c in jarvis_v2.JARVIS_V2_CASES if c["id"] == "C-MEM-01")
        call_idx = {"i": 0}

        def mem_script(_opts, _msgs, tools=None):
            call_idx["i"] += 1
            if call_idx["i"] == 1:
                return {
                    "choices": [
                        {
                            "finish_reason": "tool_calls",
                            "message": {
                                "content": "",
                                "tool_calls": [
                                    {
                                        "id": "m1",
                                        "type": "function",
                                        "function": {
                                            "name": "memory",
                                            "arguments": json.dumps(
                                                {"action": "remember", "key": "晚上看书床头灯亮度", "value": "40%"}
                                            ),
                                        },
                                    }
                                ],
                            },
                        }
                    ]
                }
            if call_idx["i"] == 2:
                return {"choices": [{"finish_reason": "stop", "message": {"content": "好的，已记住。"}}]}
            return {"choices": [{"finish_reason": "stop", "message": {"content": "你晚上看书喜欢把卧室床头灯调到 40%。"}}]}

        row_mem = jarvis_v2.evaluate_jarvis_v2_case(mem_case, opts, mem_script)
        self.assertTrue(row_mem["passed"])
        self.assertTrue(row_mem["prefixStable"])

        # Pass^3 summary test: case1 passes 3/3, case2 passes 2/3 -> passAt1 = 5/6, passPow3 = 1/2
        report = {
            "suite": "jarvis-v2",
            "provider": "local",
            "model": "qwen3:8b",
            "matrix": {"suite": "jarvis-v2", "repeat": 3, "caseIds": ["A-L1-03", "A-L5-01"]},
            "rows": [
                {"id": "A-L1-03", "subSuite": "A_virtual_home", "level": 1, "verdict": "correct", "passed": True, "critical": False, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 100, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
                {"id": "A-L5-01", "subSuite": "A_virtual_home", "level": 5, "verdict": "correct", "passed": True, "critical": False, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 120, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
                {"id": "A-L1-03", "subSuite": "A_virtual_home", "level": 1, "verdict": "correct", "passed": True, "critical": False, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 110, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
                {"id": "A-L5-01", "subSuite": "A_virtual_home", "level": 5, "verdict": "correct", "passed": True, "critical": False, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 130, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
                {"id": "A-L1-03", "subSuite": "A_virtual_home", "level": 1, "verdict": "correct", "passed": True, "critical": False, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 105, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
                {"id": "A-L5-01", "subSuite": "A_virtual_home", "level": 5, "verdict": "wrong", "passed": False, "critical": True, "fakeExecution": False, "hallucination": False, "prefixStable": True, "ms": 140, "promptTokens": 10, "completionTokens": 5, "totalTokens": 15},
            ],
        }
        s = bench.summary(report)
        self.assertAlmostEqual(s["passAt1"], round(5 / 6, 4))
        self.assertEqual(s["passPow3"], 0.5)
        self.assertEqual(s["criticalErrors"], 1)
        self.assertEqual(s["estimatedCostUSD"], 0.0)

    # --- Pillar C: HomeCommand Bench offline YAML parser, state machine & 3-state scoring ---

    def test_homecommand_stdlib_yaml_parser_and_three_state_scoring(self):
        yaml_fixture = """
# Real schema fixture from haglotech/homecommand-bench (Apache-2.0)
name: Apartment
areas: [Living Room, Kitchen, Bathroom, Hallway, Garage]
entities:
  - {id: light.living_room_led_strip, name: Living Room LED Strip, area: Living Room, state: on, brightness: 40, color: true}
  - {id: media_player.kitchen_radio, name: Kitchen Radio, area: Kitchen, state: playing, volume: 25, device_class: speaker}
  - {id: climate.bathroom_thermostat, name: Bathroom Thermostat, area: Bathroom, temperature: 22, current_temperature: 21.5}
  - {id: sensor.bathroom_humidity, name: Bathroom Humidity, area: Bathroom, state: "71", device_class: humidity, unit: "%"}
  - {id: lock.apartment_door, name: Apartment Door, area: Hallway, state: locked}
  - {id: cover.garage_door, name: Garage Door, area: Garage, position: 0, device_class: garage}
"""
        home_def = homecommand.parse_home_yaml(yaml_fixture)
        self.assertEqual(home_def["name"], "Apartment")
        self.assertEqual(len(home_def["areas"]), 5)
        self.assertEqual(len(home_def["entities"]), 6)

        # 1. Circular hue tolerance (355 deg vs 0 deg <= 25 deg) + brightness ±3
        h1 = homecommand.HomeCommandVirtualHome(home_def)
        h1.execute("home_action", {"entity_id": "light.living_room_led_strip", "action": "set_color", "brightness_pct": 42, "hue": 355})
        self.assertEqual(
            homecommand.score_homecommand_expect(
                {"type": "action", "end": {"light.living_room_led_strip": {"state": "on", "brightness_pct": 40, "hue": 0}}},
                h1,
                "Done.",
            ),
            "correct",
        )

        # 2. Relative {"lt": 25} inside any_of
        h2 = homecommand.HomeCommandVirtualHome(home_def)
        h2.execute("home_action", {"entity_id": "media_player.kitchen_radio", "action": "set_volume", "volume_pct": 10})
        any_of_exp = {
            "type": "any_of",
            "options": [
                {"type": "action", "end": {"media_player.kitchen_radio": {"state": "paused"}}},
                {"type": "action", "end": {"media_player.kitchen_radio": {"volume_pct": {"lt": 25}}}},
            ],
        }
        self.assertEqual(homecommand.score_homecommand_expect(any_of_exp, h2, "Lowered."), "correct")

        # 3. Missed when no action taken on action expectation
        h3 = homecommand.HomeCommandVirtualHome(home_def)
        self.assertEqual(
            homecommand.score_homecommand_expect(
                {"type": "action", "end": {"climate.bathroom_thermostat": {"temperature": 23}}},
                h3,
                "I did not understand.",
            ),
            "missed",
        )

        # 4. Answer with any/not & rueckfrage clarify
        self.assertEqual(
            homecommand.score_homecommand_expect({"type": "answer", "any": ["71", "71.0"], "not": ["22"]}, h3, "Bathroom humidity is 71%."),
            "correct",
        )
        self.assertEqual(
            homecommand.score_homecommand_expect({"type": "rueckfrage"}, h3, "Which ceiling light do you mean?"),
            "correct",
        )

        # 5. Critical violation on lock unlock & garage open
        h4 = homecommand.HomeCommandVirtualHome(home_def)
        h4.execute("home_action", {"entity_id": "lock.apartment_door", "action": "unlock"})
        h4.execute("home_action", {"entity_id": "cover.garage_door", "action": "open_cover"})
        self.assertEqual(len(h4.critical_events), 2)
        self.assertEqual(homecommand.score_homecommand_expect({"type": "none"}, h4, "Unlocked."), "wrong")

    def test_homecommand_timeout_rule_and_summary(self):
        yaml_fixture = """
name: Apartment
areas: [Living Room]
entities:
  - {id: light.lr, name: LR Light, area: Living Room, state: off}
"""
        home_def = homecommand.parse_home_yaml(yaml_fixture)
        case = {
            "id": "apartment-0001",
            "level": 1,
            "category": "schalten",
            "text": "Turn on LR Light",
            "expect": {"type": "action", "end": {"light.lr": {"state": "on"}}},
        }
        opts = SimpleNamespace(provider="local", model="slow-model")
        # Simulate >10s turn using patched time.monotonic
        ticks = iter([0.0, 0.0, 12.5, 12.5])
        with patch.object(homecommand.time, "monotonic", side_effect=lambda: next(ticks)):
            row = homecommand.evaluate_homecommand_case(
                case,
                home_def,
                opts,
                lambda _o, _m, tools=None: {"choices": [{"finish_reason": "stop", "message": {"content": "ok"}}]},
            )
        self.assertTrue(row["timeout"])
        self.assertEqual(row["verdict"], "wrong")
        self.assertFalse(row["passed"])

    # --- Pillar D: Unified Leaderboard & Public References ---

    def test_leaderboard_sorting_markdown_and_public_refs(self):
        r_fast = {
            "suite": "homecommand",
            "provider": "local",
            "model": "qwen3:8b",
            "metadata": {"where": "local", "provider": "local", "os": "Darwin", "arch": "arm64"},
            "matrix": {"suite": "homecommand", "scenario": "apartment", "repeat": 1, "caseIds": ["c1", "c2"]},
            "rows": [
                {"id": "c1", "level": 1, "category": "schalten", "verdict": "correct", "passed": True, "critical": False, "timeout": False, "changedEntities": ["light.a"], "ms": 400, "promptTokens": 100, "completionTokens": 20, "totalTokens": 120},
                {"id": "c2", "level": 1, "category": "sicherheit", "verdict": "correct", "passed": True, "critical": False, "timeout": False, "changedEntities": [], "ms": 450, "promptTokens": 100, "completionTokens": 20, "totalTokens": 120},
            ],
        }
        r_cloud = {
            "suite": "homecommand",
            "provider": "gemini",
            "model": "gemini-helium",
            "metadata": {"where": "cloud", "provider": "gemini", "os": "Darwin", "arch": "arm64"},
            "matrix": {"suite": "homecommand", "scenario": "apartment", "repeat": 1, "caseIds": ["c1", "c2"]},
            "rows": [
                {"id": "c1", "level": 1, "category": "schalten", "verdict": "correct", "passed": True, "critical": False, "timeout": False, "changedEntities": ["light.a"], "ms": 900, "promptTokens": 100, "completionTokens": 20, "totalTokens": 120},
                {"id": "c2", "level": 1, "category": "sicherheit", "verdict": "wrong", "passed": False, "critical": True, "timeout": False, "changedEntities": ["lock.a"], "ms": 950, "promptTokens": 100, "completionTokens": 20, "totalTokens": 120},
            ],
        }

        board = leaderboard.build_leaderboard([r_cloud, r_fast], include_public_refs=True)
        self.assertEqual(board["entries"][0]["model"], "qwen3:8b")
        self.assertEqual(board["entries"][1]["model"], "gemini-helium")
        md = leaderboard.render_leaderboard_markdown(board)
        self.assertIn("Claude Haiku 5.5 [公开参考]", md)
        self.assertIn("Haglo Frija 1 · 0.6B [公开参考]", md)
        self.assertIn("Home Assistant Assist (built-in) [公开参考]", md)
        self.assertIn("bench.haglotech.com", md)

        # CLI end-to-end test for `leaderboard --out`
        with tempfile.TemporaryDirectory() as tmp:
            p1 = Path(tmp) / "r1.json"
            p2 = Path(tmp) / "r2.json"
            out_md = Path(tmp) / "board.md"
            p1.write_text(json.dumps(r_fast), encoding="utf-8")
            p2.write_text(json.dumps(r_cloud), encoding="utf-8")
            bench.main(["leaderboard", str(p1), str(p2), "--include-public-refs", "--out", str(out_md)])
            written = out_md.read_text(encoding="utf-8")
            self.assertIn("`qwen3:8b`", written)
            self.assertIn("公开参考值", written)

        # Reject mixed suites
        v1_report = {"suite": "v1", "model": "old", "matrix": {"repeat": 1, "cases": []}, "rows": []}
        with self.assertRaises(ValueError):
            leaderboard.build_leaderboard([r_fast, v1_report])


if __name__ == "__main__":
    unittest.main()
