# Home Jarvis · 本地优先中文家庭 AI 助手

简体中文 | [English](README.en.md)

**Home Jarvis** 是一款纯原生 Swift 6（零第三方 Swift 依赖）、本地优先（Local-First）的中文家庭 AI 助手，面向 **Mac mini 家庭中枢 + iPhone 随身遥控 + 可选 NAS / Home Assistant 联动**。

项目以 **Apache-2.0** 协议开源（见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)）。

---

## 系统架构全景

![Home Jarvis Architecture](Docs/assets/architecture.svg)

> 完整五官数据流、Mermaid 源码与 `DataPolicy` / `ExecutionPolicy` 安全隐私边界见 [Docs/Architecture.md](Docs/Architecture.md)。

---

## 核心能力矩阵（v0.1 → v0.5.0）

| 能力域 | 核心特性 | 验证口径 |
| :--- | :--- | :--- |
| **本地优先语音闭环与数据边界** | `DataPolicy`（本地 Local / 混合 Hybrid / 原生实时 Realtime）硬拦截外连；OpenAI 兼容本地 LLM + whisper-server ASR + Kokoro-FastAPI TTS | **Mac mini + iPhone 已真机断网验证（v0.2 / v0.3）** |
| **本地语音快路径与流式播报** | 确定性安全快路径（含空调/窗帘/风扇/温湿度）、KV 缓存前缀稳定、Local + Hybrid 云端 SSE 边吐字边送本地 TTS、iPhone 免按键统一 24kHz 语音链路、Mac 本机优先高质量本地 TTS 朗读 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.3.1 / v0.4.6 / v0.5.x） |
| **可配置管家权限与 HA 全品类控制** | 统一 `ExecutionPolicy`、`HomeResolvedStep` 编译期写入口收敛；全平台 HA 自动发现（米家/Aqara/HomeKit/Zigbee2MQTT/Matter/Hue 等），支持灯光/开关/空调/窗帘/风扇/只读传感器/媒体播放器，门锁与安防强制二次确认 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.0 / v0.5.x） |
| **拟人化人设与跨模型长期记忆** | 可配置中文管家称呼与风格、跨本地/云端共享长期记忆（共享/个人隔离）、控制台可视化增删改 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.2） |
| **Mac mini 运维与 NAS 只读检索** | 安全受控的 Mac 媒体/系统运维与本机/NAS 只读影音文档检索（白名单根目录、零写风险） | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.3） |
| **家庭日常工具与复合情景** | 家庭计时器、采购/待办清单、出门简报、自定义多步复合情景（如晚安/看电影） | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.4） |
| **7×24 自启、Tailscale 远程、多成员识别与审计** | `launchd` 服务托管、Local 模式独立放行 Tailscale 加密内网连回家（含 5G `.waiting` 300ms 快切，零云端出网）、按成员扫码配对与 `StreamControl.identify` 自动切角色与记忆、脱敏本地审计台账 | 已完成实现与 MBP 全量自动化回归，待 Mac mini + 多机真机验收（v0.4.5 / v0.5.x） |
| **多模态视觉、摄像头按需识图与离线唤醒词** | 本地/云端视觉路由（`VisionRouter` / `qwen3-vl`）、iPhone 拍照提问、通用 `go2rtc` / HA 4K 摄像头按需单帧识图（`camera_look`，内存缩图零落盘 + 隐私开关双语义预检）；`MacWakeWordListener` 接入原生 Mac 麦克风离线唤醒 | 已完成实现与自动化回归，待 Mac mini 真机验收（客厅 24 小时误唤醒率仍待实机连续验收）（v0.4.7 / v0.5.x） |
| **家庭音箱高保真播报（口）** | 通用 HA `media_player.play_media` 播报（`speaker_announce`，支持 HomePod / AirPlay / 小爱等全平台音箱）；纯内存 `LANAudioBroadcaster`（`HEAD`/`GET`/`Range 206`、128-bit Token、25s TTL、仅 RFC1918/回环）、前后 0.35s 静音与归一化、夜间/全屋广播二次确认与 `child`/`guest` 硬拦截 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 实机验收（v0.5.x） |
| **首次上手向导、一键体检与开源打包** | 设置页 6 项只读就绪度向导、`Scripts/doctor.sh` 纯只读体检、`Scripts/acceptance.sh` 真机量化验收采集、`Scripts/package-dmg.sh` DMG 打包、GitHub Actions CI | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.5.0） |

---

## 快速开始

> **环境要求**：构建与测试需要安装完整的 **Xcode**（仅安装 Command Line Tools 直接运行 `swift build` / `swift test` 会失败）。请优先使用仓库内的 `Scripts/build.sh` 与 `Scripts/check.sh`，脚本会自动设置 `DEVELOPER_DIR` 并隔离测试数据目录（不会触碰 `~/Library/Application Support/HomeJarvis` 中的真实家庭数据）。

### 1. 环境体检（纯只读、零副作用）

```sh
Scripts/doctor.sh
```

### 2. 构建并安装 macOS 中枢端

```sh
Scripts/build.sh
```

如需仅构建不覆写 `/Applications/HomeJarvis.app`：

```sh
Scripts/build.sh --build-only
```

### 3. 安装 iPhone 随身遥控端（可选）

```sh
Scripts/install-phone.sh
```

### 4. 可选：打包可分发 DMG

```sh
Scripts/package-dmg.sh --dry-run
Scripts/package-dmg.sh --version 0.5.0
```

### 5. 运行全量自动化回归测试

```sh
Scripts/check.sh
Scripts/phone.sh
python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py
```

### 6. 在 Mac mini 上运行真机量化验收采集

```sh
# 体检 + 全量回归 + 从统一日志与审计台账汇总最近 2 小时量化门槛报告
Scripts/acceptance.sh

# 完成人工真机用例后仅汇总纯本地模式指标（输出到 Docs/Evidence/acceptance-<时间戳>/）
Scripts/acceptance.sh --report-only --window 2h --expect-local
```

---

## 文档导航

- **整体技术架构（五官全景图）**：[Docs/Architecture.md](Docs/Architecture.md)（Mermaid 全景图、眼/口/手脚/耳数据流与安全隐私边界）
- **真机终验手册**：[Docs/AcceptanceChecklist.md](Docs/AcceptanceChecklist.md)（Mac mini + iPhone 升级与逐模块验收清单）
- **产品全量总规划**：[Docs/ProductMasterPlan.md](Docs/ProductMasterPlan.md)（v0.3.1 → v0.5.0 阶段状态与提交追踪）
- **可复现评测说明**：[Docs/ReproducibleEvaluation.md](Docs/ReproducibleEvaluation.md)（评测矩阵、脚本与口径）
- **历史评测报告**：[Docs/BenchmarkReport.md](Docs/BenchmarkReport.md)
- **架构与选型文档**：
  - [Docs/LocalFirstRoadmap.md](Docs/LocalFirstRoadmap.md)
  - [Docs/RealtimeArchitecture.md](Docs/RealtimeArchitecture.md)
  - [Docs/LocalTTSGuide.md](Docs/LocalTTSGuide.md)
