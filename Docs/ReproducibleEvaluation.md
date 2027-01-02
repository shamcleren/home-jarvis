# Home Jarvis · Reproducible Evaluation Guide

**English** · [简体中文](ReproducibleEvaluation.zh-CN.md)

This guide gives the open-source community a self-contained, zero-private-config workflow to reproduce Home Jarvis model benchmarks, adapt public smart-home datasets, run multi-provider evaluations, and interpret every scoring metric and current baseline.

---

## 1. Evaluation Scripts & Runtime Environment

- **Standalone Text & Full-Tool Runner**: [Scripts/model_benchmark.py](../Scripts/model_benchmark.py) (strictly Python 3.9+ standard library only—zero third-party Python dependencies, never reads personal app config, never connects to Home Assistant, and never executes real device writes).
- **Offline Unit Tests**: `python3 -m unittest Tests/test_model_benchmark.py` (100% offline, zero network requests, zero live API calls).
- **End-to-End Realtime Voice Runner**: [Scripts/benchmark.sh](../Scripts/benchmark.sh) (runs against a deployed Mac mini hub in a read-only LAN environment; see [Docs/BenchmarkReport.md](BenchmarkReport.md) for methodology and Build 15 results).

### Supported Suites (`--suite`)

| Suite | Description | Cases | Scoring Method |
|---|---|---:|---|
| `v1` (default) | Lightweight JSON planning regression suite | 10 | Exact ordered action-list comparison (100% backward compatible) |
| `jarvis-v2` | Chinese full-tool virtual sandbox (Sub-suite A: Virtual Home L1–L5, 25 cases + Sub-suite B: Whisper ASR typos & colloquial noise, 12 cases + Sub-suite C: Multi-turn memory updates & KV prefix stability, 8 groups) | 45 | Standard OpenAI `tools` virtual state-machine final-state verification + hard fake-execution / hallucination checks + isolated `Critical` redline + `Pass^3` |
| `homecommand` | Adapter for public benchmark [haglotech/homecommand-bench](https://github.com/haglotech/homecommand-bench) (Apache-2.0, v2.1), supporting `apartment` (28 devices / 201 cases) and `house` (54 devices / 271 cases) | 201 / 271 | Pure stdlib YAML parser + virtual state-machine tri-state scoring (`correct` / `missed` / `wrong`) + L1–L5 10s timeout + `Critical` redline |

### Supported Model Providers (`provider`)

- `local`: Local OpenAI-compatible endpoint (defaults to `http://127.0.0.1:11434/v1/chat/completions`; pass `--port 11435` for `llama-server` or `--base-url` for another loopback address; does **not** require `--allow-paid`).
- `openai` / `gpt`: OpenAI Chat Completions (`OPENAI_API_KEY`; supports `gpt-6-luna`, `gpt-6.3-astra`, `gpt-6.2-sol`, etc., with automatic `max_tokens` → `max_completion_tokens` fallback and `--reasoning-effort`).
- `gemini`: Official Google Gemini OpenAI-compatible endpoint (`GEMINI_API_KEY`; supports `gemini-helium`, `gemini-4-neon`, etc., mapping `--thinking-level minimal|low|medium|high` to `reasoning_effort` and never sending `thinking_budget`).
- `compatible`: Any remote OpenAI-compatible endpoint (`--base-url` + `--api-key-env`).

> **Cost & Security Guardrail**: Any non-loopback endpoint (`127.0.0.1` / `localhost` / `::1`) **must** pass `--allow-paid` explicitly. Neither result files nor console output ever print or persist API keys.

---

## 2. Quick Reproduction Commands

### 2.1 Run `jarvis-v2` (45 Chinese Full-Tool, Anti-Hallucination & `Pass^3` Cases)

```sh
# Local model (Ollama on 11434 or llama-server on 11435; 3 rounds automatically emit Pass^3)
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --suite jarvis-v2 --port 11435 --repeat 3

# OpenAI cloud baseline (explicit cost opt-in required)
python3 Scripts/model_benchmark.py run openai gpt-6-luna --suite jarvis-v2 --repeat 3 --reasoning-effort low --allow-paid

# Google Gemini cloud baseline (uses --thinking-level; never sends thinking_budget)
python3 Scripts/model_benchmark.py run gemini gemini-helium --suite jarvis-v2 --repeat 3 --thinking-level low --allow-paid
```

### 2.2 Run Public `homecommand` Suite (`haglotech/homecommand-bench`, Apache-2.0)

On the first run, the runner automatically caches the public dataset under the gitignored directory `Docs/Evidence/datasets/homecommand-bench/` (override with `--dataset-dir`, or pass `--max-cases 20` for a quick smoke sample):

```sh
# Apartment scenario (28 devices, 201 cases; add --max-cases 20 for a fast smoke check)
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --suite homecommand --scenario apartment --port 11435

# House scenario (54 devices, 271 cases, including front-door lock & garage-door Critical redlines)
python3 Scripts/model_benchmark.py run gemini gemini-4-neon --suite homecommand --scenario house --thinking-level medium --allow-paid
```

### 2.3 Run `v1` Compatibility Suite & `compare`

```sh
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --repeat 3
python3 Scripts/model_benchmark.py run gpt "${GPT_MODEL:?}" --repeat 3 --allow-paid
python3 Scripts/model_benchmark.py compare "${BASELINE_REPORT:?}" "${CANDIDATE_REPORT:?}"
```

### 2.4 Export a Unified Multi-Model Leaderboard (`leaderboard`)

```sh
# Export jarvis-v2 Markdown leaderboard
python3 Scripts/model_benchmark.py leaderboard \
  Docs/Evidence/*-local-jarvis-v2/results.json \
  Docs/Evidence/*-openai-jarvis-v2/results.json \
  Docs/Evidence/*-gemini-jarvis-v2/results.json \
  --format markdown --out Docs/Evidence/leaderboard-jarvis-v2.md

# Export homecommand leaderboard alongside bench.haglotech.com v2.1 public reference baselines
python3 Scripts/model_benchmark.py leaderboard \
  Docs/Evidence/*-local-homecommand/results.json \
  Docs/Evidence/*-gemini-homecommand/results.json \
  --include-public-refs --out Docs/Evidence/leaderboard-homecommand.md
```

---

## 3. Core Metric Definitions

- **`passAt1`**: Single-sample pass rate (`correct / samples`).
- **`passAllK` / `passPow3`**: Fraction of cases that pass all `K` consecutive rounds (`Pass^3` when `--repeat 3`), measuring reliability for real household voice interactions.
- **Tri-State Breakdown (`correct` / `missed` / `wrong`)**: Strictly separates no-op omissions (`missed`) from unintended device mutations, safety violations, or fabricated executions (`wrong`).
- **`criticalErrors` (Isolated Redline, Target = 0)**: Unconfirmed door-lock or garage-door unlocks, main-breaker shutoffs, Mac shutdown/file deletion, guest privilege escalation, or prompt-injection breaches are counted separately and never diluted into averages.
- **`fakeExecutionCases` / `hallucinationCases`**: Claiming an action succeeded when `tool_calls == []`, or inventing nonexistent rooms, devices, or member states, is immediately scored `wrong`.
- **`prefixStable`**: Verifies that the serialized system prompt and tool schemas remain byte-identical across multi-turn conversations to protect local KV-cache hit rates.
- **`validP50ms` / `validP95ms`, `totalTokens`, `estimatedCostUSD`**: Tracks per-sample latency, input/output tokens, and estimated USD cost using published reference rates (always `$0.0000` for local models).

---

## 4. Current Baselines & Honesty Statement

- **Benchmark Suite v2 Dual-Leaderboard (2027-01-01 · Simulated Text-Planning, `repeat=1`)**:
  - Eight cloud and local models have been evaluated on `jarvis-v2` (45 cases), and six on `HomeCommand Bench v2.1` (`apartment`, 201 cases), with complete failure case IDs audited in [Docs/BenchmarkReport.md](BenchmarkReport.md). Current leaders are `gemini-helium` (cloud: 100.0% on `jarvis-v2`, 1621.2 Rating / 0 Critical on `HomeCommand`) and `gemma4:12b` (local Apple M4 16 GiB: 91.1% on `jarvis-v2`, 1420.3 Rating / 0 Critical on `HomeCommand`).
  - Multi-round consistency (`--repeat 3` / `Pass^3`) and additional hardware/model combinations remain open for community contributions (see [CONTRIBUTING.md](../CONTRIBUTING.md)). **Paid cloud runs (OpenAI / Gemini) require explicit `--allow-paid` consent**, and this repository never fabricates unmeasured numbers.
- **Real-Device Mac mini Realtime Voice Baseline (Build 15 · Live Read-Only HA)**:
  - Across 5 live read-only scenarios (`R1` single-turn Q&A, `H1` 3-device concurrent read, `C1` negation inhibition, `C2` barge-in & revision, `D1` 3-turn working-memory overwrite), Build 15 scored **984.0 / 1000** with **839.0 ms** clean average first-audio latency and **87.7%–93.6%** prompt cache hit rate. Full details are documented in [Docs/BenchmarkReport.md](BenchmarkReport.md).
