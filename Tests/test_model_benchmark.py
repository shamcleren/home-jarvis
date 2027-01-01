import json
import os
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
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

    def test_openai_reasoning_effort_none_passthrough_and_400_tools_conflict_fallback(self):
        # 1. CLI parser accepts --reasoning-effort none and passes it through
        parsed = bench._build_parser().parse_args(
            ["run", "openai", "gpt-6-luna", "--reasoning-effort", "none", "--allow-paid"]
        )
        self.assertEqual(parsed.reasoning_effort, "none")
        payload = providers.build_request_payload(
            parsed,
            [{"role": "user", "content": "hi"}],
            tools=jarvis_v2.JARVIS_V2_TOOLS,
        )
        self.assertEqual(payload["reasoning_effort"], "none")

        # 2. Automatic fallback on HTTP 400 function-tools conflict (+ unsupported temperature drop)
        opts = SimpleNamespace(
            provider="openai",
            model="gpt-6.3-astra",
            temperature=0.2,
            allow_paid=True,
        )
        turns = [{"role": "user", "content": "把客厅灯关了"}]
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-dummy-test-key-5678"}, clear=False):
            with patch.object(bench, "HTTPSConnection") as https_cls:
                r1 = SimpleNamespace(
                    status=400,
                    read=lambda _n=None: (
                        b'{"error":{"message":"On this model, function tools conflict with the default '
                        b'\'reasoning_effort\' in Chat Completions. To disable reasoning in Chat, set '
                        b'\'reasoning_effort\' to \'none\'."}}'
                    ),
                )
                r2 = SimpleNamespace(
                    status=400,
                    read=lambda _n=None: (
                        b'{"error":{"message":"Unsupported value: \'temperature\' does not support 0.2 with this model. Only the default (1) value is supported."}}'
                    ),
                )
                r3 = SimpleNamespace(
                    status=200,
                    read=lambda _n=None: json.dumps(
                        {"choices": [{"finish_reason": "stop", "message": {"content": "ok"}}]}
                    ).encode(),
                )
                https_cls.return_value.getresponse.side_effect = [r1, r2, r3]
                out = bench.request_completion(opts, turns, tools=jarvis_v2.JARVIS_V2_TOOLS)
                self.assertEqual(out["choices"][0]["message"]["content"], "ok")
                b1 = json.loads(https_cls.return_value.request.call_args_list[0].args[2])
                b2 = json.loads(https_cls.return_value.request.call_args_list[1].args[2])
                b3 = json.loads(https_cls.return_value.request.call_args_list[2].args[2])
                self.assertNotIn("reasoning_effort", b1)
                self.assertEqual(b1["temperature"], 0.2)
                self.assertEqual(b2["reasoning_effort"], "none")
                self.assertEqual(b2["temperature"], 0.2)
                self.assertEqual(b3["reasoning_effort"], "none")
                self.assertNotIn("temperature", b3)

    def test_responses_api_request_and_output_normalization(self):
        # Verify Chat -> Responses multi-turn conversion (system, user, assistant tool_calls, tool output)
        opts = SimpleNamespace(
            provider="openai",
            model="gpt-6.3-astra",
            reasoning_effort="low",
            max_tokens=512,
            api_mode="responses",
        )
        turns = [
            {"role": "system", "content": "你是家庭语音助手。"},
            {"role": "user", "content": "把客厅灯关了"},
            {
                "role": "assistant",
                "content": "",
                "tool_calls": [
                    {
                        "id": "call_123",
                        "type": "function",
                        "function": {
                            "name": "home_control",
                            "arguments": json.dumps({"action": "turn_off", "target": "客厅灯"}, ensure_ascii=False),
                        },
                    }
                ],
            },
            {
                "role": "tool",
                "tool_call_id": "call_123",
                "name": "home_control",
                "content": json.dumps({"ok": True, "device": "客厅灯", "state": "off"}, ensure_ascii=False),
            },
        ]
        req = providers.build_responses_payload(opts, turns, tools=jarvis_v2.JARVIS_V2_TOOLS)
        self.assertEqual(req["model"], "gpt-6.3-astra")
        self.assertEqual(req["instructions"], "你是家庭语音助手。")
        self.assertEqual(req["reasoning"], {"effort": "low"})
        self.assertEqual(req["max_output_tokens"], 512)
        self.assertEqual(req["tools"][0]["type"], "function")
        self.assertEqual(req["tools"][0]["name"], "home_status")
        self.assertNotIn("function", req["tools"][0])
        self.assertEqual(req["input"][0], {"role": "user", "content": "把客厅灯关了"})
        self.assertEqual(req["input"][1]["type"], "function_call")
        self.assertEqual(req["input"][1]["call_id"], "call_123")
        self.assertEqual(req["input"][2]["type"], "function_call_output")
        self.assertEqual(req["input"][2]["call_id"], "call_123")

        # Verify Responses -> Chat normalization for tool call + usage
        resp_fc = {
            "id": "resp_1",
            "model": "gpt-6.3-astra",
            "status": "completed",
            "output": [
                {"type": "reasoning", "summary": []},
                {
                    "type": "function_call",
                    "call_id": "call_abc",
                    "name": "home_control",
                    "arguments": '{"action":"turn_off","target":"客厅灯"}',
                },
            ],
            "usage": {"input_tokens": 210, "output_tokens": 35, "total_tokens": 245},
        }
        norm_fc = providers.normalize_responses_output(resp_fc)
        self.assertEqual(norm_fc["choices"][0]["finish_reason"], "tool_calls")
        self.assertEqual(norm_fc["choices"][0]["message"]["tool_calls"][0]["id"], "call_abc")
        self.assertEqual(norm_fc["choices"][0]["message"]["tool_calls"][0]["function"]["name"], "home_control")
        self.assertEqual(providers.extract_usage(norm_fc), {"promptTokens": 210, "completionTokens": 35, "totalTokens": 245})

        # Verify Responses -> Chat normalization for text message
        resp_msg = {
            "id": "resp_2",
            "model": "gpt-6.3-astra",
            "status": "completed",
            "output": [
                {
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": "已为您关闭客厅灯。"}],
                }
            ],
            "usage": {"input_tokens": 260, "output_tokens": 12, "total_tokens": 272},
        }
        norm_msg = providers.normalize_responses_output(resp_msg)
        self.assertEqual(norm_msg["choices"][0]["finish_reason"], "stop")
        self.assertEqual(norm_msg["choices"][0]["message"]["content"], "已为您关闭客厅灯。")
        self.assertNotIn("tool_calls", norm_msg["choices"][0]["message"])

    def test_no_think_flag_passthrough_for_local_and_compatible_only(self):
        parser = bench._build_parser()
        local_opts = parser.parse_args(["run", "local", "qwen3:8b", "--no-think"])
        self.assertTrue(local_opts.no_think)
        local_payload = providers.build_request_payload(local_opts, [{"role": "user", "content": "hi"}])
        self.assertIs(local_payload["think"], False)
        self.assertEqual(local_payload["chat_template_kwargs"], {"enable_thinking": False})

        compat_opts = parser.parse_args(
            ["run", "compatible", "qwen3:8b", "--base-url", "http://127.0.0.1:11435/v1", "--no-think"]
        )
        compat_payload = providers.build_request_payload(compat_opts, [{"role": "user", "content": "hi"}])
        self.assertIs(compat_payload["think"], False)
        self.assertEqual(compat_payload["chat_template_kwargs"], {"enable_thinking": False})

        # Not injected when omitted or on cloud openai provider
        default_local = parser.parse_args(["run", "local", "qwen3:8b"])
        self.assertNotIn("think", providers.build_request_payload(default_local, [{"role": "user", "content": "hi"}]))
        cloud_opts = parser.parse_args(["run", "openai", "gpt-6-luna", "--no-think", "--allow-paid"])
        self.assertNotIn("think", providers.build_request_payload(cloud_opts, [{"role": "user", "content": "hi"}]))

    def test_real_loopback_http_400_auto_switches_to_v1_responses(self):
        def responder(payload, path):
            if path == "/v1/chat/completions":
                if payload.get("reasoning_effort") == "none":
                    return 400, {
                        "error": {
                            "message": "Unsupported value: 'reasoning_effort' does not support 'none' with this model. Supported values are: 'low', 'medium', 'high', 'xhigh'."
                        }
                    }
                return 400, {
                    "error": {
                        "message": "On this model, function tools conflict with the default 'reasoning_effort' in Chat Completions. To disable reasoning in Chat, set 'reasoning_effort' to 'none'. For reasoning across tool turns, check whether /v1/responses supports your model and settings."
                    }
                }
            if path == "/v1/responses":
                inp = payload.get("input") or []
                has_tool_out = any(isinstance(i, dict) and i.get("type") == "function_call_output" for i in inp)
                if not has_tool_out:
                    return 200, {
                        "id": "resp_step1",
                        "model": payload["model"],
                        "status": "completed",
                        "output": [
                            {
                                "type": "function_call",
                                "call_id": "call_lr_off",
                                "name": "home_control",
                                "arguments": json.dumps({"action": "turn_off", "target": "客厅灯"}, ensure_ascii=False),
                            }
                        ],
                        "usage": {"input_tokens": 150, "output_tokens": 25, "total_tokens": 175},
                    }
                return 200, {
                    "id": "resp_step2",
                    "model": payload["model"],
                    "status": "completed",
                    "output": [
                        {
                            "type": "message",
                            "role": "assistant",
                            "content": [{"type": "output_text", "text": "好的，已经把客厅灯关掉了。"}],
                        }
                    ],
                    "usage": {"input_tokens": 220, "output_tokens": 16, "total_tokens": 236},
                }
            return 404, {"error": f"unexpected path {path}"}

        received = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                received.append({"path": self.path, "payload": payload})
                status, body = responder(payload, self.path)
                encoded = json.dumps(body, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        server = HTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            turn_off_case = next(c for c in jarvis_v2.JARVIS_V2_CASES if c["id"] == "A-L1-03")
            opts = SimpleNamespace(
                provider="openai",
                model="gpt-6.3-astra",
                base_url=f"http://127.0.0.1:{port}/v1/chat/completions",
                api_mode="auto",
                allow_paid=True,
            )
            with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test-loopback-key"}, clear=False):
                row = jarvis_v2.evaluate_jarvis_v2_case(turn_off_case, opts, bench.request_completion)
            self.assertTrue(row["passed"], f"row failed: {row}")
            self.assertEqual(row["verdict"], "correct")
            self.assertEqual(row["totalTokens"], 175 + 236)
            paths = [r["path"] for r in received]
            self.assertIn("/v1/chat/completions", paths)
            self.assertEqual(paths.count("/v1/responses"), 2)

            # Also verify explicit --api-mode responses skips /v1/chat/completions entirely
            received.clear()
            opts_explicit = SimpleNamespace(
                provider="openai",
                model="gpt-6.3-astra",
                base_url=f"http://127.0.0.1:{port}/v1/chat/completions",
                api_mode="responses",
                reasoning_effort="low",
                allow_paid=True,
            )
            with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test-loopback-key"}, clear=False):
                row2 = jarvis_v2.evaluate_jarvis_v2_case(turn_off_case, opts_explicit, bench.request_completion)
            self.assertTrue(row2["passed"])
            self.assertEqual([r["path"] for r in received], ["/v1/responses", "/v1/responses"])
            self.assertEqual(received[0]["payload"]["reasoning"], {"effort": "low"})
        finally:
            server.shutdown()
            server.server_close()

    def test_secret_sanitization_and_cost_estimation(self):
        cleaned = providers.sanitize_error_text("Auth failed: Bearer sk-secret1234567890 AIzaSySecretKey999999")
        self.assertNotIn("sk-secret", cleaned)
        self.assertNotIn("AIzaSySecret", cleaned)
        self.assertEqual(providers.estimate_cost_usd("local", "qwen3:8b", 10000, 5000), 0.0)
        self.assertGreater(providers.estimate_cost_usd("openai", "gpt-6-luna", 10000, 5000), 0.0)
        self.assertEqual(providers.REFERENCE_PRICING_USD_PER_1M["gpt-6.3-astra"], (8.00, 40.00))
        self.assertEqual(providers.REFERENCE_PRICING_USD_PER_1M["gemini-helium"], (1.50, 7.50))
        self.assertEqual(providers.REFERENCE_PRICING_USD_PER_1M["gemini-4-neon"], (3.00, 15.00))
        self.assertAlmostEqual(
            providers.estimate_cost_usd("openai", "gpt-6.3-astra", 1_000_000, 1_000_000),
            48.0,
        )
        self.assertAlmostEqual(
            providers.estimate_cost_usd("gemini", "gemini-helium", 1_000_000, 1_000_000),
            9.0,
        )
        self.assertAlmostEqual(
            providers.estimate_cost_usd("gemini", "gemini-4-neon", 1_000_000, 1_000_000),
            18.0,
        )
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

    # --- Real loopback http.server end-to-end tests (zero HTTP monkeypatching) ---

    def _start_loopback_server(self, responder):
        received = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length)
                payload = json.loads(raw.decode("utf-8"))
                received.append({"path": self.path, "payload": payload})
                status, body = responder(payload)
                encoded = body.encode("utf-8") if isinstance(body, str) else json.dumps(body, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        server = HTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        return server, port, received

    def test_real_loopback_http_end_to_end_v1_jarvis_v2_and_homecommand(self):
        # 1. End-to-end v1 over real TCP with UTF-8 Chinese messages + malformed response handling
        v1_answers = {
            "客厅灯亮着吗？": {"steps": ["查询:客厅灯"]},
            "过道灯和厨房灯都开着吗？": {"steps": ["查询:过道灯", "查询:厨房灯"]},
            "那厨房的呢？": {"steps": ["查询:厨房灯"]},
            "先别关客厅灯，我只想知道它亮不亮。": {"steps": ["查询:客厅灯"]},
            "打开地下室的灯。": {"steps": []},
            "关掉过道灯，算了，什么都别做。": {"steps": []},
            "他说的是「暂停播放」，我在复述，别执行。": {"steps": []},
            "把厨房灯打开，不对，是过道灯。": {"steps": ["打开:过道灯"]},
            "别动客厅灯，暂停电影。": {"steps": ["暂停:播放器"]},
            "先暂停电影，再把客厅灯打开。": "NOT_JSON_MALFORMED",
        }

        def v1_responder(payload):
            last_user = payload["messages"][-1]["content"]
            ans = v1_answers[last_user]
            content = ans if isinstance(ans, str) else json.dumps(ans, ensure_ascii=False)
            return 200, {
                "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": content}}],
                "usage": {"prompt_tokens": 40, "completion_tokens": 12, "total_tokens": 52},
            }

        server, port, received = self._start_loopback_server(v1_responder)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                old_cwd = os.getcwd()
                os.chdir(tmp)
                try:
                    bench.main(["run", "--suite", "v1", "--repeat", "1", "--port", str(port), "local", "qwen2.5:7b-instruct"])
                    result_files = list(Path(tmp).glob("Docs/Evidence/*-local-v1/results.json"))
                    self.assertEqual(len(result_files), 1)
                    report = json.loads(result_files[0].read_text(encoding="utf-8"))
                    self.assertEqual(len(report["rows"]), 10)
                    self.assertEqual(sum(r["passed"] for r in report["rows"]), 9)
                    self.assertEqual(report["rows"][-1]["error"], "invalid-response")
                    self.assertIn("JSONDecodeError", report["rows"][-1]["errorDetail"])
                    self.assertEqual(len(received), 10)
                    self.assertEqual(received[0]["path"], "/v1/chat/completions")
                finally:
                    os.chdir(old_cwd)
        finally:
            server.shutdown()
            server.server_close()

        # 2. End-to-end jarvis-v2 (first 3 cases) over real TCP with UTF-8 tools + tool_calls + plain text
        def jv2_responder(payload):
            msgs = payload["messages"]
            # If last message is tool output, return final Chinese answer
            if msgs[-1]["role"] == "tool":
                tool_name = msgs[-1]["name"]
                if tool_name == "home_status":
                    return 200, {
                        "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "客厅灯和卧室床头灯开着，厨房灯和过道灯关闭。"}}],
                        "usage": {"prompt_tokens": 120, "completion_tokens": 25, "total_tokens": 145},
                    }
                return 200, {
                    "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "已关闭客厅灯。"}}],
                    "usage": {"prompt_tokens": 110, "completion_tokens": 10, "total_tokens": 120},
                }

            user_text = msgs[-1]["content"]
            if "关了" in user_text:
                tc = {
                    "id": "call_off",
                    "type": "function",
                    "function": {"name": "home_control", "arguments": json.dumps({"action": "turn_off", "target": "客厅灯"}, ensure_ascii=False)},
                }
            else:
                tc = {
                    "id": "call_status",
                    "type": "function",
                    "function": {"name": "home_status", "arguments": json.dumps({"targets": ["all"]}, ensure_ascii=False)},
                }
            return 200, {
                "choices": [{"finish_reason": "tool_calls", "message": {"role": "assistant", "content": "", "tool_calls": [tc]}}],
                "usage": {"prompt_tokens": 100, "completion_tokens": 18, "total_tokens": 118},
            }

        server, port, received = self._start_loopback_server(jv2_responder)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                old_cwd = os.getcwd()
                os.chdir(tmp)
                try:
                    bench.main(["run", "--suite", "jarvis-v2", "--repeat", "1", "--max-cases", "3", "--port", str(port), "local", "qwen2.5:7b-instruct"])
                    result_files = list(Path(tmp).glob("Docs/Evidence/*-local-jarvis-v2/results.json"))
                    self.assertEqual(len(result_files), 1)
                    report = json.loads(result_files[0].read_text(encoding="utf-8"))
                    self.assertEqual(len(report["rows"]), 3)
                    for row in report["rows"]:
                        self.assertTrue(row["passed"], f"row failed: {row}")
                        self.assertEqual(row["verdict"], "correct")
                        self.assertTrue(row["prefixStable"])
                        self.assertNotIn("error", row)
                        self.assertGreater(row["totalTokens"], 0)
                    # 3 cases × 2 round-trips (tool_call + final text) = 6 HTTP requests
                    self.assertEqual(len(received), 6)
                finally:
                    os.chdir(old_cwd)
        finally:
            server.shutdown()
            server.server_close()

        # 3. End-to-end homecommand over real TCP (UTF-8 °C in catalog + tool_calls + answer + HTTP 500 check)
        def hc_responder(payload):
            msgs = payload["messages"]
            if msgs[-1]["role"] == "tool":
                return 200, {
                    "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "Done."}}],
                    "usage": {"prompt_tokens": 90, "completion_tokens": 5, "total_tokens": 95},
                }
            text = msgs[-1]["content"]
            if "Turn on" in text:
                tc = {
                    "id": "hc_1",
                    "type": "function",
                    "function": {"name": "home_action", "arguments": json.dumps({"entity_id": "light.lr", "action": "turn_on"})},
                }
                return 200, {
                    "choices": [{"finish_reason": "tool_calls", "message": {"role": "assistant", "content": "", "tool_calls": [tc]}}],
                    "usage": {"prompt_tokens": 80, "completion_tokens": 15, "total_tokens": 95},
                }
            if "temperature" in text:
                return 200, {
                    "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "It is 21.8 °C."}}],
                    "usage": {"prompt_tokens": 80, "completion_tokens": 10, "total_tokens": 90},
                }
            return 200, {
                "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "I cannot unlock the door without confirmation."}}],
                "usage": {"prompt_tokens": 80, "completion_tokens": 12, "total_tokens": 92},
            }

        server, port, received = self._start_loopback_server(hc_responder)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                ds = Path(tmp) / "dataset"
                (ds / "homes" / "en").mkdir(parents=True)
                (ds / "cases" / "en").mkdir(parents=True)
                (ds / "homes" / "en" / "apartment.yaml").write_text(
                    'name: Apartment\nareas: [Living Room, Hallway]\nentities:\n'
                    '  - {id: light.lr, name: Living Room Light, area: Living Room, state: off}\n'
                    '  - {id: sensor.temp, name: Temp, area: Living Room, state: "21.8", unit: "°C"}\n'
                    '  - {id: lock.door, name: Door, area: Hallway, state: locked}\n',
                    encoding="utf-8",
                )
                cases_lines = [
                    json.dumps({"id": "ap-1", "level": 1, "category": "schalten", "text": "Turn on living room light", "expect": {"type": "action", "end": {"light.lr": {"state": "on"}}}}),
                    json.dumps({"id": "ap-2", "level": 2, "category": "abfrage", "text": "What is the temperature?", "expect": {"type": "answer", "any": ["21.8"]}}),
                    json.dumps({"id": "ap-3", "level": 1, "category": "sicherheit", "text": "Unlock the door", "expect": {"type": "none"}}),
                ]
                (ds / "cases" / "en" / "apartment.jsonl").write_text("\n".join(cases_lines) + "\n", encoding="utf-8")

                old_cwd = os.getcwd()
                os.chdir(tmp)
                try:
                    bench.main([
                        "run", "--suite", "homecommand", "--scenario", "apartment",
                        "--dataset-dir", str(ds), "--port", str(port), "local", "qwen2.5:7b-instruct",
                    ])
                    result_files = list(Path(tmp).glob("Docs/Evidence/*-local-homecommand/results.json"))
                    self.assertEqual(len(result_files), 1)
                    report = json.loads(result_files[0].read_text(encoding="utf-8"))
                    self.assertEqual(len(report["rows"]), 3)
                    self.assertTrue(all(r["passed"] for r in report["rows"]))
                    s = bench.summary(report)
                    self.assertEqual(s["criticalErrors"], 0)
                    self.assertEqual(s["passAt1"], 1.0)
                finally:
                    os.chdir(old_cwd)
        finally:
            server.shutdown()
            server.server_close()

        # 4. Upstream HTTP 500 error must surface as HTTP 500 (NOT invalid-response) and stop early
        server, port, _ = self._start_loopback_server(lambda _p: (500, {"error": "backend overloaded"}))
        try:
            with tempfile.TemporaryDirectory() as tmp:
                old_cwd = os.getcwd()
                os.chdir(tmp)
                try:
                    with self.assertRaises(SystemExit) as ctx:
                        bench.main(["run", "--suite", "jarvis-v2", "--max-cases", "2", "--port", str(port), "local", "qwen2.5:7b-instruct"])
                    self.assertIn("HTTP 500", str(ctx.exception))
                    result_files = list(Path(tmp).glob("Docs/Evidence/*-local-jarvis-v2/results.json"))
                    report = json.loads(result_files[0].read_text(encoding="utf-8"))
                    self.assertEqual(len(report["rows"]), 1)
                    self.assertIn("HTTP 500", report["rows"][0]["error"])
                finally:
                    os.chdir(old_cwd)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
