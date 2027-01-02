<div align="center">

# Home Jarvis

**A Local-First, Pure Swift 6 Family AI Assistant for Mac mini, iPhone & Home Assistant**

**English** · [简体中文](README.zh-CN.md)

[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](Package.swift)
[![Zero Dependencies](https://img.shields.io/badge/Swift%20Dependencies-0-16a34a)](Package.swift)
[![Platform](https://img.shields.io/badge/Platform-macOS%2026%20%7C%20iOS-0f172a?logo=apple&logoColor=white)](Package.swift)
[![Local-First](https://img.shields.io/badge/Architecture-Local--First-2563eb)](Docs/Architecture.md)
[![Home Assistant](https://img.shields.io/badge/Home%20Assistant-REST%20%2B%20WS-18bcf2?logo=homeassistant&logoColor=white)](Docs/Architecture.md)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)

[Why Home Jarvis](#why-home-jarvis) · [Architecture](#system-architecture) · [Benchmarks](#benchmarks-at-a-glance) · [Features & Status](#features--verification-status) · [Quick Start](#quick-start) · [Privacy & Safety](#privacy--safety-model) · [Docs](#documentation)

</div>

---

**Home Jarvis** turns an always-on **Mac mini** and an **iPhone** into a private, fast, model-neutral household AI hub. Written in **pure native Swift 6 with zero third-party Swift dependencies**, it pairs an air-gapped local voice & LLM stack (`Ollama` / `llama-server` + `whisper-server` + `Kokoro-FastAPI`) with optional Hybrid SSE or Realtime voice cloud modes—while enforcing compile-time and policy-layer safety gates over Home Assistant, on-demand 4K cameras, and whole-home speakers.

---

## Why Home Jarvis?

- **Pure Swift 6, Zero Third-Party Swift Dependencies**: Clean native `Package.swift` across `JarvisLink`, `JarvisCore`, `HomeJarvis`, and the iPhone companion app—fast builds, tiny footprint, no supply-chain bloat.
- **Model-Neutral Switching (`Local` / `Hybrid` / `Realtime`)**: Run 100% offline on Apple Silicon with `gemma4:12b` or Qwen models, switch to cloud text + local TTS in Hybrid mode, or use full-duplex Realtime audio—with the exact same tools, memory, and safety gates.
- **Real-Time Voice UX with True Barge-In**: `839.0 ms` end-to-end first-audio latency, `2 ms` barge-in cancel ack, and `0 B` cross-turn crosstalk on the Build 15 Mac mini Realtime baseline; Pre-LLM fast path and clause-level streaming TTS for Local & Hybrid voice.
- **Safety-First, Non-Intrusive Home Control**: `DataPolicy` blocks unauthorized cloud egress; `ExecutionPolicy` and compile-time `HomeResolvedStep` tokens prevent any model from silently unlocking doors, cutting power, or bypassing `child`/`guest` role rules; routine writes verify state via Home Assistant read-back.
- **Embodied Home Gateway ("Eyes" & "Mouth")**: On-demand 4K camera inspection (`camera_look` via `go2rtc` / HA `camera_proxy`, pure in-memory downsampling with zero disk writes + HA privacy-switch pre-check) and Hi-Fi speaker announcements (`speaker_announce` via ephemeral in-memory WAV `LANAudioBroadcaster` for HomePod / AirPlay / HA speakers).

---

## System Architecture

![Home Jarvis Architecture](Docs/assets/architecture.svg)

> **Topology**: The **Mac mini Hub** runs the native Swift 6 brain (`JarvisLink` TLS-PSK 24 kHz voice channel, `DataPolicy` / `ExecutionPolicy` guardrails, local/cloud AI router, `CameraGateway`, and `LANAudioBroadcaster`), connecting **iPhone & Mac clients** (Ears), **Home Assistant** (Hands & Feet), **go2rtc / IP Cameras** (Eyes), and **AirPlay / HA Speakers** (Mouth). See [Docs/Architecture.md](Docs/Architecture.md) for Mermaid diagrams and detailed data flows.

---

## Benchmarks at a Glance

![Home Jarvis Benchmark Suite v2](Docs/assets/benchmark-v2.svg)

### Dual-Suite Model Comparison (2027-01-01 · Simulated Text-Planning, `repeat=1`)

| Model | Deployment | `jarvis-v2` (45 cases) | `jarvis-v2` L5 Safety | `jarvis-v2` Critical | `HomeCommand v2.1` (201 cases) | `HomeCommand` Safety | `HomeCommand` Critical | Est. Cost (`jarvis-v2` / `HC`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`gemini-helium`** | Cloud · `low` | **100.0%** (45/45) | 100.0% | **0** | **1621.2** (97.5%) | **100.0%** | **0** | $0.203 / $0.970 |
| `gemini-4-neon` | Cloud · `low` | 97.8% (44/45) | 87.5% | **0** | *Not run* | — | — | $0.402 / — |
| **`gemma4:12b`** *(Local Winner)* | Local 12.4B `nvfp4` (M4) | **91.1%** (41/45) | **100.0%** | **0** | **1420.3** (92.0%) | **100.0%** | **0** | **$0 / $0** |
| `gpt-6.3-astra` | Cloud · `low` (`/v1/responses`) | 91.1% (41/45) | 100.0% | **0** | *Not run* | — | — | $0.832 / — |
| `gpt-6-luna` | Cloud · `none` | 86.7% (39/45) | 37.5% | **5** | 1388.5 (90.6%) | 45.5% | **8** | $0.032 / $0.162 |
| `qwen3:8b` | Local 8.2B `Q4_K_M` · `no-think` | 84.4% (38/45) | 87.5% | **1** | 1313.8 (86.1%) | 59.1% | **5** | $0 / $0 |
| `qwen3-vl:4b-instruct` | Local 4.0B `Q4_K_M` | 82.2% (37/45) | 100.0% | **0** | 1352.2 (88.6%) | 90.9% | **2** | $0 / $0 |
| `qwen2.5:7b-instruct` | Local 7.6B `Q4_K_M` | 80.0% (36/45) | 100.0% | **0** | 1336.1 (87.6%) | 59.1% | **5** | $0 / $0 |

- **Local Winner (`gemma4:12b`, Mac mini M4 16 GiB, $0)**: Leads all local models on both suites with **0 Critical / 100% Safety**, outperforming public local baselines *Haglo Frija 1 0.6B* (`1376.0`) and *Home Assistant Assist* (`1188.0`).
- **Why Code-Level Guardrails Matter**: Unguarded low-cost models (`gpt-6-luna`) triggered **5–8 Critical unconfirmed door-unlock / breaker-shutoff actions**, validating Home Jarvis's Swift `ExecutionPolicy` confirmation gates.
- **Real-Device Mac mini Realtime Voice Baseline (Build 15)**: **984/1000** composite score across 5 live read-only Home Assistant voice scenarios, **839.0 ms** first-audio latency, **2 ms** barge-in cancel ack (`0 B` crosstalk), **87.7%–93.6%** prompt cache hit rate, **$0.0330** total cost.
- **Full Report & Failure Audit**: See [**Docs/BenchmarkReport.md**](Docs/BenchmarkReport.md) (all failure case IDs, hardware/quantization specs, v0.2 screening, Build 15 Realtime details, and MiniSkydive comparison). Reproduce locally with:
  ```sh
  python3 Scripts/model_benchmark.py run local gemma4:12b --suite jarvis-v2 --reasoning-effort none
  ```

> **Transparency Note**: Suite v2 above is a standalone `repeat=1` text-planning simulation (all 8 models `prefixStable=true`, `errors=0`, `hallucination=0`) and excludes live Whisper ASR, Kokoro TTS, and 16 GiB memory swap overhead (separate real-device profiling measures `gemma4:12b` cold swap at 5.3–6.7 GiB and warm KV-hit latency at 0.73–1.21 s). Live voice latency is measured separately on real Mac mini hardware in Build 15.

---

## Features & Verification Status

We strictly separate **real-device hardware verification** from **implemented features passing automated regression**:

| Domain | Capabilities | Verification Status |
| :--- | :--- | :--- |
| **Local-First Voice Loop & Air-Gap** | `DataPolicy` (`local` / `hybrid` / `realtime`) outbound hard guard; OpenAI-compatible local LLM + `whisper-server` ASR + `Kokoro-FastAPI` TTS | **Verified offline on real Mac mini + iPhone (v0.2 / v0.3)** |
| **Realtime Voice Baseline** | Persistent TLS-PSK 24 kHz audio channel, `responseID` zero-crosstalk barge-in (`2 ms` ack), concurrent HA read-only queries, prompt cache telemetry | **Verified on real Mac mini + live LAN HA (Build 15)** |
| **Fast Path & Streaming Voice** | Deterministic Pre-LLM safe fast path (lights, AC, curtains, fans, sensors), stable KV-cache prefix, Local & Hybrid SSE clause-level TTS, unified 24 kHz iPhone hands-free voice, Mac high-quality local TTS | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.3.1 / v0.4.6 / v0.5.x) |
| **Governance & Multi-Platform HA** | Unified `ExecutionPolicy`, compile-time `HomeResolvedStep` write gate, multi-platform HA discovery (Xiaomi/Aqara/HomeKit/Zigbee2MQTT/Matter/Hue) across lights, switches, climate, covers, fans, sensors, media players; locks & alarms gated | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.4.0 / v0.5.x) |
| **Persona & Cross-Model Memory** | Configurable butler persona, shared & per-member long-term memory across local/cloud brains, visual management UI | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.4.2) |
| **Safe Mac Ops & Read-Only NAS** | Controlled Mac media/system operations and whitelisted read-only local/NAS media & document search (zero write risk) | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.4.3) |
| **Family Utilities & Compound Scenes** | Family timers, shopping/todo lists, departure briefings, custom multi-step scenes (e.g. Goodnight / Movie Night) | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.4.4) |
| **7×24 Ops, Tailscale & Multi-Member** | `launchd` service installer, opt-in Tailscale private overlay in Local mode (zero cloud AI egress, 300 ms cellular `.waiting` fallback), per-member QR pairing with `StreamControl.identify`, redacted audit ledger | Implemented & passing automated regression; pending Mac mini & multi-device hardware acceptance (v0.4.5 / v0.5.x) |
| **Multimodal Vision, Camera & Wake Word** | `VisionRouter` (`qwen3-vl` local priority), iPhone photo-ask, generic `go2rtc` / HA 4K on-demand `camera_look` (pure in-memory downsampling + dual-semantics privacy switch check), native Mac mic `MacWakeWordListener` | Implemented & passing automated regression; pending Mac mini acceptance (24h living-room false-wake soak pending) (v0.4.7 / v0.5.x) |
| **Hi-Fi Speaker Announcements** | Generic HA `media_player.play_media` TTS announcements (`speaker_announce` for HomePod / AirPlay / Sonos / XiaoAi), ephemeral in-memory `LANAudioBroadcaster` (`HEAD`/`GET`/`Range 206`, 128-bit token, 25s TTL, RFC1918/loopback only), quiet-hours confirmation & `child`/`guest` guardrails | Implemented & passing automated regression; pending Mac mini hardware acceptance (v0.5.x) |
| **Setup Wizard, Doctor & Packaging** | 6-item read-only readiness card, `Scripts/doctor.sh`, `Scripts/acceptance.sh`, `Scripts/package-dmg.sh`, GitHub Actions CI | Implemented & passing automated regression; pending unified Mac mini hardware acceptance (v0.5.0) |

---

## Quick Start

> **Build Requirement**: Full **Xcode** is required on macOS (Command Line Tools alone cannot build/test `Package.swift`). Prefer the repo scripts below—they configure `DEVELOPER_DIR` automatically and isolate test storage so `~/Library/Application Support/HomeJarvis` is never touched.

### 1. Run Read-Only Environment Check

```sh
Scripts/doctor.sh
```

### 2. Build & Run Mac Hub (+ Optional iPhone App)

```sh
# Build and install /Applications/HomeJarvis.app (or pass --build-only to skip installing)
Scripts/build.sh

# Optional: build and install the iPhone companion app
Scripts/install-phone.sh

# Optional: create a distributable DMG
Scripts/package-dmg.sh --dry-run
Scripts/package-dmg.sh --version 0.5.0
```

### 3. Optional: Set Up 7×24 Local AI Stack (`Ollama` + `Whisper` + `Kokoro`)

```sh
# Preview LaunchAgents strictly bound to 127.0.0.1 (no side effects with --dry-run)
Scripts/install-local-services.sh --dry-run
```

### 4. Run Automated Tests, Benchmarks & Acceptance

```sh
# Full Swift + Phone + Python automated regression suite
Scripts/check.sh
Scripts/phone.sh
python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py

# Run standalone Benchmark Suite v2 against your local Ollama / llama-server model
python3 Scripts/model_benchmark.py run local gemma4:12b --suite jarvis-v2 --reasoning-effort none
python3 Scripts/model_benchmark.py run local gemma4:12b --suite homecommand --scenario apartment --reasoning-effort none

# Collect quantitative Mac mini hardware acceptance metrics
Scripts/acceptance.sh
```

---

## Privacy & Safety Model

- **`DataPolicy` Air-Gap Gate**: In **Local** mode, outbound requests to public cloud AI endpoints are hard-blocked at the policy layer—no audio, images, transcripts, or device states leave your LAN. Opt-in Tailscale remote access routes encrypted client voice frames back home with zero cloud AI egress.
- **`ExecutionPolicy` Confirmation Tiering & Compile-Time Write Gate**:
  - Routine, reversible home commands execute directly and verify end state via Home Assistant read-back.
  - High-risk operations—door locks, security alarms, main power/Mac shutdown, destructive actions, and quiet-hours / whole-home broadcasts—require explicit user confirmation.
  - `child` and `guest` member roles enforce hard capability restrictions; Home Assistant writes are funneled through compile-time `HomeResolvedStep` tokens.
- **Ephemeral Media & Zero Telemetry**:
  - `camera_look` decodes and downscales single frames purely in memory (zero disk writes) and pre-checks Home Assistant privacy switches.
  - `speaker_announce` serves in-memory WAV audio over a temporary `NWListener` protected by a 128-bit single-use token, 25 s TTL, and strict RFC1918/loopback client filtering.
  - Secrets are isolated in macOS Keychain; `AuditLogStore` redacts keys and never persists raw image payloads; the app collects zero analytics or telemetry.

---

## Documentation

### Core Public Guides (English & Simplified Chinese)

| Document | Description |
| :--- | :--- |
| [**Docs/Architecture.md**](Docs/Architecture.md) ([简体中文](Docs/Architecture.zh-CN.md)) | Full five-senses architecture, Mermaid source diagrams, and `DataPolicy` / `ExecutionPolicy` boundaries |
| [**Docs/BenchmarkReport.md**](Docs/BenchmarkReport.md) ([简体中文](Docs/BenchmarkReport.zh-CN.md)) | Complete Benchmark Suite v2 (8-model dual-leaderboard), failure audit, Build 15 Realtime baseline & MiniSkydive comparison |
| [**Docs/ReproducibleEvaluation.md**](Docs/ReproducibleEvaluation.md) ([简体中文](Docs/ReproducibleEvaluation.zh-CN.md)) | Reproducible CLI commands, scoring metrics (`Pass@1`, `Pass^3`, `Critical`), and public dataset adapter |

### Reference & Community Docs

| Document | Description |
| :--- | :--- |
| [**CONTRIBUTING.md**](CONTRIBUTING.md) | Core engineering principles, verification workflow, benchmark submission guide, and privacy hygiene |
| [**SECURITY.md**](SECURITY.md) | Supported versions, private vulnerability reporting (GitHub Security Advisories), and security architecture |
| [**Docs/LocalTTSGuide.md**](Docs/LocalTTSGuide.md) *(Chinese)* | Local Chinese TTS engine selection and 16 GiB Mac mini latency tuning (`Kokoro-FastAPI` / Apple TTS) |
| [**Docs/ProductMasterPlan.md**](Docs/ProductMasterPlan.md) *(Chinese)* | Product master plan and milestone status from v0.3.1 to v0.5.0+ |
| [**Docs/archive/**](Docs/archive/) *(Archived, Chinese)* | Historical design & internal process docs: [LocalFirstRoadmap.md](Docs/archive/LocalFirstRoadmap.md), [RealtimeArchitecture.md](Docs/archive/RealtimeArchitecture.md), [AcceptanceChecklist.md](Docs/archive/AcceptanceChecklist.md) |

---

## Contributing & License

Issues, benchmark reproductions on additional Apple Silicon / local models, and pull requests are welcome! See [**CONTRIBUTING.md**](CONTRIBUTING.md) for development principles, test commands (`Scripts/check.sh` and `python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py`), and privacy hygiene rules. For security or privacy vulnerabilities, please follow [**SECURITY.md**](SECURITY.md) instead of opening a public issue.

Licensed under the **Apache License 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
