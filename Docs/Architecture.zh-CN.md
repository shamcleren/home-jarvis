# Home Jarvis 整体技术架构（本地优先 · 五官协同）

[English](Architecture.md) · **简体中文**

> 本文档面向开源社区，采用通用占位架构描述（不含任何私网 IP、个人设备名或凭据）。
> 相关设计文档：[基准评测报告](BenchmarkReport.zh-CN.md) · [可复现评测说明](ReproducibleEvaluation.zh-CN.md) · [本地中文 TTS 选型指南](LocalTTSGuide.md) · [产品全量总规划](ProductMasterPlan.md) · [本地优先路线图（归档）](archive/LocalFirstRoadmap.md) · [Realtime 实时语音架构（归档）](archive/RealtimeArchitecture.md)。

![Home Jarvis 系统架构图](assets/architecture.svg)

---

## 一、系统全景架构图

Home Jarvis 以 **Mac mini 中枢（纯原生 Swift 6，零第三方 Swift 依赖）** 为大脑与安全闸门，串联 **iPhone 随身终端**、**局域网 NAS / Home Assistant** 与 **通用音视频设备（IP Camera / go2rtc / AirPlay or HA Speaker）**，构成「耳听、脑想、眼看、口说、手控」完整家庭智能闭环：

```mermaid
flowchart TB
    subgraph Client["交互终端层（局域网 / 自建 Tailscale 加密内网）"]
        iPhone["iPhone Companion App\n24kHz 按住说 / 免按键 / 拍照提问 / 成员识别"]
        MacUI["Mac 控制台 / 菜单栏 / 离线唤醒词\nMacWakeWordListener (16kHz)"]
    end

    subgraph Hub["Mac mini 家庭中枢（HomeJarvis · 纯 Swift 6 零依赖）"]
        Link["JarvisLink\nTLS-PSK 持久化 24kHz 双向帧流"]
        Core["Controller + RealtimeHub + LocalVoicePipeline\n统一三入口调度（Local / Hybrid / Realtime）"]
        Policy["安全与隐私双闸门\nDataPolicy（出网硬拦截）+ ExecutionPolicy（角色/确认/编译期令牌）"]
        Brain["大脑层\n本地 LLM（Ollama / llama-server）\n+ 可选云端规划/实时语音"]
        Speech["本地语音引擎（127.0.0.1）\nwhisper-server ASR / Kokoro-FastAPI TTS\nApple 设备端听写与系统语音兜底"]
        Vision["VisionRouter 多模态视觉路由\n本地 VLM（qwen3-vl）优先 / 零落盘内存缩图"]
        Broadcaster["LANAudioBroadcaster\n临时内存 WAV（HEAD/GET/Range 206）\n128-bit Token · 25s TTL · 仅 RFC1918/回环"]
        Audit["AuditLogStore 本地脱敏审计台账\nMemoryStore / FamilyTimer / FamilyList"]
    end

    subgraph LAN["家庭局域网基础设施（LAN NAS / Home Server）"]
        HA["Home Assistant\n多平台智能家居中枢（REST + WebSocket）"]
        Go2RTC["go2rtc 通用流媒体网关\n按需单帧 JPEG 解码（4K HEVC → JPEG）"]
        NASFiles["已挂载只读影音/文档目录\nLibrarySearch（路径穿越/密钥硬拦截）"]
    end

    subgraph Devices["家庭感知与执行设备"]
        Cam["IP Camera（眼）\nRTSP / ONVIF / MIoT / HA Camera Proxy"]
        Speaker["AirPlay / HA Speaker（口）\nHomePod / 智能音箱（media_player.*）"]
        HomeDev["智能家电（手脚）\n灯光 / 开关 / 空调 / 窗帘 / 风扇 / 传感器 / 门锁安防"]
    end

    iPhone <-->|"TLS-PSK 24kHz PCM + 控制帧"| Link
    MacUI <--> Core
    Link <--> Core
    Core --> Policy
    Policy --> Brain
    Policy --> Speech
    Policy --> Vision
    Policy --> Broadcaster
    Core --> Audit

    Vision -->|"15s 超时按需抓拍\nGET /api/frame.jpeg"| Go2RTC
    Go2RTC -.->|"局域网拉流"| Cam
    Core -->|"HA 状态回读 / 服务调用 / 隐私开关预检"| HA
    HA --> HomeDev
    HA -->|"media_player.play_media\n(LAN WAV URL)"| Speaker
    Speaker -.->|"局域网 HEAD / GET / Range 206 拉流"| Broadcaster
    Core -->|"只读白名单检索"| NASFiles
```

---

## 二、「眼 / 口 / 手脚 / 耳」五官数据流图

```mermaid
sequenceDiagram
    autonumber
    participant User as 家庭成员（iPhone / Mac）
    participant Hub as Mac 中枢（ExecutionPolicy + DataPolicy）
    participant LocalAI as 本机推理与语音（127.0.0.1）
    participant HA as Home Assistant（LAN NAS）
    participant GW as go2rtc / IP Camera（眼）
    participant Spk as AirPlay / HA Speaker（口）

    Note over User,LocalAI: 【耳】语音采集与身份识别
    User->>Hub: 24kHz 语音流 / 16kHz 离线唤醒词 + 设备成员身份
    Hub->>LocalAI: whisper-server / Apple 听写 → 本地/混合规划

    Note over Hub,GW: 【眼】camera_look 按需单帧视觉（零常驻录像、零落盘）
    Hub->>Hub: 1) ExecutionPolicy 角色/隐私区校验，签发 CameraResolvedLook 令牌
    Hub->>Hub: 2) DataPolicy + 本地视觉就绪预检（Local 未配置 → 0 抓拍 0 外连）
    Hub->>HA: 3) 只读检查隐私/电源开关（遮蔽或休眠态 → 直接拒拍，绝不自动开镜）
    Hub->>GW: 4) 按需单帧抓拍（15s 超时 / 8MB 上限 / 禁重定向）
    GW-->>Hub: 原始帧 → Mac 端 ImageIO 纯内存缩图（≤1280px）
    Hub->>LocalAI: VisionRouter → 本地 VLM（Local 模式 0 外传）→ 脱敏审计（无 base64）

    Note over Hub,Spk: 【口】speaker_announce 高保真音箱播报（防吃字、零落盘）
    Hub->>Hub: 1) ExecutionPolicy 拦截 child/guest、否定句、>80字；夜间/全屋广播强制确认
    Hub->>LocalAI: 2) 复用 Kokoro / Apple TTS 合成 24kHz PCM
    Hub->>Hub: 3) 内存追加 0.35s 前后静音 + 88% 归一化 → WAV，启动临时 LAN 监听（25s TTL / 128-bit Token）
    Hub->>HA: 4) POST /api/services/media_player/play_media（announce 400/500 自动降级重试）
    Spk->>Hub: 5) 局域网 HEAD / GET / Range 206 拉取内存 WAV（硬拦截公网 IP）
    Spk-->>User: 高保真语音播报

    Note over Hub,HA: 【手脚】全品类家居与 Mac 控机
    Hub->>HA: 经编译期审批令牌（HomeResolvedStep）下发控制并轮询回读真实状态
    HA-->>Hub: 核实结果 → 脱敏写入 AuditLogStore
```

---

## 三、`DataPolicy` 与 `ExecutionPolicy` 安全隐私边界

### 3.1 `DataPolicy` 三级网络与数据出网边界

| 模式 | 语音与大脑推理 | 局域网服务（HA / go2rtc / 音箱） | 视觉图像（拍照 / 截屏 / 摄像头） | 离家远程连回家 |
| :--- | :--- | :--- | :--- | :--- |
| **本地 `local`（默认）** | 仅本机回环（`127.0.0.1`）与设备端规则，**硬拦截所有外部云端 AI** | 允许本机回环；RFC1918 私网 / `.local` 需显式授权；**硬拦截公网地址** | 仅允许本地视觉模型，**外网图片上传 = 0**；未配置本地视觉时 0 抓拍 | 可选开启自建 Tailscale 加密内网直连 Mac（仍 0 云端大模型出网） |
| **混合 `hybrid`** | 本地快路径优先，复杂规划按需调用云端文本模型（不传原生实时原声） | 允许局域网与 HTTPS 端点 | 遵循 `preferLocal` 优先本地视觉，按需回落已授权云端视觉并审计标注 `.cloud` | 允许配置远程备选地址 |
| **原生实时 `realtime`** | 允许云端全双工 24kHz Realtime 会话 | 允许局域网与 HTTPS 端点 | 同上，支持多入口统一路由 | 允许配置远程备选地址 |

### 3.2 `ExecutionPolicy` 编译期审批与权限分层

- **编译期不可绕过写入令牌**：
  - 家居设备写入强制要求 `HomeResolvedStep`（`internal init`）；
  - 摄像头按需抓拍强制要求 `CameraResolvedLook`（`internal init`）；
  - 音箱播报强制要求 `SpeakerResolvedAnnouncement`（`internal init`）。
  - 外部模块无法绕过 `ExecutionPolicy` 直接触发设备写入、摄像头抓拍或音箱播报。
- **多成员角色护栏（结合配对设备自动识别）**：
  - `owner` / `member`：可正常查询与控制日常设备、按需查看摄像头及白天单音箱播报；关键安全策略/成员管理/摄像头隐私区/默认播报音箱变更仅限 `owner`。
  - `child` / `guest`：默认硬拦截家居写操作、Mac 桌面与高危动作、截屏、隐私区摄像头看图以及全部音箱播报（防骚扰与误操作）。
- **高风险二次确认与防滥用红线**：
  - 门锁（`lock.*`）、安防（`alarm_control_panel.*`）、高危 Mac 系统动作、全屋多音箱广播及夜间静默时段（默认 `22:00–07:00`）音箱播报，即使在 `autonomous` 模式下也强制要求确认；
  - 否定/转述/引用句（「先别关」「别看」「他说让我播报」）在代码层硬抑制，产生 0 网络请求；
  - 单次音箱播报硬限 80 字、同音箱 5 秒冷却互斥；摄像头仅按需单帧，不做 24 小时录像，图片与播报 WAV 全程纯内存处理零落盘，审计台账自动脱敏所有 API Key、Bearer Token、`user:pass@` URL 凭据与 `data:image/...;base64,...`。

---

## 四、五官能力状态总览

| 五官 | 核心模块 | 支持形态 | 当前状态 |
| :---: | :--- | :--- | :--- |
| **耳（听觉）** | `LocalVoicePipeline` · `LocalSpeech` · `MacWakeWordListener` · `JarvisLink` | iPhone 24kHz 按住说/免按键、Mac 16kHz 离线唤醒词、whisper-server / Apple 设备端听写、Tailscale 远程穿透 | 核心链路已实现并通过全量自动化回归；Mac mini + iPhone 持续真机验收中 |
| **脑（规划与记忆）** | `CompatiblePlanning` · `CompatibleFastPath` · `CloudBrain` · `MemoryStore` · `AssistantConfig` | 确定性安全快路径、KV 前缀稳定、本地/云端 SSE 流式规划、共享/个人分层长期记忆、对话式配置管理 | 已实现并通过全量自动化回归 |
| **眼（视觉）** | `VisionRouter` · `CameraGateway`（`camera_look`） | iPhone 拍照提问、Mac 按需截屏识图、通用 `go2rtc` / HA Camera Proxy 4K 按需单帧抓拍 + 内存缩图 + 隐私开关双语义预检 | 已实现并通过全量自动化回归（含 4K 内存缩图与隐私遮蔽单测） |
| **口（表达与播报）** | `LocalSpeech`（Kokoro / Apple TTS） · `MacSpeech` · `LANAudioBroadcaster` · `HomeHub.announce`（`speaker_announce`） | iPhone 24kHz 流式回复、Mac 本机高质量本地 TTS 朗读、任意 HA `media_player.*`（HomePod / AirPlay / 智能音箱）高保真局域网 WAV 播报（支持 `HEAD`/`GET`/`Range 206` 与防吃字静音缓冲） | 已实现并通过全量自动化回归（含实网回环 Range 206 与权限/降级单测） |
| **手脚（执行）** | `HomeHub` · `HomeCatalog` · `MacControl` · `LibrarySearch` · `FamilyRoutines` · `MCPClient` | 全平台 HA 多品类控制（灯/开关/空调/窗帘/风扇/只读传感器/媒体播放器/门锁安防）、Mac 媒体与安全运维、只读 NAS 影音文档检索、家庭计时器/清单/简报/复合情景、原生 MCP 扩展 | 已实现并通过全量自动化回归 |
