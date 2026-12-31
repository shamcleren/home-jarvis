# OpenAI Realtime 实时语音与混合中枢架构设计

本文记录 `home-jarvis` 从 Apple 本地听写与系统播报（Build 13）升级至 **OpenAI Realtime API 原生实时语音 + Mac 本地执行中枢**（Build 14）的设计，以及 Build 15 的扩展。章节中的目标和验收项按当时的构建设计理解。

后续版本以[本地优先与开源路线图](LocalFirstRoadmap.md)为准。原生实时语音将作为可选路径保留，与本地语音流水线共用任务调度、记忆、工具权限和执行结果核验。

## 1. 升级目标与约束

重点解决实测中的三个核心问题：

1. **手机点击慢一拍**：消除按下瞬间的同步 `AVAudioSession`/`AVAudioEngine` 启动、每轮新建 TLS-PSK 连接以及 80ms 轮询泵音频带来的延迟，实现按下到首帧发送 **< 30ms**、无缝语音打断。
2. **语音识别差**：不再依赖 Apple 离线听写转文字再送 LLM；由 iPhone 采集 24kHz PCM 直推 OpenAI Realtime 模型直接听原声，并动态注入米家设备名与房间别名，同时开启输入转写用于界面气泡显示。
3. **交互机械不智能**：以原生 24kHz 流式语音输出取代系统 `AVSpeechSynthesizer`，支持自然中文口语、多轮追问、闲聊、打断与快慢工具分离执行。

**硬性约束**：
- **零第三方依赖**：仅使用原生 Swift、`Network`、`URLSessionWebSocketTask`、`AVFoundation`、`Security`。
- **升级免重扫配对**：复用现有局域网 TCP 8788 TLS-PSK 配对与钥匙串结构（`Pairing` / `PairingStore` / `local.homejarvis.mac.openai`），不破坏现有单次 `Request` 短连接以保证已有测试与降级路径兼容。

---

## 2. 前置实测结论（OpenAI Realtime GA 协议）

已使用本机 Mac 钥匙串中现有 OpenAI API Key 实测确认 GA WebSocket 协议细节（无需猜测）：

- **可用模型**：`gpt-realtime-2.1-mini`（默认）、`gpt-realtime-2.1`（可选）；输入转写模型 `gpt-4o-mini-transcribe`（`language: "zh"`）。
- **GA 握手方式**：`wss://api.openai.com/v1/realtime?model=<model>`，请求头仅需 `Authorization: Bearer <key>`，**不带**旧版 `OpenAI-Beta` 头。
- **GA `session.update` 结构**：

```json
{
  "type": "session.update",
  "session": {
    "type": "realtime",
    "output_modalities": ["audio"],
    "instructions": "<动态中文管家提示词 + 米家设备与房间别名>",
    "audio": {
      "input": {
        "format": { "type": "audio/pcm", "rate": 24000 },
        "transcription": { "model": "gpt-4o-mini-transcribe", "language": "zh" },
        "turn_detection": null
      },
      "output": {
        "format": { "type": "audio/pcm", "rate": 24000 },
        "voice": "marin"
      }
    },
    "tools": [ ... ],
    "tool_choice": "auto"
  }
}
```

- **实测事件与实现注意事项**：
  - 按住说话控制：`input_audio_buffer.append`（base64 24kHz Int16 PCM）→ 松手 `input_audio_buffer.commit` + `response.create` → 上滑取消 `input_audio_buffer.clear` → 打断 `response.cancel`（服务端返回 `response.done` 且 `status: "cancelled"`）。
  - 下行语音与字幕：`response.output_audio.delta`（24kHz PCM base64）、`response.output_audio.done`、`response.output_audio_transcript.delta` / `.done`。
  - 用户输入转写：`conversation.item.input_audio_transcription.delta` / `.completed`（**异步到达**，可能略晚于 `response.done`，需按 `item_id`/当前轮次更新气泡）。
  - 工具调用：`response.function_call_arguments.done`（`call_id`, `name`, `arguments`）。单次 `response` **可能同时输出**一句过渡语音（`phase: "commentary"`）和一个或多个 `function_call`，需在 `response.done` 时收集全部工具调用，逐个回填 `conversation.item.create`（`type: "function_call_output"`）后再发 `response.create`。
  - 用量统计：`response.done.response.usage` 包含 `input_tokens`、`output_tokens`、`total_tokens`、`input_token_details.{text_tokens, audio_tokens, cached_tokens}` 与 `output_token_details.{text_tokens, audio_tokens, reasoning_tokens}`。
  - 音色支持：`marin`（默认）、`cedar`、`alloy`、`coral`、`sage`、`shimmer`、`ash`、`verse`。
  - WebSocket 取消要点：`URLSessionWebSocketTask.receive()` 在 Swift `Task` 取消时不会自动解除阻塞，断开或超时时必须显式调用 `webSocketTask.cancel(...)`。

---

## 3. 总体架构

```mermaid
flowchart LR
  subgraph iPhone["iPhone 家庭遥控（前台预热）"]
    VE["VoiceEngine\n24kHz 采集门控 + AVAudioPlayerNode\n.voiceChat 硬件 AEC"]
    UI["RemoteViews\n低功耗 VoiceHalo + 真实电平声波\n流式字幕与工具标签"]
    PC["PersistentClient\n持久 TLS-PSK 双向帧流"]
    VE <--> PC
    UI <--> VE
    UI <--> PC
  end

  subgraph Mac["Mac 家庭助手中枢"]
    RM["Remote (TCP 8788 TLS-PSK)\n持久帧流 + 兼容旧短连接"]
    RH["RealtimeHub\n会话生命周期 / 闲置休眠 / 快慢路由"]
    RC["RealtimeSession\nGA WebSocket + 计费"]
    CT["Controller\n现有桌面 / 视觉 / 本地兜底"]
    RM <--> RH
    RH <--> RC
    RH <--> CT
  end

  subgraph CloudAndHome["云端与本地执行"]
    OAI["OpenAI Realtime GA\ngpt-realtime-2.1-mini / 2.1"]
    VIS["云端视觉 / 慢任务\ngpt-6.1-terra 等"]
    HA["Home Assistant / 米家"]
    MAC["Mac 媒体键 / Core Audio / AX 窗口"]
  end

  PC <-->|"20-40ms 原始 PCM + 控制/事件帧"| RM
  RC <-->|"wss://api.openai.com/v1/realtime"| OAI
  RH -->|"快工具同步执行"| HA
  RH -->|"快工具同步执行"| MAC
  CT -->|"慢任务异步执行"| VIS
  CT -->|"桌面自动化"| MAC
```

---

## 4. 分模块设计

### 4.1 局域网持久双向帧流协议（`Sources/JarvisLink/Link.swift`）

1. **握手升级与兼容**：
   - 复用现有 4 字节大端长度头 `Packet` 和 TLS-PSK 参数。
   - 保留原有 `Request` 短连接处理（`.ping` / `.audio` / `.live` / `.dictation` / `.text` / `.confirm` / `.cancel` / `.stop`），确保历史自动化测试和旧流程全部通过。
   - 新增 `Request.realtimeSession`：Mac 收到该首包后将该连接升级为**持久双向帧流**（移除 120s 固定超时，改为 20s 心跳保活，允许与旧短连接共存，断线自动重连并做指数退避）。
2. **二进制帧封装**：`[4-byte BigEndian Length][1-byte FrameKind][Payload]`
   - `0x01 audioUp`（iPhone → Mac）：24kHz 单声道 Int16 PCM 原始字节分片（20–40ms，即 960–1920 字节），零 JSON/Base64 开销。
   - `0x02 audioDown`（Mac → iPhone）：24kHz 单声道 Int16 PCM 原始字节分片，直推播放器队列。
   - `0x03 control`（iPhone → Mac，UTF-8 JSON `StreamControl`）：
     - `startTalk(turnID: UUID)`：按下开始收音（若 Mac 正在播报或生成，立即触发打断）。
     - `commitTalk(turnID: UUID)`：松手提交音频并生成回复。
     - `cancelTalk(turnID: UUID)`：上滑取消，清空服务端音频缓冲。
     - `interrupt`：主动停止当前播报/慢任务。
     - `textTurn(turnID: UUID, text: String)`：文字输入走当前会话或降级路径。
     - `confirm(id: UUID)` / `cancelPending(id: UUID)`：确认或取消待确认操作。
     - `ping`：心跳保活。
   - `0x04 event`（Mac → iPhone，UTF-8 JSON `StreamEvent`）：
     - `pong`
     - `ready(model: String, realtimeEnabled: Bool)`
     - `userTranscript(turnID: UUID, text: String, isFinal: Bool)`
     - `assistantTranscriptDelta(turnID: UUID, delta: String)`
     - `assistantAudioDone(turnID: UUID)`
     - `toolStatus(turnID: UUID, label: String, activity: JarvisActivity, completed: Bool, observing: String?)`
     - `turnDone(turnID: UUID, feedback: Feedback)`
     - `pending(id: UUID, summary: String)`
     - `phoneScene(name: String)`
     - `interrupted`
     - `error(message: String)`
3. **流式时间线（`Sources/JarvisLink/Timeline.swift`）**：
   - 新增按 `turnID` 增量更新方法：`beginTurn(id:request:)`、`updateUserTranscript(id:text:)`、`appendAssistantDelta(id:delta:)`、`recordToolStatus(id:label:activity:completed:observing:)`、`finishTurn(id:feedback:)`，兼容原有 `begin` / `update`。

### 4.2 iPhone 端零延迟音频与 UI（`Phone/`）

1. **前台预热引擎（新增 `Phone/VoiceEngine.swift`）**：
   - 使用独立串行后台队列 `audioQueue` 管理 `AVAudioSession` 和 `AVAudioEngine`，**绝不在 `@MainActor` 执行同步会话激活或引擎启停**。
   - App 进入 `.active` 后预热：
     - `AVAudioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])`（开启硬件回声消除）。
     - 挂载 `AVAudioPlayerNode` 到 `mainMixerNode`，格式固定为 24kHz 单声道 Float32（下行 Int16 PCM 零拷贝/线性转换后调度播放）。
     - 在 `inputNode` 安装 tap，经 `AVAudioConverter` 转为 24kHz 单声道 Int16 PCM，并启动引擎。
   - **采集门控（待机零静音流）**：tap 回调内通过锁检查 `isCapturing` 标志；待机时直接丢弃缓冲区、不发送任何数据。按下说话瞬间仅原子打开门控，20–40ms 分片通过回调直推 `PersistentClient`（移除旧的 80ms 轮询 `Task`），同时按 ~15–20Hz 节流输出归一化 RMS 电平。
   - **瞬时打断**：按下瞬间若正在播报，立刻在本地 `playerNode.stop()` + 清空待播队列 + 重置为 ready，然后向 Mac 发送 `control(.startTalk)` 触发 `response.cancel`。
   - **静音开关**：关闭播报时跳过调度 `audioDown` 缓冲区，继续展示流式字幕。
   - **后台释放**：进入 `.background` 时停止采集与播放、移除 tap、停止 `AVAudioEngine` 并停用 `AVAudioSession`；处理 `AVAudioSession.interruptionNotification` 与路由变更恢复。
2. **UI 降载与交互优化（`Phone/Remote.swift`、`Phone/RemoteViews.swift`）**：
   - `VoiceHalo`：待机时停止 24fps 16 环 180 顶点 `Canvas` 空转重绘（改为静态或极低开销呼吸），仅在录音/播报/连接验证时激活，并由真实音频电平 `level: Float` 驱动声波振幅。
   - `RemoteThread`：实时渲染流式用户转写与流式 Jarvis 字幕，工具执行过程以紧凑状态标签展示，右上角菜单与顶部提供实时语音静音切换。
   - 按住说话手势在 `onChanged` 首次触发即刻响应触觉反馈并打开采集门控，目标延迟 < 30ms。

### 4.3 OpenAI Realtime 实时语音大脑（`Sources/JarvisCore/RealtimeClient.swift` & `Usage.swift`）

1. **模型与音色定义**：
   - `RealtimeModel`：`.mini`（`gpt-realtime-2.1-mini`，默认）、`.full`（`gpt-realtime-2.1`）。
   - `RealtimeVoice`：`.marin`（默认）、`.cedar`、`.alloy`、`.coral`、`.sage`、`.shimmer`、`.ash`、`.verse`。
2. **`RealtimeSession` 生命周期与协议解析**：
   - 支持可注入的 `RealtimeTransport` 协议，便于单元测试覆盖所有事件解析、打断、休眠与工具回调。
   - 启动/重连时发送 `session.update`，携带最新动态 `instructions` 与工具 Schema。
   - **闲置休眠（90–120s，默认 105s）**：每次通话/文字轮次结束后启动闲置计时器，超时自动断开 WebSocket 释放连接；下次按住说话时自动重连并注入最近 4 轮精简文字摘要（仅纯文本 `user`/`assistant` 概要，不回放历史音频 token）。
   - **事件解析与用量计费**：
     - 完整解析 `session.created`、`session.updated`、`conversation.item.input_audio_transcription.delta/completed`、`response.output_audio.delta/done`、`response.output_audio_transcript.delta/done`、`response.function_call_arguments.done`、`response.done`、`error`。
     - 扩展 `UsageMeter` 支持记录 `RealtimeModel` 的 `inputText`、`inputAudio`、`inputCached`、`outputText`、`outputAudio` tokens，按对应单价估算费用并统一纳入 OpenAI 每日 Token 上限控制。

### 4.4 Mac 中枢混合工具执行（`Sources/HomeJarvis/RealtimeHub.swift` & `Controller.swift` & `BrainSettings.swift`）

1. **动态家庭语境与人设 Prompt**：
   - 每次建连/配置变更时，根据 `Controller.bindings`、`Controller.rooms`（卧室/主卧/房间、小房间/衣帽间映射）、`desktopEnabled`、`cloudVision` 动态生成 `instructions`。
   - 人设要求：自然、简短、口语化的中文家庭管家 Jarvis；不念技术实体 ID；支持多轮追问与自然闲聊；对不在清单中的设备诚实澄清、绝不猜测代换。
2. **快慢工具分离**：

| 工具名 | 类别 | 能力范围 | 执行方式 |
|---|---|---|---|
| `control_home` | 快工具 | 接收操作数组，**允许单句话同时查询与控制多个设备**（`status` / `on` / `off` / `brightness` / `scene`）；未知设备返回候选别名要求澄清；`iphone.*` 返回手机快捷指令提示 | 同步调用 `HomeHub`，核实状态后立即回填 JSON 给 Realtime |
| `media_control` | 快工具 | `play` / `pause` / `seek` / `next` / `previous` / `set_volume` / `adjust_volume` / `mute` / `unmute` / `status` | 同步调用 `Media` / `SystemAudio` 并立即回填结果 |
| `mac_control` | 快工具 | `open_app` 与 `MacAction`（左右分屏、全屏/退出全屏、最大化、居中、最小化/还原、切回上一应用、切标签、翻页、查前台应用等） | 同步调用 `Desktop` / `MacAction` 并立即回填结果 |
| `desktop_task` | 慢任务 / 视觉 | 腾讯视频搜片与播放（`tencent_play` / `tencent_search`）、屏幕解读（`inspect_screen`）、界面点击（`click_element`）、Orca 发消息（`orca_message`） | 立即返回 `{"status":"started"}` 让 Jarvis 先自然口头应答；后台异步调用现有 `Controller` + `gpt-6.1-terra` 视觉执行，完成后将结果注入 Realtime 会话播报并更新卡片 |

3. **设置面板与降级兜底**：
   - `BrainSettings.swift`：新增「实时语音大脑」开关、模型选择（默认 `gpt-realtime-2.1-mini`，可选 `gpt-realtime-2.1`）、音色选择、以及「试连实时语音」按钮（验证 GA WebSocket 握手与 `session.updated`）。
   - 文字输入：启用实时语音时可直走当前 `RealtimeSession`（或按配置走文本模式），断网或关闭实时语音时无缝降级至现有 `CloudBrain` / 本地 `Command` 与 `Intent` 兜底。
   - Mac 控制台和悬浮条同步实时对话记录与工具进度，Mac 端播放实时语音时遵守播报开关，不与 iPhone 重复叠加。

---

## 5. 改动文件清单

| 层级 | 文件 | 说明 |
|---|---|---|
| 通信与共享 | `Sources/JarvisLink/Link.swift` | 持久双向帧流协议（`StreamFrame` / `StreamControl` / `StreamEvent` / `PersistentClient` / `Remote` 持久会话） |
| 通信与共享 | `Sources/JarvisLink/Timeline.swift` | 流式转写、增量回复字幕与工具状态标签支持 |
| 核心引擎 | `Sources/JarvisCore/RealtimeClient.swift`（新增） | OpenAI Realtime GA WebSocket 客户端、协议解析、音频/工具事件流、休眠与测试抽象 |
| 用量计费 | `Sources/JarvisCore/Usage.swift` | Realtime 模型 audio/text/cached tokens 解析、费用估算与 OpenAI 每日限额接入 |
| Mac 中枢 | `Sources/HomeJarvis/RealtimeHub.swift`（新增） | 持久链路桥接、动态家庭语境 Prompt、快慢混合工具调度与闲置休眠管理 |
| Mac 集成 | `Sources/HomeJarvis/Controller.swift`、`BrainSettings.swift`、`App.swift`、`LiveCheck.swift` | 接入 `RealtimeHub`、实时语音配置与一键试连、新增实时端到端实测入口 |
| iPhone 端 | `Phone/VoiceEngine.swift`（新增）、`Phone/Remote.swift`、`Phone/RemoteViews.swift`、`Phone/JarvisRemote.xcodeproj/project.pbxproj` | 前台预热 24kHz 采集与流式播报引擎、持久连接、低功耗电平声波与流式对话 UI |
| 版本与测试 | `MacInfo.plist`、`Phone/Phone.xcconfig`、`Tests/JarvisCoreTests/LinkTests.swift`、`Tests/JarvisCoreTests/RealtimeProtocolTests.swift`（新增） | 版本升至 Build 14；覆盖持久链路、GA 协议解析、打断/超时休眠与工具回调自动化测试 |

---

## 6. 分阶段实施与验证 Checklist

- [x] **阶段 1 · 链路层**：实现 `JarvisLink` 持久双向帧流与 `Timeline` 流式更新，补充 `LinkTests.swift` 持久帧收发与断线重连测试，运行 `Scripts/check.sh` 保持全绿。
- [x] **阶段 2 · Realtime 客户端与计费**：实现 `RealtimeClient.swift` 与 `Usage.swift` 实时计费，新增 `RealtimeProtocolTests.swift`（覆盖 GA 握手、音频/字幕/工具解析、`response.cancel` 打断、闲置超时休眠与摘要重连、audio/text/cached 计费），运行 `Scripts/check.sh`。
- [x] **阶段 3 · Mac 中枢与设置**：实现 `RealtimeHub.swift`（动态米家语境、快慢工具混合执行含单句查询+控制、异步视觉任务结果回注），接入 `Controller` / `BrainSettings` / `App`，补充工具回调与安全澄清单测，运行 `Scripts/check.sh`。
- [x] **阶段 4 · iPhone 端低延迟音频与 UI**：实现 `Phone/VoiceEngine.swift`，接入 `Remote.swift` / `RemoteViews.swift` 与 `project.pbxproj`，版本升至 Build 14，运行 `Scripts/phone.sh` 确认模拟器与真机签名编译通过。
- [x] **阶段 5 · 实测与真机部署**：
  - 使用已签名 `HomeJarvis` 实测真实 OpenAI Realtime 语音链路、米家**只读**查询（不误开关家里灯光）与打断测试，测算按下到首帧发送延迟与松手到首包语音回复延迟及用量估算。
  - 运行 `Scripts/build.sh` 更新并重启 `/Applications/HomeJarvis.app`。
  - 运行 `Scripts/install-phone.sh` 通过局域网 Wi-Fi 编译安装 Build 14 到已配对 iPhone 真机，并回读确认 Mac 与 iPhone 双端版本号均为 Build 14。
  - 汇总改动、实测延迟和用量估算，本地提交待真机体验后再推送。

---

## 7. 业界方案对照与后续演进设计（Build 15+）

Build 14 完成后，`home-jarvis` 已跑通「纯 Swift 零依赖 + iPhone 硬件 AEC 24kHz 全双工 + OpenAI Realtime GA + 快慢混合工具执行」。结合业界同类开源方案（`OpenClaw`、`Home Assistant Assist` / `voicepe-realtime` / `ha-openai-realtime`、`xiaozhi-esp32`、`alexberardi/jarvis`、`Pipecat` / `LiveKit Agents`）的实践与验证经验，保留我们**轻量、原生、低延迟、中文米家深适配**的差异化优势，将以下四项经过验证的能力纳入 Build 15+ 演进路线：

| 演进方向 | 业界参考 | 结合本项目的核心定位 |
|---|---|---|
| **标准 MCP Client 扩展** | HA 官方 MCP Server、`ha-openai-realtime`、`xiaozhi`、`OpenClaw`、`LiveKit` | 保留现有 `control_home` 中文米家快路径，新增原生零依赖 MCP Client 挂载外部生态工具 |
| **长期记忆与家庭成员区分** | `voicepe-realtime`、`alexberardi/jarvis`、`OpenClaw` | 从“最近 4 轮休眠摘要”升级为本地分层持久记忆，支持按设备/声纹区分家庭成员偏好 |
| **离家远程可用（Tailnet）** | `OpenClaw`、`Bruce` | 不引入公网 WebRTC/TURN 媒体服，直接基于现有 TCP 8788 TLS-PSK 协议扩展 Tailscale 备选地址与弱网缓冲 |
| **客厅常驻硬件卫星麦** | `HA Voice PE`、`xiaozhi-esp32` | 绕开 iOS 后台收音限制，用自带本地唤醒词与 XMOS 降噪的硬件麦接入现有 `RealtimeHub` |

### 7.1 标准 MCP Client 扩展（快路径 + 生态扩展双轨）

- **保留快路径**：不把 Home Assistant 全部几百个实体无差别暴露给 Realtime 模型；高频灯光/开关/房间别名与多路灯聚合继续走现有 `control_home`（更省 token、更低延迟、防中文别名误触）。
- **新增原生 `MCPClient`（`Sources/JarvisCore/MCPClient.swift`）**：
  - 基于原生 `URLSession`（Streamable HTTP / SSE）与 `Process`（本地 stdio）实现 JSON-RPC 2.0，维持零第三方依赖。
  - 支持在 Mac 设置面板配置多个 MCP Server（如 Home Assistant 官方 MCP Server 补充空调/窗帘/传感器等长尾实体，以及日历、提醒、搜索、家庭 NAS 等外部服务）。
- **按需工具发现与安全控制**：
  - 避免上百个 MCP 工具 Schema 直接塞入 `session.update` 拖慢首包或浪费输入 token：支持将 MCP 工具按启用清单白名单注册，或通过统一 `mcp_call` / `mcp_search_tools` 元工具按需检索执行。
  - 所有未标注只读的外部写操作支持走现有 `StreamEvent.pending` 二次确认流程，并在 `UsageMeter` / 日志中记录耗时与状态。

### 7.2 长期记忆、成员画像与通用本机知识库安全挂载

- **本地分层持久记忆（`Sources/JarvisCore/MemoryStore.swift`）**：
  - 存储在 Mac 本机 `~/Library/Application Support/HomeJarvis/memory.json`（原子写入，不上传无关历史音频），分为 **家庭共享记忆**（设备习惯、家庭作息、常用偏好）与 **成员个人记忆**（按成员隔离）。
  - 向 Realtime 暴露轻量工具 `memory_manage`（`remember` / `search` / `forget` / `list`），支持语音口头记住、查询或遗忘。
  - `RealtimeHub` 在建连或休眠重连执行 `session.update` 时，将「最近 4 轮短期摘要 + 精简长期记忆摘要（严格限制字符预算）」拼入 `instructions`。
- **通用本机 Markdown / Obsidian 知识库安全挂载（`LocalKnowledgeVault`，默认关闭、零个人硬编码）**：
  - 面向所有用户的通用可选配置（Mac 设置面板 GUI 配置，存于本机 `UserDefaults`）：用户可自由选择任意本机 Markdown/Obsidian 根目录，显式配置「允许只读检索的相对子目录白名单」（留空则默认拒绝一切读取）和可选的「收件箱只追加目录」（留空则严格只读）。
  - 内置不可绕过的安全隔离层：符号链接与路径穿越 containment 校验，硬拦截 `.git`/`.obsidian`/`.ssh`/`credentials`/`secrets` 目录、`.key`/`.pem`/`.env`/`.kdbx` 密钥文件，以及包含 `credential_status: encrypted-body`、`jarvis_ignore: true` 或私钥头的笔记。
  - 未启用时完全不向 Realtime 注册 `vault_notes` 工具（零 Token 开销）。
- **家庭成员区分（两阶段演进）**：
  1. **设备与本机成员绑定（已实现）**：支持在 Mac 设置中配置本机成员名，并在 `Pairing` 中预留 `memberName` 字段，自动隔离个人与家庭共享记忆。
  2. **公共麦声纹识别（按需扩展）**：针对客厅公共卫星麦或多人共用场景，后续可在 Mac 本地增加轻量声纹比对。

### 7.3 离家远程可用（Tailscale / 多地址自动切换）

- **协议复用与零公网暴露**：继续沿用现有 TCP 8788 TLS-PSK 加密帧流，不开放家庭路由器公网端口，也不部署额外 WebRTC/TURN 中继服务。
- **双地址配对与自动切换（`Sources/JarvisLink/Link.swift`）**：
  - 扩展 `Pairing` 结构，在原有 `host`（家庭局域网 IP / Bonjour）之外增加可选 `remoteHost`（如 Mac mini 的 Tailscale IP 或 MagicDNS 域名）。
  - `PersistentClient` 建立长连接时优先探测局域网地址（短超时，例如 1.5s），不可达时自动切换至 `remoteHost`，并在网络切换（Wi-Fi ↔ 5G）时触发快速重连，顶部状态栏区分显示「局域网直连 / 远程穿透」。
- **广域网弱网适配**：
  - 远程模式下动态调整 `VoiceEngine` 上行分片（如 40ms–60ms）与下行播放抖动缓冲（约 80–120ms），兼顾 5G 抖动下的流畅度与打断响应；远程控制高风险操作（如解锁/离家大功率设备）强制要求 `pending` 确认。

### 7.4 客厅常驻远场语音入口（硬件卫星麦接入）

- **解决痛点**：iOS 在息屏与后台会挂起音频会话，手机适合“拿起来按住说话”；客厅“随时喊一声无需掏手机”的场景由低功耗硬件卫星麦承接。
- **推荐硬件形态**：
  - **Home Assistant Voice PE** 或基于 **ESP32-S3**（如小智/ESPHome 生态）的远场麦开发板：在硬件端完成本地离线唤醒词、XMOS 回声消除（AEC）与降噪。
- **统一中枢协议对接（`Sources/JarvisLink/Link.swift` & `RealtimeHub.swift`）**：
  - 在 Mac `Remote` 端开放轻量卫星接入适配器（支持局域网 WSS 或复用现有 TLS-PSK 帧流，兼容 16kHz 上行自动重采样至 24kHz、24kHz 下行按需重采样回硬件端）。
  - 硬件端检测到唤醒词后建立/激活会话流式推送音频，检测到“停一下”或物理按键时发送 `StreamControl.interrupt`；共享 Mac 中枢的米家设备别名、MCP 工具、长期记忆、慢任务异步回注与每日 OpenAI 预算上限。

### 7.5 后续阶段实施 Checklist（Build 15+）

- [x] **阶段 6 · 离家远程可用**：扩展 `Pairing` 支持可选 `remoteHost`（Tailnet / 域名），实现 `PersistentClient` 局域网优先自动回退远程、Mac 本机自动探测 Tailscale IPv4 与设置界面、手机端路线状态显示及单元测试验证。
- [x] **阶段 7 · 通用长期记忆与本机知识库安全挂载**：实现本地 `MemoryStore`（共享/个人隔离 + Token 预算限制）与通用 `LocalKnowledgeVault`（默认关闭、白名单目录校验、收件箱只追加、硬黑名单与 `encrypted-body` 拦截），集成 `memory_manage` / `vault_notes` 工具及 Mac 设置界面与单元测试。
- [x] **阶段 8 · 原生 MCP Client**：实现零依赖 `MCPClient`（Streamable HTTP/SSE + stdio）与 `MCPRegistry`（白名单 + 只读保护），集成 `mcp_tool` 按需工具发现/调用及 Mac 设置面板管理与单元测试。
- [x] **阶段 9 · 客厅硬件卫星麦音频适配层**：实现零依赖 16kHz ↔ 24kHz `SatelliteAudio` 重采样与 `SatelliteSessionAdapter` 协议桥接（`wake`/`audio`/`commit`/`cancel`/`interrupt`/`audioDown`），随时可接入 ESP32-S3 / HA Voice PE 硬件麦联调。

