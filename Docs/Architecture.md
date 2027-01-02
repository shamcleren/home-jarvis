# Home Jarvis System Architecture (Local-First · Five-Senses Hub)

**English** · [简体中文](Architecture.zh-CN.md)

> This architecture reference uses generic placeholder topologies for the open-source community (zero private IPs, personal device names, or real credentials).
> Related documentation: [Benchmark Report](BenchmarkReport.md) · [Reproducible Evaluation](ReproducibleEvaluation.md) · [Local Chinese TTS Guide (Chinese)](LocalTTSGuide.md) · [Product Master Plan (Chinese)](ProductMasterPlan.md) · [Local-First Roadmap (Archived, Chinese)](archive/LocalFirstRoadmap.md) · [Realtime Voice Architecture (Archived, Chinese)](archive/RealtimeArchitecture.md).

![Home Jarvis System Architecture](assets/architecture.svg)

---

## 1. System Topology Overview

Home Jarvis centers on an always-on **Mac mini Hub** written in **pure native Swift 6 with zero third-party Swift dependencies**. Acting as both the household brain and the policy enforcement boundary, it connects **iPhone & Mac clients**, **LAN NAS / Home Assistant**, and **generic audio/video devices (IP Cameras / go2rtc / AirPlay or HA Speakers)** into a cohesive five-senses loop (*Ears, Brain, Eyes, Mouth, and Hands & Feet*):

```mermaid
flowchart TB
    subgraph Client["Interactive Clients (LAN / Self-Hosted Tailscale Overlay)"]
        iPhone["iPhone Companion App\n24kHz Push-to-Talk / Hands-Free / Photo Q&A / Member Identity"]
        MacUI["Mac Console / Menu Bar / Offline Wake Word\nMacWakeWordListener (16kHz)"]
    end

    subgraph Hub["Mac mini Home Hub (HomeJarvis · Pure Swift 6, Zero Deps)"]
        Link["JarvisLink\nPersistent TLS-PSK 24kHz Bidirectional Frame Stream"]
        Core["Controller + RealtimeHub + LocalVoicePipeline\nUnified 3-Mode Orchestration (Local / Hybrid / Realtime)"]
        Policy["Dual Privacy & Safety Gates\nDataPolicy (Hard Egress Guard) + ExecutionPolicy (Roles / Confirmation / Compile-Time Tokens)"]
        Brain["Brain Layer\nLocal LLM (Ollama / llama-server)\n+ Optional Cloud Planning / Realtime Voice"]
        Speech["Local Speech Stack (127.0.0.1)\nwhisper-server ASR / Kokoro-FastAPI TTS\nApple On-Device Dictation & System TTS Fallback"]
        Vision["VisionRouter Multimodal Router\nLocal VLM (qwen3-vl) First / Zero-Disk In-Memory Downscale"]
        Broadcaster["LANAudioBroadcaster\nEphemeral In-Memory WAV (HEAD / GET / Range 206)\n128-bit Token · 25s TTL · RFC1918 / Loopback Only"]
        Audit["AuditLogStore Redacted Local Ledger\nMemoryStore / FamilyTimer / FamilyList"]
    end

    subgraph LAN["Home LAN Infrastructure (LAN NAS / Home Server)"]
        HA["Home Assistant\nMulti-Platform Smart-Home Hub (REST + WebSocket)"]
        Go2RTC["go2rtc Generic Media Gateway\nOn-Demand Single-Frame JPEG Decode (4K HEVC -> JPEG)"]
        NASFiles["Mounted Read-Only Media / Docs Directories\nLibrarySearch (Traversal & Secret Hard-Block)"]
    end

    subgraph Devices["Household Sensing & Actuation Devices"]
        Cam["IP Camera (Eyes)\nRTSP / ONVIF / MIoT / HA Camera Proxy"]
        Speaker["AirPlay / HA Speaker (Mouth)\nHomePod / Smart Speakers (media_player.*)"]
        HomeDev["Smart Home Devices (Hands & Feet)\nLights / Switches / Climate / Covers / Fans / Sensors / Locks & Alarms"]
    end

    iPhone <-->|"TLS-PSK 24kHz PCM + Control Frames"| Link
    MacUI <--> Core
    Link <--> Core
    Core --> Policy
    Policy --> Brain
    Policy --> Speech
    Policy --> Vision
    Policy --> Broadcaster
    Core --> Audit

    Vision -->|"15s Timeout On-Demand Capture\nGET /api/frame.jpeg"| Go2RTC
    Go2RTC -.->|"LAN Stream Pull"| Cam
    Core -->|"HA State Read-Back / Service Calls / Privacy-Switch Pre-Check"| HA
    HA --> HomeDev
    HA -->|"media_player.play_media\n(LAN WAV URL)"| Speaker
    Speaker -.->|"LAN HEAD / GET / Range 206 Fetch"| Broadcaster
    Core -->|"Whitelisted Read-Only Search"| NASFiles
```

---

## 2. Five-Senses Data Flows (Ears / Eyes / Mouth / Hands & Feet)

```mermaid
sequenceDiagram
    autonumber
    participant User as Household Member (iPhone / Mac)
    participant Hub as Mac Hub (ExecutionPolicy + DataPolicy)
    participant LocalAI as Local Inference & Speech (127.0.0.1)
    participant HA as Home Assistant (LAN NAS)
    participant GW as go2rtc / IP Camera (Eyes)
    participant Spk as AirPlay / HA Speaker (Mouth)

    Note over User,LocalAI: [Ears] Voice Capture & Member Identification
    User->>Hub: 24kHz audio stream / 16kHz offline wake word + paired member identity
    Hub->>LocalAI: whisper-server / Apple Dictation -> Local or Hybrid planning

    Note over Hub,GW: [Eyes] camera_look On-Demand Single Frame (Zero Continuous Recording, Zero Disk Writes)
    Hub->>Hub: 1) ExecutionPolicy checks role & privacy zone, mints CameraResolvedLook token
    Hub->>Hub: 2) DataPolicy + local vision readiness check (Local unconfigured -> 0 capture, 0 egress)
    Hub->>HA: 3) Read-only privacy/power switch check (masked or powered off -> reject, never auto-unmask)
    Hub->>GW: 4) On-demand single-frame capture (15s timeout / 8MB cap / redirects disabled)
    GW-->>Hub: Raw frame -> Mac ImageIO pure in-memory downscale (<=1280px)
    Hub->>LocalAI: VisionRouter -> Local VLM (0 cloud egress in Local mode) -> Redacted audit (no base64)

    Note over Hub,Spk: [Mouth] speaker_announce Hi-Fi Announcements (Clip-Safe, Zero Disk Writes)
    Hub->>Hub: 1) ExecutionPolicy blocks child/guest, negations, >80 chars; quiet-hours/whole-home require confirmation
    Hub->>LocalAI: 2) Reuse Kokoro / Apple TTS to synthesize 24kHz PCM
    Hub->>Hub: 3) Pad 0.35s leading/trailing silence + 88% normalize in RAM -> WAV, start ephemeral LAN server (25s TTL / 128-bit token)
    Hub->>HA: 4) POST /api/services/media_player/play_media (auto-fallback retry on announce 400/500)
    Spk->>Hub: 5) LAN HEAD / GET / Range 206 fetches in-memory WAV (public IPs hard-blocked)
    Spk-->>User: Hi-Fi voice announcement

    Note over Hub,HA: [Hands & Feet] Full-Domain Home Control & Safe Mac Ops
    Hub->>HA: Dispatch via compile-time HomeResolvedStep token and poll HA state for verification
    HA-->>Hub: Verified state -> Redacted entry written to AuditLogStore
```

---

## 3. `DataPolicy` & `ExecutionPolicy` Security and Privacy Boundaries

### 3.1 `DataPolicy` Three-Tier Network & Data Egress Matrix

| Mode | Voice & Brain Inference | LAN Services (HA / go2rtc / Speakers) | Vision Images (Photo / Screen / Camera) | Remote Access Away from Home |
| :--- | :--- | :--- | :--- | :--- |
| **Local `local` (Default)** | Loopback (`127.0.0.1`) and on-device rules only; **hard-blocks all public cloud AI endpoints** | Loopback allowed; RFC1918 LAN / `.local` requires explicit opt-in; **public IPs hard-blocked** | Local VLM only; **cloud image uploads = 0**; zero camera capture if no local VLM is configured | Opt-in self-hosted Tailscale (`100.64.0.0/10` / `.ts.net`) direct to Mac (**still 0 cloud AI egress**) |
| **Hybrid `hybrid`** | Local fast path first; complex planning may call authorized cloud text models (never streams raw realtime voice) | Allows LAN and HTTPS endpoints | Follows `preferLocal` (local VLM first), falls back to authorized cloud vision when needed and tags audit logs `.cloud` | Allows configured remote fallback address |
| **Realtime `realtime`** | Permits full-duplex 24 kHz cloud Realtime voice sessions | Allows LAN and HTTPS endpoints | Same as Hybrid, routed uniformly across all entry points | Allows configured remote fallback address |

### 3.2 `ExecutionPolicy` Compile-Time Approval & Role Hierarchy

- **Unbypassable Compile-Time Action Tokens**:
  - Smart-home device writes require a `HomeResolvedStep` (`internal init`);
  - On-demand camera captures require a `CameraResolvedLook` (`internal init`);
  - Speaker announcements require a `SpeakerResolvedAnnouncement` (`internal init`).
  - External callers cannot bypass `ExecutionPolicy` to trigger device writes, camera captures, or speaker broadcasts.
- **Multi-Member Role Guardrails (with Automatic Paired-Device Identification)**:
  - `owner` / `member`: Can query and control routine devices, request on-demand camera inspection, and send daytime single-speaker announcements. Changes to core security policy, family member roles, camera privacy zones, and default announcement speakers are restricted to `owner`.
  - `child` / `guest`: Hard-blocked by default from smart-home writes, Mac desktop and high-risk actions, screen inspection, privacy-zone camera views, and all speaker announcements (preventing accidental triggers or nuisance broadcasts).
- **High-Risk Confirmation & Anti-Abuse Redlines**:
  - Door locks (`lock.*`), security panels (`alarm_control_panel.*`), destructive/high-risk Mac system operations, whole-home multi-speaker broadcasts, and quiet-hours announcements (default `22:00–07:00`) **always** require explicit confirmation—even in `autonomous` mode.
  - Negated, quoted, or reported utterances (e.g., *"don't turn it off"*, *"don't look"*, *"he told me to announce..."*) are hard-inhibited in code, producing **0 network requests**.
  - Speaker announcements enforce an 80-character cap and a 5-second per-speaker cooldown. Cameras capture single frames strictly on demand (zero 24/7 recording). Images and broadcast WAV buffers are processed purely in RAM with zero disk writes. `AuditLogStore` automatically redacts API keys, Bearer tokens, `user:pass@` URL credentials, and `data:image/...;base64,...` payloads.

---

## 4. Five-Senses Capability & Verification Status

| Sense | Core Modules | Supported Capabilities | Current Status |
| :---: | :--- | :--- | :--- |
| **Ears (Hearing)** | `LocalVoicePipeline` · `LocalSpeech` · `MacWakeWordListener` · `JarvisLink` | iPhone 24 kHz push-to-talk & hands-free, Mac 16 kHz offline wake word, `whisper-server` / Apple on-device dictation, Tailscale remote tunnel | Core Local/Realtime loops verified on real hardware (v0.2/v0.3 & Build 15); unified Mac mini + iPhone acceptance ongoing for v0.4.6–v0.5.x enhancements |
| **Brain (Planning & Memory)** | `CompatiblePlanning` · `CompatibleFastPath` · `CloudBrain` · `MemoryStore` · `AssistantConfig` | Deterministic safe fast path, byte-stable KV-cache prefix, Local/Cloud SSE streaming planning, shared & per-member long-term memory, conversational config management | Implemented and passing full automated regression |
| **Eyes (Vision)** | `VisionRouter` · `CameraGateway` (`camera_look`) | iPhone photo Q&A, Mac on-demand screen inspection, generic `go2rtc` / HA Camera Proxy 4K on-demand single-frame capture + in-memory downscale + dual-semantics privacy-switch pre-check | Implemented and passing full automated regression (including 4K in-memory downscale & privacy-mask unit tests) |
| **Mouth (Speech & Broadcast)** | `LocalSpeech` (Kokoro / Apple TTS) · `MacSpeech` · `LANAudioBroadcaster` · `HomeHub.announce` (`speaker_announce`) | iPhone 24 kHz streaming replies, high-quality local Mac TTS playback, Hi-Fi LAN WAV announcements to any HA `media_player.*` (HomePod / AirPlay / smart speakers) with `HEAD`/`GET`/`Range 206` and clip-safe silence padding | Implemented and passing full automated regression (including live loopback `Range 206` and role/fallback unit tests) |
| **Hands & Feet (Execution)** | `HomeHub` · `HomeCatalog` · `MacControl` · `LibrarySearch` · `FamilyRoutines` · `MCPClient` | Multi-platform HA control (lights, switches, climate, covers, fans, read-only sensors, media players, gated locks & alarms), safe Mac media/system ops, whitelisted read-only NAS media/document search, timers/lists/briefings/compound scenes, native zero-dep MCP client | Implemented and passing full automated regression |
