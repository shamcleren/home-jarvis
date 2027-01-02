# Contributing to Home Jarvis

Thank you for your interest in contributing to **Home Jarvis**! We welcome bug reports, documentation improvements, reproducible local/cloud model benchmark runs, and pull requests.

---

## Core Engineering Principles

1. **Pure Native Swift 6, Zero Third-Party Swift Dependencies**
   - `Package.swift` (`swift-tools-version: 6.2`) uses only Apple platform frameworks (`Foundation`, `Network`, `AVFoundation`, `Security`, `ImageIO`, `SwiftUI`, etc.) across `JarvisLink`, `JarvisCore`, `HomeJarvis`, and the iPhone companion app.
   - Do not introduce external Swift packages or third-party Python dependencies (`Scripts/model_benchmark.py` and `Scripts/acceptance_report.py` strictly use the Python 3.9+ standard library).
2. **Local-First & Model-Neutral**
   - Household data stays local by default (`DataPolicy.local`). Any feature that uses network or cloud APIs must work cleanly in Local mode (or degrade honestly without silent cloud fallback).
   - Integrate models by standard protocol (OpenAI-compatible Chat Completions, Ollama, Realtime, MCP) rather than hardcoding vendor lock-in.
3. **Safety-First Guardrails**
   - Never bypass `DataPolicy` egress checks or `ExecutionPolicy` approval gates.
   - Privileged actions (smart-home writes via `HomeResolvedStep`, on-demand camera captures via `CameraResolvedLook`, speaker announcements via `SpeakerResolvedAnnouncement`) must remain gated behind compile-time tokens and `ExecutionPolicy` role/confirmation rules.
4. **Strict Verification Honesty**
   - Always distinguish between **unit / offline tests**, **simulated text-planning benchmarks**, and **real-device hardware verification** (Mac mini + iPhone + live Home Assistant).
   - Never claim real-device verification for changes that were only tested in simulation or unit tests, and never omit failing cases or known limits.

---

## Development & Verification Workflow

### Prerequisites

- **macOS 26+** with **full Xcode** installed (Command Line Tools alone cannot build or test `Package.swift`).
- **Python 3.9+** for benchmark and acceptance report tests.
- Optional: `ffmpeg` (or macOS `afconvert` + `Tingting` system voice) for local voice fixture tests.

### Standard Verification Commands

Always run repository scripts rather than ad-hoc invocations—they set `DEVELOPER_DIR` automatically and isolate test storage (`JARVIS_DATA_DIR`) so your real `~/Library/Application Support/HomeJarvis` household data is never touched:

```sh
# 1. Read-only environment check
Scripts/doctor.sh

# 2. Full Swift automated regression suite
Scripts/check.sh

# 3. Python unit tests (100% offline, zero API calls)
python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py

# 4. Shell script syntax verification
for f in Scripts/*.sh; do bash -n "$f"; done

# 5. Optional: iPhone companion build check (when Phone/ or JarvisLink changed)
Scripts/phone.sh
```

To run standalone model benchmarks locally against Ollama (`11434`) or `llama-server` (`11435`):

```sh
python3 Scripts/model_benchmark.py run local gemma4:12b --suite jarvis-v2 --reasoning-effort none
python3 Scripts/model_benchmark.py run local gemma4:12b --suite homecommand --scenario apartment --reasoning-effort none
```

See [Docs/ReproducibleEvaluation.md](Docs/ReproducibleEvaluation.md) for full CLI options, paid cloud `--allow-paid` safeguards, and leaderboard generation.

---

## Submitting Model Benchmark Contributions

Community benchmark runs on additional Apple Silicon hardware, unified-memory tiers, or local/cloud models are especially valuable! Use the **Model Benchmark Report** issue template (or include a Markdown summary in a PR) and provide **all** of the following:

- **Model ID & Quantization**: Exact model tag, parameter count, quantization format (e.g., `nvfp4`, `Q4_K_M`, `Q8_0`), and disk size.
- **Runtime & Options**: Inference server and version (e.g., Ollama / `llama-server`), plus `--reasoning-effort` or `--thinking-level` flags.
- **Hardware & OS**: Apple Silicon chip (or GPU), unified memory / VRAM, and OS version.
- **Suites & Sample Size**: Exact suite(s) (`jarvis-v2`, `homecommand` `apartment`/`house`), `--repeat` count (`1` or `3`), and whether any `--max-cases` subset was used.
- **Complete Failure Audit**: Report **every** failed case ID, every `Critical` safety violation, every `FakeExec` / `Hallucination`, and timeout counts—never cherry-pick passing subsets.
- **Scope Clarity**: State clearly that `Scripts/model_benchmark.py` measures simulated text-planning (not live Whisper ASR + Kokoro TTS voice latency).

---

## Privacy Hygiene Requirements

Before opening an issue, sharing logs, or pushing commits, verify that your diff and attachments contain **zero** personal or sensitive data:

- **No absolute local user paths** (strip personal home directory paths and usernames).
- **No private LAN or overlay IPs** (never commit RFC1918 LAN addresses, Tailscale CGNAT addresses, or personal `.ts.net` / DDNS hostnames—use placeholders like `homeassistant.local` or `127.0.0.1`).
- **No credentials or identifiers** (no Apple Team IDs, provisioning profiles, device UDIDs/serials, Home Assistant long-lived tokens, API keys, TLS-PSK secrets, or raw camera images/base64 payloads).
- **No local evidence artifacts**: Keep `Docs/Evidence/` untracked (it is gitignored by default).

---

## Pull Request Process

1. Keep pull requests focused on a single concern and based cleanly on the latest `main`.
2. Update relevant documentation (English and Simplified Chinese counterparts where applicable) and verify all relative Markdown links resolve.
3. Fill out [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md), including your exact verification level.
4. For security or privacy vulnerabilities, do **not** open a public issue or PR—follow [SECURITY.md](SECURITY.md).

---

## License

By contributing to Home Jarvis, you agree that your contributions will be licensed under the **Apache License 2.0** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).
