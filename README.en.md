# Home Jarvis · Local-First Chinese Family AI Assistant

[简体中文](README.md) | English

**Home Jarvis** is a pure-native Swift 6 (zero third-party Swift dependencies), local-first Chinese family AI assistant designed for a **Mac mini home hub + iPhone companion remote + optional NAS / Home Assistant integration**.

Licensed under **Apache-2.0** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).

---

## Capability Matrix (v0.1 → v0.5.0)

| Domain | Key Capabilities | Verification Status |
| :--- | :--- | :--- |
| **Local-First Voice Loop & Data Boundary** | `DataPolicy` (`local` / `hybrid` / `realtime`) hard outbound guard; OpenAI-compatible local LLM + whisper-server ASR + Kokoro-FastAPI TTS | **Verified offline on real Mac mini + iPhone (v0.2 / v0.3)** |
| **Fast Path & Full-Streaming Voice** | Deterministic safe fast path, stable KV-cache prompt prefix, LLM SSE to clause-level TTS streaming, Chinese TTS presets | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.3.1 / v0.4.6) |
| **Configurable Governance & Verification** | Unified `ExecutionPolicy`, compile-time write gate via `HomeResolvedStep`, HA entity-domain-first sensitivity classification, autonomous default with opt-in confirmation, post-execution state verification | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.0) |
| **Persona & Cross-Model Memory** | Configurable Chinese butler persona, shared/personal long-term memory across local & cloud brains, visual governance UI | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.2) |
| **Safe Mac mini Ops & Read-Only NAS** | Controlled Mac media/system operations and whitelisted read-only local/NAS library search | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.3) |
| **Family Utilities & Compound Scenes** | Family timers, shopping/todo lists, departure briefings, custom multi-step compound scenes | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.4) |
| **7×24 Ops, Roles & Redacted Audit** | `launchd` local service helper, owner/member/child/guest role guardrails, redacted local audit ledger | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.5) |
| **Multimodal Vision & Offline Wake Word** | Local/cloud vision router (`VisionRouter` / `qwen3-vl`) + iPhone photo-ask UI; `WakeWordEngine` offline state machine & policy | Multimodal vision is implemented & passing automated regression (pending Mac mini hardware acceptance); `WakeWordEngine` state machine & offline policy are unit-tested but **not yet wired to real Mac microphone input** and excluded from hardware acceptance (v0.4.7) |
| **First-Run Guide, Doctor & Packaging** | 6-item read-only setup readiness card, `Scripts/doctor.sh` read-only check, `Scripts/acceptance.sh` hardware acceptance collector, `Scripts/package-dmg.sh` DMG packager, GitHub Actions CI | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.5.0) |

---

## Quick Start

> **Build requirement**: Full **Xcode** is required (running `swift build` / `swift test` with Command Line Tools alone will fail). Prefer `Scripts/build.sh` and `Scripts/check.sh`, which configure `DEVELOPER_DIR` and isolate test storage from `~/Library/Application Support/HomeJarvis`.

### 1. Read-Only Environment Check

```sh
Scripts/doctor.sh
```

### 2. Build & Install macOS Hub

```sh
Scripts/build.sh
```

Build without overwriting `/Applications/HomeJarvis.app`:

```sh
Scripts/build.sh --build-only
```

### 3. Install iPhone Companion App (Optional)

```sh
Scripts/install-phone.sh
```

### 4. Build Distributable DMG (Optional)

```sh
Scripts/package-dmg.sh --dry-run
Scripts/package-dmg.sh --version 0.5.0
```

### 5. Run Full Automated Regression Suite

```sh
Scripts/check.sh
Scripts/phone.sh
python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py
```

### 6. Collect Mac mini Hardware Acceptance Metrics

```sh
# Doctor + full regression (with fixtures required) + quantitative report over the last 2h
Scripts/acceptance.sh

# Report-only after manual hardware checks (writes to Docs/Evidence/acceptance-<timestamp>/)
Scripts/acceptance.sh --report-only --window 2h --expect-local
```

---

## Documentation

- **Hardware Acceptance Checklist**: [Docs/AcceptanceChecklist.md](Docs/AcceptanceChecklist.md)
- **Product Master Plan**: [Docs/ProductMasterPlan.md](Docs/ProductMasterPlan.md)
- **Reproducible Evaluation**: [Docs/ReproducibleEvaluation.md](Docs/ReproducibleEvaluation.md)
- **Benchmark Report**: [Docs/BenchmarkReport.md](Docs/BenchmarkReport.md)
- **Architecture Guides**:
  - [Docs/LocalFirstRoadmap.md](Docs/LocalFirstRoadmap.md)
  - [Docs/RealtimeArchitecture.md](Docs/RealtimeArchitecture.md)
  - [Docs/LocalTTSGuide.md](Docs/LocalTTSGuide.md)
