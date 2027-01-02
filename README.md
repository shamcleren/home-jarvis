# Home Jarvis · 本地优先中文家庭 AI 助手

简体中文 | [English](README.en.md)

**Home Jarvis** 是一款纯原生 Swift 6（零第三方 Swift 依赖）、本地优先（Local-First）的中文家庭 AI 助手，面向 **Mac mini 家庭中枢 + iPhone 随身遥控 + 可选 NAS / Home Assistant 联动**。

项目以 **Apache-2.0** 协议开源（见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)）。

---

## 核心能力矩阵（v0.1 → v0.5.0）

| 能力域 | 核心特性 | 验证口径 |
| :--- | :--- | :--- |
| **本地优先语音闭环与数据边界** | `DataPolicy`（本地 Local / 混合 Hybrid / 原生实时 Realtime）硬拦截外连；OpenAI 兼容本地 LLM + whisper-server ASR + Kokoro-FastAPI TTS | **Mac mini + iPhone 已真机断网验证（v0.2 / v0.3）** |
| **本地语音快路径与流式播报** | 确定性安全快路径、KV 缓存前缀稳定、LLM SSE 边吐字边送 TTS 分句播报、中文音色预设 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.3.1 / v0.4.6） |
| **可配置管家权限与执行核验** | 统一 `ExecutionPolicy`、`HomeResolvedStep` 编译期写入口收敛、按 HA 实体域优先分级、默认自主执行（可切换每次确认）、执行后状态回读核验 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.0） |
| **拟人化人设与跨模型长期记忆** | 可配置中文管家称呼与风格、跨本地/云端共享长期记忆（共享/个人隔离）、控制台可视化增删改 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.2） |
| **Mac mini 运维与 NAS 只读检索** | 安全受控的 Mac 媒体/系统运维与本机/NAS 只读影音文档检索（白名单根目录、零写风险） | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.3） |
| **家庭日常工具与复合情景** | 家庭计时器、采购/待办清单、出门简报、自定义多步复合情景（如晚安/看电影） | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.4） |
| **7×24 自启、多成员角色与脱敏审计** | `launchd` 服务托管脚本、家长/成员/儿童/访客角色护栏、脱敏本地动作与隐私审计台账 | 已完成实现与 MBP 全量自动化回归，待 Mac mini 统一真机验收（v0.4.5） |
| **多模态视觉与离线唤醒词** | 本地/云端视觉路由（`VisionRouter` / `qwen3-vl`）+ iPhone 拍照提问 UI；`WakeWordEngine` 离线状态机与策略 | 多模态视觉已完成实现与自动化回归，待 Mac mini 真机验收；`WakeWordEngine` 仅完成状态机与单测，**尚未接入 Mac 真实麦克风输入**，暂不列入真机验收（v0.4.7） |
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

- **真机终验手册**：[Docs/AcceptanceChecklist.md](Docs/AcceptanceChecklist.md)（Mac mini + iPhone 升级与逐模块验收清单）
- **产品全量总规划**：[Docs/ProductMasterPlan.md](Docs/ProductMasterPlan.md)（v0.3.1 → v0.5.0 阶段状态与提交追踪）
- **可复现评测说明**：[Docs/ReproducibleEvaluation.md](Docs/ReproducibleEvaluation.md)（评测矩阵、脚本与口径）
- **历史评测报告**：[Docs/BenchmarkReport.md](Docs/BenchmarkReport.md)
- **架构与选型文档**：
  - [Docs/LocalFirstRoadmap.md](Docs/LocalFirstRoadmap.md)
  - [Docs/RealtimeArchitecture.md](Docs/RealtimeArchitecture.md)
  - [Docs/LocalTTSGuide.md](Docs/LocalTTSGuide.md)
