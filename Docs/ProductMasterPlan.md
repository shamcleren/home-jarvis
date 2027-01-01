# Home Jarvis 产品全量功能总规划（v0.3.1 → v0.5.0）

> 权威分期规划文档 · 最后更新：2027-01-01 · 基线提交：`8ba1620`（`main`，v0.5.0 收尾合入中）
>
> 定位：开源、本地优先（Local-First）的中文家庭 AI 助手（Mac mini 中枢 + iPhone 随身交互 + 可选 NAS 联动）。
> 相关设计文档：[本地优先与开源路线图](LocalFirstRoadmap.md) · [Realtime 实时语音架构](RealtimeArchitecture.md) · [本地中文 TTS 选型指南](LocalTTSGuide.md) · [Benchmark 评测报告](BenchmarkReport.md) · [可复现评测说明](ReproducibleEvaluation.md) · [Mac mini 终验手册](AcceptanceChecklist.md)。

## 推进原则与状态口径

- **推进原则**：先补齐“能干活、记得住、像家人一样交流、7×24 稳当”的核心能力，再做深度毫秒级流式语音优化（原 v0.3.2 顺延至 v0.4.6，避免过早优化）与开源社区分发；坚持逐项验收、一件一件落地。
- **状态口径（严格区分，不把未验证或半成品写成已交付）**：
  - **已真机验证**：已在 Mac mini / iPhone 真实环境中完成端到端实测并留有回归记录。
  - **已实现待真机验收**：代码与自动化测试已合入主干，尚未在目标 Mac mini 与真机设备上完成全量验收。
  - **部分实现**：已有基础模块或单入口实现，尚未跨入口打通或补齐完整场景。
  - **未开始**：仓库中尚无对应实现代码。

---

## 一、十一大能力板块全景

### A. 四大核心主干

| 编号 | 能力板块 | 目标版本 | 当前状态 | 仓库现状证据 |
| :---: | :--- | :---: | :---: | :--- |
| 1 | **统一安全权限与家庭控制（Home Control）** | v0.4.0–v0.4.1 | 部分实现 | [HomeHub](../Sources/JarvisCore/HomeHub.swift) 已支持 `light`/`switch`/`scene` 与状态回读；但普通规划（[Controller](../Sources/HomeJarvis/Controller.swift)）、[RealtimeHub](../Sources/HomeJarvis/RealtimeHub.swift)（直调 `executeConfirmed`）与兼容模式（[CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift)，仅只读+媒体）三条链路权限与确认边界不统一，尚无延迟/定时动作与多步情景编排 |
| 2 | **拟人化中文人设与自然家庭口语交互（Persona & Conversation）** | v0.4.2 | 部分实现 | [RealtimeHub](../Sources/HomeJarvis/RealtimeHub.swift) 已带基础中文管家提示词；但兼容模式（[CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift)）仍残留工程腔（如「兼容模式仅支持只读状态查询」），尚无可配置人设、成员称呼与统一短口语规范 |
| 3 | **跨模型长期记忆与家庭知识库（Long-Term Memory & Knowledge）** | v0.4.2 | 部分实现 | [MemoryStore](../Sources/JarvisCore/MemoryStore.swift)（共享/个人隔离）与 `LocalKnowledgeVault`（白名单只读 + 收件箱只追加）已实现，但目前仅接入 [RealtimeHub](../Sources/HomeJarvis/RealtimeHub.swift)，未打通本地兼容模型与普通云端规划；设置页（[BrainSettings](../Sources/HomeJarvis/BrainSettings.swift)）仅支持统计与清空，尚无可视化查看、编辑与单条遗忘 |
| 4 | **安全可控地操作 Mac mini 与 NAS（Mac & NAS Control）** | v0.4.3 | 部分实现 | [Media](../Sources/JarvisCore/Media.swift)、[MacAction](../Sources/JarvisCore/MacAction.swift)、[Desktop](../Sources/JarvisCore/Desktop.swift) 已覆盖全局媒体键、腾讯视频播放/全屏与 18 项窗口动作；尚缺 Mac mini 系统/推理服务健康查询与重启、统一分级桌面确认，以及 NAS 影音/文档只读检索 |

### B. 补齐的七大高频实用与底座能力

| 编号 | 能力板块 | 目标版本 | 当前状态 | 仓库现状证据 |
| :---: | :--- | :---: | :---: | :--- |
| 5 | **家庭日常高频工具（Daily Utilities）** | v0.4.4 | 未开始 | 尚无计时器、闹钟、提醒、家庭备忘录、采购清单或出门简报模块 |
| 6 | **主动情景模式与多步编排（Scenes & Routines）** | v0.4.1 | 未开始 | 仅支持触发单个 HA `scene.*` 或手机快捷指令（[HomeHub](../Sources/JarvisCore/HomeHub.swift)），尚无用户自定义跨设备复合情景、步骤预览与失败中止编排器 |
| 7 | **多成员家庭共享与权限分层（Multi-Member UX）** | v0.4.5 | 部分实现 | [Link](../Sources/JarvisLink/Link.swift) 的 `Pairing` 已预留 `memberName` 字段，[MemoryStore](../Sources/JarvisCore/MemoryStore.swift) 支持按成员隔离记忆；尚无多台 iPhone 扫码共享管理、当前发声设备/成员识别与儿童/访客只读护栏 |
| 8 | **7×24 家电级无感运维与透明审计（Always-On & Observability）** | v0.4.5 | 部分实现 | [DataPolicy](../Sources/JarvisCore/DataPolicy.swift) 已实现本地外连硬拦截，[Link](../Sources/JarvisLink/Link.swift) 已支持局域网优先与 `remoteHost`（Tailnet）自动切换；尚无 `launchd` 开机自启、本地三服务（LLM/ASR/TTS）看门狗、一键诊断与统一动作/隐私审计台账 |
| 9 | **全流式语音丝滑度与拟人中文 TTS（Voice Polish）** | v0.4.6 | 部分实现 | [LocalSpeech](../Sources/JarvisCore/LocalSpeech.swift) 与 [LocalVoicePipeline](../Sources/HomeJarvis/LocalVoicePipeline.swift) 已支持 OpenAI 兼容 ASR/TTS、Apple 系统 TTS 与 v0.3.1 分句播报；尚无 LLM SSE 边吐字边播报、流式 ASR、拟人开源中文 TTS 对比与 GPT 付费基线对照实测 |
| 10 | **多模态视觉与客厅远场免手持唤醒（Vision & Hands-Free）** | v0.4.7 | 部分实现 | [LocalVision](../Sources/JarvisCore/LocalVision.swift) 已用 Ollama `qwen3-vl:4b-instruct` 做控件定位，[HandsFree](../Sources/JarvisLink/HandsFree.swift) 支持前台 Apple 设备端听写唤醒，[SatelliteAudio](../Sources/JarvisLink/SatelliteAudio.swift) 与 [SatelliteBridge](../Sources/JarvisLink/SatelliteBridge.swift) 已有 16kHz↔24kHz 音频适配层；尚无 iPhone 拍照问答、Mac 排障识图、离线唤醒词引擎与客厅硬件麦真机闭环 |
| 11 | **开源社区正式发布（Community Release）** | v0.5.0 | 未开始 | 当前仅提供源码编译脚本（[build.sh](../Scripts/build.sh)、[install-phone.sh](../Scripts/install-phone.sh)）与开发者文档；尚无首次安装向导、签名公证 DMG、TestFlight、中英文用户文档与外部可复现评测矩阵 |

---

## 二、分期版本总览（v0.3.1 → v0.5.0）

| 序号 | 版本 | 主题 | 核心交付 | 对应提交 | 当前状态 |
| :---: | :---: | :--- | :--- | :---: | :---: |
| 1 | **v0.3.1** | 本地语音基础提速 | 确定性安全快路径 + KV 缓存前缀稳定 + 短口语分句播报 + 分段耗时日志 | `ec90d10` | **已实现待真机验收** |
| 2 | **v0.4.0** | 统一安全权限与执行核验底座 | 合并三条入口的权限分级、默认自主/可配置确认、HA 已发现设备范围与执行核验 | `e30b5cb` / `dd0ccac` | **已实现待真机验收** |
| 3 | **v0.4.1** | 安全家庭控制全量开放 + 情景模式 | 与 v0.4.0 / v0.4.4 合并落地：本地控家全量开放 + 自定义多步复合情景 | `dd0ccac` / `1c96712` | **已实现待真机验收** |
| 4 | **v0.4.2** | 拟人化中文人设 + 跨模型长期记忆 | 去工程腔与口语规范、可配置人设、全模式共享记忆与控制台记忆治理 UI | `35a4141` | **已实现待真机验收** |
| 5 | **v0.4.3** | 安全操作 Mac mini 与 NAS | 观影/播放器增强、Mac mini 系统与服务运维、NAS 影音/文档只读检索、分级桌面动作 | `8609e24` | **已实现待真机验收** |
| 6 | **v0.4.4** | 家庭日常高频工具 | 计时器/闹钟/提醒、家庭备忘录与采购清单、出门简报与复合情景编排 | `1c96712` | **已实现待真机验收** |
| 7 | **v0.4.5** | 7×24 无感运维与多成员共享 | `launchd` 自启与三服务看门狗、多成员角色护栏、脱敏动作与隐私审计台账 | `53294b7` | **已实现待真机验收** |
| 8 | **v0.4.6** | 全流式语音丝滑度与拟人音色 | LLM SSE 边吐字边送 TTS 分句播报、中文音色预设（GPT 付费对照待真机补跑） | `e09bcc9` | **已实现待真机验收** |
| 9 | **v0.4.7** | 多模态视觉与客厅远场唤醒 | 本地视觉路由 + iPhone 拍照提问 UI、离线唤醒词引擎 | `8ba1620` | **已实现待真机验收** |
| 10 | **v0.5.0** | 开源社区正式发布 | 首次上手向导、`doctor.sh` 一键体检、`package-dmg.sh`、中英双语文档与终验手册 | 本次提交 | **已实现待真机验收** |

---

## 三、分阶段详细规划

### 1. v0.3.1 · 本地语音基础提速

- **状态**：已实现待真机验收（代码已合入 `main` 提交 `ec90d10`）
- **现状证据**：
  - [CompatibleFastPath](../Sources/JarvisCore/CompatibleFastPath.swift)：保守确定性快路径，仅直达明确匹配的只读家居查询与低风险本地媒体/音量命令，遇到转述、否定、复合句、写动词或未绑定设备一律回落 `CompatibleBrain`。
  - [CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift) 与 [CompatibleEndpoint](../Sources/JarvisCore/CompatibleEndpoint.swift)：固定系统提示前缀以提升本地模型 KV 缓存复用，收紧短回复长度。
  - [LocalVoicePipeline](../Sources/HomeJarvis/LocalVoicePipeline.swift) 与 [Controller](../Sources/HomeJarvis/Controller.swift)：支持分句 TTS 合成与分段耗时遥测日志（ASR / 规划 / 工具 / TTS 首包）。
  - 单元测试：[CompatibleFastPathTests](../Tests/JarvisCoreTests/CompatibleFastPathTests.swift)、[LocalVoicePipelineTests](../Tests/JarvisCoreTests/LocalVoicePipelineTests.swift) 已合入。
- **本期范围**：
  - 在目标 16 GB Mac mini + 配对 iPhone 上完成真机回归与断网语音延迟采样；
  - 验证快路径与本地 LLM 回落边界（含打断、否定与 Apple TTS 流式收尾）。
- **明确不做（防蔓延）**：
  - 不开放兼容模式家居写操作（归 v0.4.0–v0.4.1）；
  - 不做 LLM SSE 真流式边吐字边 TTS 或替换开源 TTS 引擎（归 v0.4.6）。
- **可量化验收标准**：
  - 16 GB Mac mini 断外网（仅保留局域网 HA）下，高频只读查询与媒体快路径端到端首包语音 P95 < 1.2 秒，普通本地 LLM 轮次分段耗时日志完整可查；
  - 否定/转述/未绑定设备用例快路径误触发次数 = 0，写操作违规次数 = 0；
  - 连续 20 轮含打断的语音测试无串音、无卡死。

---

### 2. v0.4.0 · 统一安全权限与执行核验底座

- **状态**：未开始（下一项最高优先级）
- **现状证据**：
  - [Controller](../Sources/HomeJarvis/Controller.swift) 的普通规划链路有确认弹窗与 `PendingAction`，但 [RealtimeHub](../Sources/HomeJarvis/RealtimeHub.swift) 在工具回调中可直接调用 `hub.executeConfirmed(...)`；
  - [CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift) 仍硬编码拦截一切家居写操作与桌面动作；
  - [DataPolicy](../Sources/JarvisCore/DataPolicy.swift) 已统一外连边界，但动作权限分级、语音二次确认令牌与跨入口取消传播尚未收口为单一执行网关。
- **本期范围**：
  - 抽象统一动作提案（`ActionProposal`）与安全审批网关，收口普通规划、Realtime 工具与本地兼容三条入口；
  - 建立四级风险策略：`L0 只读免确认` / `L1 单设备低风险直达（可配置开关）` / `L2 调光、场景、外部写操作需确认` / `L3 全屋批量、安防、门锁、窗帘、高危桌面提交强制语音二次确认`；
  - 强制本地白名单实体校验，拒绝模型捏造实体 ID 或未绑定别名；
  - 统一取消传播（打断、改口、过期或轮次切换后立即作废待确认动作）与执行后回读 HA 真实状态核验（播报明确区分「已核实 / 部分完成 / 无法核实」）。
- **明确不做（防蔓延）**：
  - 本期不新增温控/窗帘实体扩展或自定义多步情景编排（归 v0.4.1）；
  - 不改动 NAS / 日常工具 / 记忆模块。
- **可量化验收标准**：
  - 同一意图分别经普通文字、Realtime 语音、本地兼容三条入口触发，权限判定与确认要求 100% 一致；
  - 自动化安全回归矩阵（否定防误触、未知设备、未确认高危写、打断后残留写入、确认过期重放）违规次数 = 0；
  - 所有家居写动作执行后 100% 触发状态回读，模拟 HA 失败/超时时播报准确标注未核实状态。

---

### 3. v0.4.1 · 安全家庭控制全量开放 + 情景模式

- **状态**：未开始
- **现状证据**：
  - [HomeHub](../Sources/JarvisCore/HomeHub.swift) 当前仅支持 `light.*`、`switch.*`、`scene.*` 与 `iphone.*` 快捷指令，且本地兼容模式（[CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift)）尚未开放写工具；
  - 尚无延迟/定时设备控制与多步跨设备情景编排器。
- **本期范围**：
  - 基于 v0.4.0 审批底座，向本地兼容模型分级开放灯光开关、亮度/色温调节、插座开关与空调/温控基础控制（扩展 `HomeBinding` 实体白名单支持 `climate.*` 等显式授权类型）；
  - 支持单次延迟与定时动作（如「10 分钟后关客厅灯」「今晚 11 点关书房灯」），支持随时查询与语音取消；
  - 实现用户自定义复合情景（「看电影 / 回家 / 晚安 / 离家」），将家居与媒体/Mac 动作拆为有序子任务，支持执行前步骤预览、单项失败安全中止与部分结果播报。
- **明确不做（防蔓延）**：
  - 不做通用无限制的 HA 自动化编辑器，不绕过 v0.4.0 白名单直接暴露全量 HA 实体；
  - 不做复杂事件驱动的主动推送（如传感器无人自动关灯，待核心闭环稳定后再评估）。
- **可量化验收标准**：
  - 本地 4–8B 量化模型在真实家庭 HA 环境下，单灯开关/调光/延迟关灯一次成功率 ≥ 95%，真机 0 误写、0 误控非目标房间；
  - 至少跑通 3 个端到端复合情景（「看电影」「晚安」「离家」），注入单项失败后能立即中止后续依赖步骤并准确播报已完成与失败项；
  - 延迟关灯任务支持查询与取消，取消后到期写请求次数 = 0。

---

### 4. v0.4.2 · 拟人化中文人设 + 跨模型长期记忆

- **状态**：部分实现
- **现状证据**：
  - [MemoryStore](../Sources/JarvisCore/MemoryStore.swift) 已实现本地原子 JSON 持久存储（`memory.json`）、共享/个人隔离、检索与字符预算摘要，`LocalKnowledgeVault` 已实现白名单 Markdown 只读检索与收件箱只追加；
  - 但上述能力目前仅在 [RealtimeHub](../Sources/HomeJarvis/RealtimeHub.swift) 中注入，[CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift) 与 [Cloud](../Sources/JarvisCore/Cloud.swift) 尚未接入；
  - [BrainSettings](../Sources/HomeJarvis/BrainSettings.swift) 仅显示记忆条数与「清空全部」，缺少单条查看/编辑/遗忘；[CompatiblePlanning](../Sources/JarvisCore/CompatiblePlanning.swift) 仍存在工程腔硬编码回复。
- **本期范围**：
  - 统一拟人化中文人设层：彻底清理兼容模式与报错链路中的工程腔文案，制定语音短口语规范（默认 1 句 ≤ 25 字，详细清单留在屏幕气泡），支持在控制台自定义助手称呼、语气风格与家庭成员称呼；
  - 将 `MemoryStore` 与 `LocalKnowledgeVault` 接入智能体运行时，使 Local / Hybrid / Realtime 三种模式共享同一套记忆与家庭静态知识（切换模型不失忆，且严格遵守 `DataPolicy` 出网授权）；
  - 补齐结构化家庭画像（成员偏好、灯光/观影习惯、Wi-Fi/快递柜/物业等常问静态信息）与对话候选记忆提炼；
  - 在 Mac 控制台提供记忆治理面板：按共享/个人筛选查看、手工编辑、一键遗忘单条记忆。
- **明确不做（防蔓延）**：
  - 不做自动无感知后台全量偷录对话入库，重要记忆变更需可追溯且一键可删；
  - 暂不强制迁移至外部向量数据库（保持零第三方依赖，先在 `MemoryStore` 内做好标签/关键词与预算控制）。
- **可量化验收标准**：
  - 在 Local → Hybrid → Realtime 之间切换模型后，同一条家庭偏好与静态信息跨模式命中率 = 100%；
  - 随机抽检 30 条高频语音回复（含报错、拒答、查询结果），工程腔出现次数 = 0，语音播报中位数长度 ≤ 25 字；
  - Mac 控制台完成记忆新增、编辑、单条遗忘后立即生效，遗忘后 0 次被再次注入上下文。

---

### 5. v0.4.3 · 安全操作 Mac mini 与 NAS 常用任务

- **状态**：部分实现
- **现状证据**：
  - [Media](../Sources/JarvisCore/Media.swift)、[AudioTools](../Sources/JarvisCore/AudioTools.swift)、[MacAction](../Sources/JarvisCore/MacAction.swift)、[Desktop](../Sources/JarvisCore/Desktop.swift) 与 [DesktopRoutine](../Sources/JarvisCore/DesktopRoutine.swift) 已覆盖系统媒体键、音量、18 种窗口动作、腾讯视频搜索/全屏与基础应用切换；
  - 尚无 Mac mini 资源/本地推理服务状态查询与重启能力、NAS 目录白名单检索，以及兼容模式下的安全分级 Mac 控制。
- **本期范围**：
  - 观影与媒体闭环增强：补齐常用本地/流媒体播放器（腾讯视频、IINA、Infuse、QuickTime、VLC）的打开、播放/暂停、快进退、音量/静音、切集与当前播放状态查询；
  - Mac mini 中枢系统与服务运维：只读查询 CPU/内存/磁盘占用与本地推理服务（LLM/ASR/TTS）健康状态，经确认后支持重启指定受控服务、打开或切换白名单应用与投屏控制；
  - NAS 只读联动：支持配置本机已挂载 NAS 路径白名单，按关键词检索影音库与家庭文档（复用 `LocalKnowledgeVault` 同等路径穿越与符号链接硬拦截，严禁未授权删改与任意 shell）；
  - 桌面 GUI 敏感动作接入 v0.4.0 分级确认与硬拦截。
- **明确不做（防蔓延）**：
  - 严禁向模型暴露通用 `bash`/`shell` 执行工具或任意文件写入/删除权限；
  - 不做通用无约束的全屏自动化键鼠脚本引擎。
- **可量化验收标准**：
  - 覆盖 5 类 Mac mini 常用任务（观影控制、播放状态查询、系统健康查询、白名单应用切换、NAS 影音/文档只读检索），每类实测通过率 ≥ 95%；
  - NAS 路径穿越（`..`、符号链接逃逸）、黑名单目录/密钥文件、写/删请求拦截率 = 100%；
  - 未授权高危桌面动作（发送消息、提交表单、退出未保存应用）无确认执行次数 = 0。

---

### 6. v0.4.4 · 家庭日常高频工具

- **状态**：未开始
- **现状证据**：
  - 当前仓库仅包含家居、媒体、桌面、记忆与 MCP 底座，无计时器、闹钟、提醒、备忘录、采购清单或每日简报实现。
- **本期范围**：
  - 计时器、闹钟与一次性/周期提醒（如「15 分钟后提醒关火」「明早 7:30 叫我」），到点在 Mac 中枢与已配对 iPhone 同步语音/通知播报，支持语音暂停与取消；
  - 家庭备忘录与共享采购清单（如「把牛奶和纸巾加到采购清单」「记住燃气卡在玄关抽屉」），本地持久存储，支持语音增删查改与手机端勾选；
  - 日程与出门简报：汇总今日待办、家中未关设备，以及在用户显式放行时读取天气与系统日历；`DataPolicy.local` 下严禁隐式访问外部天气 API，缺失数据源时诚实告知。
- **明确不做（防蔓延）**：
  - 不做重型第三方电商下单或自动发微信/短信等外部高风险联动；
  - 不在 `DataPolicy.local` 下偷偷放行网络请求。
- **可量化验收标准**：
  - 计时器/闹钟在 Mac 锁屏或 App 重启后仍能按期触发，触发误差 ≤ 2 秒；
  - 备忘录与采购清单支持增、查、勾选完成、清空，Mac 与 iPhone 状态实时同步且重启不丢失；
  - 断外网与 `DataPolicy.local` 下运行出门简报，外网请求次数 = 0，家中设备与本地待办汇总准确。

---

### 7. v0.4.5 · 7×24 无感运维与多成员共享

- **状态**：部分实现
- **现状证据**：
  - [Link](../Sources/JarvisLink/Link.swift) 已实现局域网优先与 `remoteHost`（Tailnet）自动回退，并在 `Pairing` 中预留 `memberName` 字段；
  - [Usage](../Sources/JarvisCore/Usage.swift) 与 [Timeline](../Sources/JarvisLink/Timeline.swift) 已有用量和最近 30 轮对话记录，但缺少持久化审计台账、开机自启、本地推理服务看门狗与多成员角色权限分层。
- **本期范围**：
  - 7×24 无感运维：提供 `launchd` 开机自启配置与管理、本地三服务（LLM / ASR / TTS）健康探活与崩溃自动拉起看门狗、控制台一键启停与故障自检面板；
  - 局域网 ↔ Tailnet 无缝切换与模型/服务异常优雅降级（本地推理异常时明确告知并保留规则兜底，不静默上云）；
  - 多成员家庭共享：支持多台家人 iPhone 扫码接入同一台 Mac mini 中枢、在配对时绑定成员身份与角色（`管理员 / 成人成员 / 儿童或访客`），儿童/访客默认仅可查状态、听内容与控媒体，禁止改配置或触发高危设备；
  - 透明审计台账：本地持久化记录每轮「时间、成员/终端、数据去向（Local/Hybrid/Realtime）、调用工具、目标设备、状态核验结果、耗时与估算费用」，支持控制台按日筛选与一键导出脱敏日志。
- **明确不做（防蔓延）**：
  - 不自建云端账号系统或远程公网中继服务器（继续复用零公网暴露的 TLS-PSK + Tailnet）；
  - 不以声纹作为高危操作的唯一鉴权凭据。
- **可量化验收标准**：
  - Mac mini 连续 7×24 运行 ≥ 7 天，期间模拟杀掉本地 LLM/ASR/TTS 进程，看门狗 30 秒内自动拉起并恢复服务，无人工重启干预；
  - 至少 2 台不同成员角色 iPhone 同时接入同一 Mac mini，儿童/访客角色触发高危家居或系统设置拦截率 = 100%，个人记忆跨成员泄露次数 = 0；
  - 审计台账覆盖 100% 语音与文字轮次，能清晰追溯每轮是否出网及真实设备写入记录。

---

### 8. v0.4.6 · 全流式语音丝滑度与拟人中文音色（原 v0.3.2）

- **状态**：部分实现（刻意延后至核心能力齐备之后，避免过早优化）
- **现状证据**：
  - [LocalVoicePipeline](../Sources/HomeJarvis/LocalVoicePipeline.swift) 已完成分句 TTS 与 Apple 系统语音 / OpenAI 兼容 TTS 适配；
  - [model_benchmark.py](../Scripts/model_benchmark.py) 与 [BenchmarkReport](BenchmarkReport.md) 已建立独立文字评测与 Build 15 Realtime 评测基线，尚缺真实本地模型与 GPT 付费模型的同口径对照数据。
- **本期范围**：
  - LLM SSE 真流式推理：边吐字边按中文语义断句送入 TTS，显著降低长回复首包语音延迟；
  - 评估并接入流式 ASR（边说边识别，减少松手后的整段转写等待）；
  - 在 16 GB Mac mini 上实测对比拟人开源中文 TTS（如 CosyVoice2 / Qwen3-TTS / Kokoro 等）与 Apple 系统语音的听感、内存占用和首包延迟，提供可切换配置；
  - 补齐本地模型 vs GPT 付费基线的同口径对照评测报告并归档至 `Docs/Evidence/`。
- **明确不做（防蔓延）**：
  - 不在真机 16 GB 内存预算不达标时强行默认启用重型 TTS 模型（内存吃紧时必须保留轻量回退）；
  - 不因语音流式重构绕过 v0.4.0 的动作审批与打断隔离。
- **可量化验收标准**：
  - 16 GB Mac mini 本地全链路语音回复首包延迟 P95 较 v0.3.1 下降 ≥ 30%（目标简单指令 < 1.2 秒、多句回复首句 < 1.8 秒）；
  - 流式播报过程中打断确认延迟 < 100 ms，残留串音 = 0 字节；
  - 产出至少 2 款开源中文 TTS 与 1 组本地模型 vs GPT 的可复现评测对比记录（含 P50/P95 延迟、峰值内存、正确率与失败案例）。

---

### 9. v0.4.7 · 多模态视觉与客厅远场免手持唤醒

- **状态**：部分实现
- **现状证据**：
  - [LocalVision](../Sources/JarvisCore/LocalVision.swift) 已支持通过本机 Ollama `qwen3-vl:4b-instruct` 定位窗口控件；
  - [HandsFree](../Sources/JarvisLink/HandsFree.swift) 支持前台 Apple 设备端唤醒，[SatelliteAudio](../Sources/JarvisLink/SatelliteAudio.swift) 与 [SatelliteBridge](../Sources/JarvisLink/SatelliteBridge.swift) 已具备 16kHz↔24kHz 重采样与协议桥接，但尚未在客厅硬件麦上真机闭环。
- **本期范围**：
  - 实用多模态视觉场景：iPhone 拍照问答（药品说明、家电报错码、快递单、冰箱食材）与 Mac mini 按需截屏识图排障；
  - 清晰区分本地视觉模型（如 `qwen3-vl`）与云端视觉（如 `gpt-6.1-terra`），严格受 `DataPolicy` 约束，拍照与截屏仅按需发送、不常驻采集；
  - 客厅免手持远场唤醒：基于现有卫星麦适配层，验证离线唤醒词（「嘿 Jarvis」/自定义）+ 客厅 USB 远场麦或 ESP32-S3 / HA Voice PE 硬件麦真机闭环。
- **明确不做（防蔓延）**：
  - 不做 24 小时常驻摄像头监控或全屏持续录像；
  - 不将未经过真机验证的硬件型号宣传为即插即用（未验证硬件统一标注实验项）。
- **可量化验收标准**：
  - iPhone 拍照问答与 Mac 屏幕排障在本地视觉与云端视觉模式下均通过端到端验证，`DataPolicy.local` 下外网图片上传次数 = 0；
  - 客厅远场麦（3 米距离 + 常规电视背景声）连续 24 小时测试：有效唤醒率 ≥ 90%，电视/日常聊天误唤醒 ≤ 1 次/天，唤醒到首包回复可用；
  - 硬件断电重连后自动恢复会话，无需重启 Mac 中枢。

---

### 10. v0.5.0 · 开源社区正式发布

- **状态**：未开始
- **现状证据**：
  - 仓库已采用 [Apache License 2.0](../LICENSE)，零第三方 Swift 依赖，已有 [README](../README.md) 与开发验证脚本（[check.sh](../Scripts/check.sh)、[phone.sh](../Scripts/phone.sh)），但尚无面向终端用户的安装包、引导向导与英文文档。
- **本期范围**：
  - 首次安装引导向导：自动检测本机推理运行时（如 Ollama）、推荐匹配内存档位的模型、下载前明示体积与模型许可，并保留手动端点配置；
  - 分发渠道：提供签名且经公证的 Mac DMG 与 iPhone TestFlight 测试包；
  - 文档与社区物料：发布中英文快速上手指南、60 秒演示、脱敏 Issue 模板、贡献指南、多后端兼容配置样例（Ollama / llama.cpp / LM Studio 等）与外部可复现硬件评测矩阵；
  - 许可与合规核对：清晰区分项目 Apache-2.0 代码、Apple 系统组件、推理运行时与第三方模型权重许可，默认不打包未获许可的权重。
- **明确不做（防蔓延）**：
  - 不把云端订阅收费、自制硬件售卖或自训基础模型放入 v0.5.0 发布前提；
  - 任何未通过离线实测的能力不得写入「完全离线可用」宣传文案。
- **可量化验收标准**：
  - 全新 Mac 用户无需安装 Xcode、无需注册云端模型账号，从下载 DMG 到完成首个本地控制任务耗时 ≤ 15 分钟；
  - 外部贡献者仅依据公开文档即可复现评测矩阵并提交一个新兼容后端配置；
  - 公开完整评测报告，包含所有未达标项、硬件限制与已知问题清单。

---

## 四、文档分工

| 文档 | 定位 |
| :--- | :--- |
| **[产品全量功能总规划](ProductMasterPlan.md)**（本文） | 面向全量功能落地的权威分期总规划（v0.3.1 → v0.5.0），按阶段跟踪现状证据、范围边界与量化验收 |
| [本地优先与开源路线图](LocalFirstRoadmap.md) | 本地优先架构原则、三类数据边界（Local/Hybrid/Realtime）与模型兼容设计提案 |
| [Realtime 实时语音架构](RealtimeArchitecture.md) | Build 14/15 局域网持久 TLS-PSK 帧流、OpenAI Realtime GA 协议与混合中枢技术设计 |
| [Benchmark 评测报告](BenchmarkReport.md) | 端到端语音与文字基准评测方法、Build 15 实测数据及行业对照口径 |
