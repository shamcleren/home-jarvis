# Home Jarvis · Local-First Chinese Family AI Assistant

[简体中文](README.md) | English

**Home Jarvis** is a pure-native Swift 6 (zero third-party Swift dependencies), local-first Chinese family AI assistant designed for a **Mac mini home hub + iPhone companion remote + optional NAS / Home Assistant integration**.

Licensed under **Apache-2.0** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).

---

## System Architecture

![Home Jarvis Architecture](Docs/assets/architecture.svg)

> See [Docs/Architecture.md](Docs/Architecture.md) for the full five-senses data flow, Mermaid source diagrams, and `DataPolicy` / `ExecutionPolicy` security boundaries.

---

## Capability Matrix (v0.1 → v0.5.0)

| Domain | Key Capabilities | Verification Status |
| :--- | :--- | :--- |
| **Local-First Voice Loop & Data Boundary** | `DataPolicy` (`local` / `hybrid` / `realtime`) hard outbound guard; OpenAI-compatible local LLM + whisper-server ASR + Kokoro-FastAPI TTS | **Verified offline on real Mac mini + iPhone (v0.2 / v0.3)** |
| **Fast Path & Full-Streaming Voice** | Deterministic safe fast path (lights, AC, curtains, fans, sensors), stable KV-cache prefix, Local & Hybrid cloud SSE to clause-level local TTS, unified 24 kHz iPhone hands-free voice, Mac high-quality local TTS playback | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.3.1 / v0.4.6 / v0.5.x) |
| **Governance & Multi-Category HA Control** | Unified `ExecutionPolicy`, compile-time write gate via `HomeResolvedStep`, multi-platform HA discovery (Xiaomi/Aqara/HomeKit/Zigbee2MQTT/Matter/Hue) across lights, switches, climate, covers, fans, read-only sensors, media players; locks & alarms always require confirmation | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.0 / v0.5.x) |
| **Persona & Cross-Model Memory** | Configurable Chinese butler persona, shared/personal long-term memory across local & cloud brains, visual governance UI | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.2) |
| **Safe Mac mini Ops & Read-Only NAS** | Controlled Mac media/system operations and whitelisted read-only local/NAS library search | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.3) |
| **Family Utilities & Compound Scenes** | Family timers, shopping/todo lists, departure briefings, custom multi-step compound scenes | Implemented & passing full MBP automated regression; pending unified Mac mini hardware acceptance (v0.4.4) |
| **7×24 Ops, Tailscale Remote & Multi-Member Identify** | `launchd` service helper, opt-in Tailscale private overlay in Local mode (zero cloud AI egress, 300ms cellular `.waiting` fallback), per-member QR pairing with `StreamControl.identify` auto-role/memory switching, redacted audit ledger | Implemented & passing full MBP automated regression; pending Mac mini & multi-device hardware acceptance (v0.4.5 / v0.5.x) |
| **Multimodal Vision, Camera Look & Offline Wake Word** | Local/cloud vision router (`VisionRouter` / `qwen3-vl`), iPhone photo-ask UI, generic `go2rtc` / HA 4K on-demand camera inspection (`camera_look`, pure in-memory downsampling with zero disk writes + dual-semantics HA privacy switch pre-check); `MacWakeWordListener` wired to native Mac mic 16 kHz capture | Implemented & passing automated regression; pending Mac mini hardware acceptance (24h living-room false-wake rate pending continuous hardware soak) (v0.4.7 / v0.5.x) |
| **Hi-Fi Speaker Announcements** | Generic HA `media_player.play_media` TTS announcements (`speaker_announce`, supporting HomePod / AirPlay / Sonos / XiaoAi); ephemeral in-memory `LANAudioBroadcaster` (`HEAD`/`GET`/`Range 206`, 128-bit token, 25s TTL, RFC1918/loopback only), 0.35s lead/tail silence & normalization, quiet-hours/broadcast confirmation & `child`/`guest` hard guardrails | Implemented & passing full MBP automated regression; pending Mac mini hardware acceptance (v0.5.x) |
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

- **System Architecture (Five-Senses Overview)**: [Docs/Architecture.md](Docs/Architecture.md)
- **Hardware Acceptance Checklist**: [Docs/AcceptanceChecklist.md](Docs/AcceptanceChecklist.md)
- **Product Master Plan**: [Docs/ProductMasterPlan.md](Docs/ProductMasterPlan.md)
- **Reproducible Evaluation**: [Docs/ReproducibleEvaluation.md](Docs/ReproducibleEvaluation.md)
- **Benchmark Report**: [Docs/BenchmarkReport.md](Docs/BenchmarkReport.md)
- **Architecture Guides**:
  - [Docs/LocalFirstRoadmap.md](Docs/LocalFirstRoadmap.md)
  - [Docs/RealtimeArchitecture.md](Docs/RealtimeArchitecture.md)
  - [Docs/LocalTTSGuide.md](Docs/LocalTTSGuide.md)
