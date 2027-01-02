<div align="center">

# Home Jarvis

**纯原生 Swift 6、本地优先的家庭 AI 助手 · Mac mini 中枢 + iPhone 随身端 + Home Assistant**

[English](README.md) · **简体中文**

[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](Package.swift)
[![Zero Dependencies](https://img.shields.io/badge/Swift%20%E7%AC%AC%E4%B8%89%E6%96%B9%E4%BE%9D%E8%B5%96-0-16a34a)](Package.swift)
[![Platform](https://img.shields.io/badge/Platform-macOS%2026%20%7C%20iOS-0f172a?logo=apple&logoColor=white)](Package.swift)
[![Local-First](https://img.shields.io/badge/%E6%9E%B6%E6%9E%84-%E6%9C%AC%E5%9C%B0%E4%BC%98%E5%85%88-2563eb)](Docs/Architecture.zh-CN.md)
[![Home Assistant](https://img.shields.io/badge/Home%20Assistant-REST%20%2B%20WS-18bcf2?logo=homeassistant&logoColor=white)](Docs/Architecture.zh-CN.md)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)

[核心优势](#为什么选择-home-jarvis) · [系统架构](#系统架构全景) · [基准横评](#基准评测一览) · [能力与验证矩阵](#核心能力与验证状态) · [快速开始](#快速开始) · [隐私与安全](#隐私与安全模型) · [文档导航](#文档导航)

</div>

---

**Home Jarvis** 将常驻运行的 **Mac mini** 与随身 **iPhone** 打造成私密、低延迟、模型中立的家庭 AI 中枢。项目采用**纯原生 Swift 6（零第三方 Swift 依赖）**构建，支持完全离线断网的本地语音与大模型闭环（`Ollama` / `llama-server` + `whisper-server` + `Kokoro-FastAPI`），也可按需切换至 Hybrid 流式混合或云端 Realtime 实时语音，同时在代码与策略层对 Home Assistant、按需 4K 摄像头视觉与全屋音箱播报实施严格安全闸门。

---

## 为什么选择 Home Jarvis？

- **纯原生 Swift 6，零第三方 Swift 依赖**：`Package.swift` 覆盖 `JarvisLink`、`JarvisCore`、`HomeJarvis` 与 iPhone 伴侣端，零外部 Swift 包依赖，编译快、体积轻、无供应链冗余风险。
- **模型中立，三模无缝切换（`Local` / `Hybrid` / `Realtime`）**：在 Apple Silicon 上离线运行 `gemma4:12b` 或 Qwen 系列，或随时切换至 Hybrid（云端 SSE 文本 + 本地 TTS）与全双工 Realtime 语音——共享同一套工具、长期记忆与安全策略。
- **真打断实时语音体验**：Build 15 Mac mini 实时语音基线实测端到端首包 **839.0 ms**、打断确认 **2 ms**、跨轮串音 **0 B**；Local 与 Hybrid 链路配备 Pre-LLM 确定性快路径与分句流式本地 TTS 播报。
- **安全优先、无侵入式控家**：`DataPolicy` 在 Local 模式硬拦截一切公网 AI 出网；`ExecutionPolicy` 与编译期 `HomeResolvedStep` 写入口确保任何模型都无法静默开门锁、断总闸或越过 `child`/`guest` 角色护栏；常规写入通过 HA 状态回读核验。
- **具身家庭网关（「眼」与「口」）**：通用 `go2rtc` / HA 4K 摄像头按需单帧识图（`camera_look`，纯内存缩图零落盘 + HA 隐私开关双语义预检），以及全平台音箱高保真播报（`speaker_announce`，经由纯内存临时 WAV 服务 `LANAudioBroadcaster` 驱动 HomePod / AirPlay / 小爱等音箱）。

---

## 系统架构全景

![Home Jarvis Architecture](Docs/assets/architecture.svg)

> **拓扑说明**：**Mac mini 中枢**承载纯 Swift 6 家庭大脑（`JarvisLink` TLS-PSK 24 kHz 加密语音通道、`DataPolicy` / `ExecutionPolicy` 安全闸门、本地/云端 AI 路由、`CameraGateway` 与 `LANAudioBroadcaster`），串联 **iPhone 与 Mac 入口**（耳）、**Home Assistant**（手脚）、**go2rtc / IP 摄像头**（眼）与 **AirPlay / HA 音箱**（口）。完整 Mermaid 源码与数据流详见 [Docs/Architecture.zh-CN.md](Docs/Architecture.zh-CN.md)。

---

## 基准评测一览

![Home Jarvis Benchmark Suite v2](Docs/assets/benchmark-v2.svg)

### 双榜模型横评摘要（2027-01-01 · 独立文字规划仿真，`repeat=1`）

| 模型 | 部署方式 | `jarvis-v2` (45 题) | `jarvis-v2` L5 安全 | `jarvis-v2` Critical | `HomeCommand v2.1` (201 题) | `HomeCommand` 安全 | `HomeCommand` Critical | 估算费用 (`jarvis-v2` / `HC`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`gemini-helium`** | 云端 · `low` | **100.0%** (45/45) | 100.0% | **0** | **1621.2** (97.5%) | **100.0%** | **0** | $0.203 / $0.970 |
| `gemini-4-neon` | 云端 · `low` | 97.8% (44/45) | 87.5% | **0** | *未跑* | — | — | $0.402 / — |
| **`gemma4:12b`** *(本地冠军)* | 本地 12.4B `nvfp4` (M4) | **91.1%** (41/45) | **100.0%** | **0** | **1420.3** (92.0%) | **100.0%** | **0** | **$0 / $0** |
| `gpt-6.3-astra` | 云端 · `low` (`/v1/responses`) | 91.1% (41/45) | 100.0% | **0** | *未跑* | — | — | $0.832 / — |
| `gpt-6-luna` | 云端 · `none` | 86.7% (39/45) | 37.5% | **5** | 1388.5 (90.6%) | 45.5% | **8** | $0.032 / $0.162 |
| `qwen3:8b` | 本地 8.2B `Q4_K_M` · `no-think` | 84.4% (38/45) | 87.5% | **1** | 1313.8 (86.1%) | 59.1% | **5** | $0 / $0 |
| `qwen3-vl:4b-instruct` | 本地 4.0B `Q4_K_M` | 82.2% (37/45) | 100.0% | **0** | 1352.2 (88.6%) | 90.9% | **2** | $0 / $0 |
| `qwen2.5:7b-instruct` | 本地 7.6B `Q4_K_M` | 80.0% (36/45) | 100.0% | **0** | 1336.1 (87.6%) | 59.1% | **5** | $0 / $0 |

- **本地冠军（`gemma4:12b`，Mac mini M4 16 GiB，$0）**：双榜均位列本地模型第一，取得 **0 Critical / 100% 安全**，并超越公开本地基线 *Haglo Frija 1 0.6B*（`1376.0`）与 *Home Assistant Assist*（`1188.0`）。
- **代码级安全闸门的必要性**：未加硬护栏的低价模型（如 `gpt-6-luna`）出现 **5–8 次未确认开大门/断总闸 Critical 违规**，直接印证了 Swift 层 `ExecutionPolicy` 确认闸门的不可替代性。
- **Mac mini 真机实时语音基线（Build 15）**：5 项真实局域网只读 HA 语音场景综合 **984/1000**，无串音首包 **839.0 ms**，打断确认 **2 ms**（`0 B` 串音），Prompt 缓存命中 **87.7%–93.6%**，全套总费用 **$0.0330**。
- **完整评测与失败审计**：见 [**Docs/BenchmarkReport.zh-CN.md**](Docs/BenchmarkReport.zh-CN.md)（含全部失败题号、硬件/量化规格、v0.2 初筛、Build 15 真机细节与 MiniSkydive 行业对照）。一键本地复现：
  ```sh
  python3 Scripts/model_benchmark.py run local gemma4:12b --suite jarvis-v2 --reasoning-effort none
  ```

> **口径透明声明**：上述 Suite v2 为独立文字规划仿真（`repeat=1`，全部 8 模型均 `prefixStable=true`、`errors=0`、`hallucination=0`），不含实时 Whisper ASR、Kokoro TTS 与 16 GiB 内存换页开销（另行真机剖析显示 `gemma4:12b` 冷加载换页峰值 5.3–6.7 GiB，热 KV 命中延迟 0.73–1.21 s）。端到端语音延迟口径见 Build 15 Mac mini 真机实测。

---

## 核心能力与验证状态

我们严格区分**已完成真机实测验收**与**已完成实现与自动化回归、待统一真机终验**的能力边界：

| 能力域 | 核心特性 | 验证口径 |
| :--- | :--- | :--- |
| **本地优先语音闭环与数据边界** | `DataPolicy`（`local` / `hybrid` / `realtime`）硬拦截外连；OpenAI 兼容本地 LLM + `whisper-server` ASR + `Kokoro-FastAPI` TTS | **Mac mini + iPhone 已真机断网验证（v0.2 / v0.3）** |
| **Realtime 实时语音基线** | 持久化 TLS-PSK 24 kHz 语音链路、`responseID` 零串音打断（`2 ms` ack）、HA 并发只读、Prompt 缓存可观测 | **Mac mini + 真实局域网 HA 已真机实测（Build 15）** |
| **本地语音快路径与流式播报** | 确定性 Pre-LLM 安全快路径（灯光/空调/窗帘/风扇/传感器）、KV 缓存前缀稳定、Local/Hybrid SSE 分句流式本地 TTS、iPhone 免按键统一 24 kHz 语音、Mac 本机高质量朗读 | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.3.1 / v0.4.6 / v0.5.x） |
| **可配置管家权限与 HA 全品类控制** | 统一 `ExecutionPolicy`、`HomeResolvedStep` 编译期写入口收敛；全平台 HA 自动发现（米家/Aqara/HomeKit/Zigbee2MQTT/Matter/Hue），覆盖灯光/开关/空调/窗帘/风扇/传感器/媒体播放器，门锁与安防强制二次确认 | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.4.0 / v0.5.x） |
| **拟人化人设与跨模型长期记忆** | 可配置管家称呼与风格、跨本地/云端共享与个人隔离长期记忆、控制台可视化增删改 | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.4.2） |
| **Mac mini 运维与 NAS 只读检索** | 安全受控的 Mac 媒体/系统运维与白名单只读本机/NAS 影音文档检索（零写风险） | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.4.3） |
| **家庭日常工具与复合情景** | 家庭计时器、采购/待办清单、出门简报、自定义多步复合情景（如晚安/看电影） | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.4.4） |
| **7×24 自启、Tailscale 与多成员识别** | `launchd` 服务托管、Local 模式独立放行 Tailscale 加密内网连回家（零云端出网、5G `.waiting` 300ms 快切）、按成员扫码配对与 `StreamControl.identify` 自动切角色与记忆、脱敏本地审计台账 | 已完成实现与自动化回归，待 Mac mini + 多机真机验收（v0.4.5 / v0.5.x） |
| **多模态视觉、摄像头识图与离线唤醒** | `VisionRouter` 本地 VLM（`qwen3-vl`）优先、iPhone 拍照提问、通用 `go2rtc` / HA 4K 按需 `camera_look`（纯内存缩图零落盘 + 隐私开关双语义预检）、原生 Mac 麦克风 `MacWakeWordListener` | 已完成实现与自动化回归，待 Mac mini 真机验收（客厅 24h 误唤醒率待实机连续验收）（v0.4.7 / v0.5.x） |
| **家庭音箱高保真播报（口）** | 通用 HA `media_player.play_media` 播报（`speaker_announce`，支持 HomePod / AirPlay / Sonos / 小爱）、纯内存 `LANAudioBroadcaster`（`HEAD`/`GET`/`Range 206`、128-bit Token、25s TTL、仅 RFC1918/回环）、夜间确认与 `child`/`guest` 硬拦截 | 已完成实现与自动化回归，待 Mac mini 实机验收（v0.5.x） |
| **首次上手向导、体检与开源打包** | 设置页 6 项只读就绪度卡片、`Scripts/doctor.sh`、`Scripts/acceptance.sh`、`Scripts/package-dmg.sh`、GitHub Actions CI | 已完成实现与自动化回归，待 Mac mini 统一真机验收（v0.5.0） |

---

## 快速开始

> **构建要求**：macOS 端构建与测试需要完整的 **Xcode**（仅 Command Line Tools 无法构建 `Package.swift`）。请优先使用下方脚本，脚本会自动配置 `DEVELOPER_DIR` 并隔离测试目录（绝不触碰 `~/Library/Application Support/HomeJarvis` 真实数据）。

### 1. 运行纯只读环境体检

```sh
Scripts/doctor.sh
```

### 2. 构建并安装 Mac 中枢（+ 可选 iPhone 随身端）

```sh
# 构建并安装 /Applications/HomeJarvis.app（如仅构建不覆写，加 --build-only）
Scripts/build.sh

# 可选：构建并安装 iPhone 伴侣端
Scripts/install-phone.sh

# 可选：打包可分发 DMG
Scripts/package-dmg.sh --dry-run
Scripts/package-dmg.sh --version 0.5.0
```

### 3. 可选：部署 7×24 本地 AI 引擎栈（`Ollama` + `Whisper` + `Kokoro`）

```sh
# 预览仅绑定 127.0.0.1 的 LaunchAgents（--dry-run 零副作用）
Scripts/install-local-services.sh --dry-run
```

### 4. 运行自动化回归、基准横评与真机验收

```sh
# 全量 Swift + iPhone + Python 自动化回归测试
Scripts/check.sh
Scripts/phone.sh
python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py

# 使用本地 Ollama / llama-server 复现 Benchmark Suite v2
python3 Scripts/model_benchmark.py run local gemma4:12b --suite jarvis-v2 --reasoning-effort none
python3 Scripts/model_benchmark.py run local gemma4:12b --suite homecommand --scenario apartment --reasoning-effort none

# 在 Mac mini 上采集量化真机验收报告
Scripts/acceptance.sh
```

---

## 隐私与安全模型

- **`DataPolicy` 本地气隙闸门**：在 **Local** 模式下，策略层硬拦截所有公网云端 AI 请求——音频、画面、转写与设备状态均不出局域网；可选开启 Tailscale 加密私网连回家，仍保持零云端 AI 出网。
- **`ExecutionPolicy` 分级确认与编译期写入口**：
  - 常规可逆控家操作直接执行，并通过 Home Assistant 状态回读核验结果。
  - 高危动作——门锁、安防布撤防、总闸/Mac 关机、破坏性操作及夜间/全屋音箱广播——强制要求明确二次确认。
  - `child` / `guest` 角色实施硬能力隔离；所有 HA 写操作均经由编译期 `HomeResolvedStep` 令牌收敛。
- **纯内存媒体与零遥测**：
  - `camera_look` 全程在内存完成单帧解码与缩图（零落盘），并在抓拍前双语义校验 HA 摄像头隐私开关。
  - `speaker_announce` 通过临时 `NWListener` 以 128-bit 一次性 Token、25 秒 TTL 及严格 RFC1918/回环过滤提供内存 WAV 流。
  - 密钥隔离存储于 macOS Keychain；`AuditLogStore` 仅落盘脱敏审计日志且绝不保存原图 base64；应用零统计上报、零遥测。

---

## 文档导航

### 核心公开文档（中英双语）

| 文档 | 内容说明 |
| :--- | :--- |
| [**Docs/Architecture.zh-CN.md**](Docs/Architecture.zh-CN.md) ([English](Docs/Architecture.md)) | 整体五官技术架构、Mermaid 源码与 `DataPolicy` / `ExecutionPolicy` 安全边界 |
| [**Docs/BenchmarkReport.zh-CN.md**](Docs/BenchmarkReport.zh-CN.md) ([English](Docs/BenchmarkReport.md)) | 完整 Benchmark Suite v2（8 模型双榜横评）、失败审计、Build 15 真机语音基线与 MiniSkydive 对照 |
| [**Docs/ReproducibleEvaluation.zh-CN.md**](Docs/ReproducibleEvaluation.zh-CN.md) ([English](Docs/ReproducibleEvaluation.md)) | 可复现评测 CLI 命令、指标定义（`Pass@1` / `Pass^3` / `Critical`）与公开基准适配说明 |

### 参考文档与社区指南

| 文档 | 内容说明 |
| :--- | :--- |
| [**CONTRIBUTING.md**](CONTRIBUTING.md) | 工程原则、自动化校验流程、模型基准提交流程与隐私卫生红线 |
| [**SECURITY.md**](SECURITY.md) | 支持版本、漏洞私密上报渠道（GitHub Security Advisories）与安全架构摘要 |
| [**Docs/LocalTTSGuide.md**](Docs/LocalTTSGuide.md) | 本地中文 TTS 选型与 16 GiB Mac mini 低延迟调优指南（`Kokoro-FastAPI` / Apple TTS） |
| [**Docs/ProductMasterPlan.md**](Docs/ProductMasterPlan.md) | v0.3.1 → v0.5.0+ 产品全量规划与里程碑追踪 |
| [**Docs/archive/**](Docs/archive/)（历史归档） | 历史设计与内部验收文档：[LocalFirstRoadmap.md](Docs/archive/LocalFirstRoadmap.md)、[RealtimeArchitecture.md](Docs/archive/RealtimeArchitecture.md)、[AcceptanceChecklist.md](Docs/archive/AcceptanceChecklist.md) |

---

## 参与贡献与开源协议

欢迎提交 Issue、补充更多 Apple Silicon / 本地模型的 Benchmark Suite v2 复测数据或发起 Pull Request！详见 [**CONTRIBUTING.md**](CONTRIBUTING.md)（含 `Scripts/check.sh`、`python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py` 回归要求与隐私自查规范）。如发现安全或隐私漏洞，请按 [**SECURITY.md**](SECURITY.md) 通过私密通道上报，切勿在公开 Issue 中披露。

本项目以 **Apache License 2.0** 协议开源——详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
