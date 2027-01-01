# 本地中文 TTS 选型与 16 GiB Mac mini 接入指南

> 适用版本：Home Jarvis v0.4.6+ · 目标硬件：16 GiB 统一内存 Apple Silicon Mac mini（与本地 4B–8B 量化 LLM + 本地 ASR 共存）
>
> **数据口径声明**：本文档严格区分 **「Mac mini 已实测」** 与 **「待实机验证候选」**；未在本机完成压测的引擎仅标注官方架构定位与预设接入方式，绝不虚构实测延迟或内存数字。

---

## 一、16 GiB Mac mini 内存预算约束

在 16 GiB Apple Silicon Mac mini 上，Home Jarvis 全本地语音闭环需要同时常驻：

| 组件 | 典型常驻内存预算 | 说明 |
| :--- | :--- | :--- |
| macOS 系统 + HomeJarvis.app | ~3.5–4.5 GiB | 含桌面环境、菜单栏中枢与音频通道 |
| 本地 LLM（4B–8B 4-bit 量化） | ~4.5–6.5 GiB | 如 `llama-server` / Ollama 运行 7B/8B Q4 量化与 KV 缓存 |
| 本地 ASR（whisper-server 等） | ~0.8–1.5 GiB | 如 Whisper medium/large-v3-turbo 量化模型 |
| **本地 TTS 可用预算** | **≤ 1.0–2.0 GiB** | 超出后易触发 macOS 内存压缩或 swap，显著拉高首包延迟 |

因此，16 GiB 机型选择本地中文 TTS 时，需同时权衡 **常驻 RSS**、**首包流式延迟（TTFB）**、**中文口语自然度** 与 **OpenAI `/v1/audio/speech` 24 kHz PCM 协议兼容性**。

---

## 二、中文 TTS 引擎客观对比

| 引擎 / 方案 | 验证状态 | 许可协议 | 内存占用（RSS） | 首包流式延迟（TTFB） | 流式 24kHz PCM 能力 | 中文口语自然度与适用场景 |
| :--- | :---: | :---: | :--- | :--- | :---: | :--- |
| **Kokoro-82M（Kokoro-FastAPI）** | **Mac mini 已实测** | Apache-2.0 | **~600–880 MB**（已实测） | **~230–335 ms**（已实测） | 原生支持 `response_format: "pcm"` 流式输出 | 默认推荐：极低内存、首音极快、7×24 稳定；标准普通话清晰（女声 `zf_xiaoxiao` / 男声 `zm_yunxi`），略偏播音腔 |
| **CosyVoice2（0.5B 等，经 OpenAI 兼容桥接）** | **待实机验证候选** | Apache-2.0 | 待实机验证（视量化与推理后端而定） | 待实机验证 | 需通过本机 OpenAI `/v1/audio/speech` 兼容桥接输出 PCM/WAV | 拟人口语韵律与情感表现上限更高，适合追求自然家庭口语且内存有余量的场景 |
| **Qwen3-TTS / MLX-Audio（Apple Silicon 本地）** | **待实机验证候选** | 开源（以对应仓库与模型权重许可为准） | 待实机验证（取决于权重规模与 MLX 缓存） | 待实机验证 | 需通过本机 OpenAI 兼容音频接口输出 PCM/WAV | 面向 Apple Silicon MLX 原生加速的中文拟人语音候选，后续需在 16 GiB 机与 LLM 并行压测显存/内存峰值 |
| **Apple 本机系统语音（非 Siri 增强包）** | **原生内置兜底** | macOS 系统内置 | ~0 额外常驻服务（按需调用 `AVSpeechSynthesizer`） | 较低（本机直接合成） | 通过 `AVSpeechSynthesizer.write` 转 24 kHz PCM 回传 | 零部署零依赖兜底方案；**注意 macOS 对第三方签名 App 隐藏 Siri 音色**，未下载增强包时音质较机械 |

---

## 三、Home Jarvis 一键预设与接入说明

在 Mac 端打开「大脑设置 → 本地语音服务（ASR / TTS）→ 中文 TTS 预设」，可一键填充以下配置，并点击「测试播报」验证 24 kHz PCM 流式连通性：

### 1. Kokoro-FastAPI（默认推荐，Mac mini 已实测）

- **女声预设**：`Kokoro-FastAPI（标准普通话女声 zf_xiaoxiao）`
  - 服务地址：`http://127.0.0.1:8880/v1`
  - 模型名：`kokoro`
  - 音色名：`zf_xiaoxiao`
  - 输出格式：`pcm`（24 kHz mono Int16 LE）
- **男声预设**：`Kokoro-FastAPI（标准普通话男声 zm_yunxi）`
  - 仅将音色切换为 `zm_yunxi`，共用同一本机端口 `8880`。
- **配合全流式管道**：v0.4.6 起，兼容 LLM 通过原生 SSE 边吐字边经 `StreamingClauseBuffer` 切出首短语（约 10 字柔和停顿或句末标点），立刻送入 Kokoro 流式合成并向 iPhone 回传首包 24 kHz PCM，无需等整段回答生成完。

### 2. CosyVoice2 / 拟人口语中文（待实机验证候选）

- **预设模板**：
  - 服务地址：`http://127.0.0.1:8881/v1`（可按本机桥接端口调整）
  - 模型名：`cosyvoice2-0.5b`
  - 音色名：`zh_female_natural`（请替换为桥接服务实际暴露的音色 ID）
  - 输出格式：`pcm`（若桥接服务仅输出 WAV，也可在设置里切换或依赖 `OpenAICompatibleTTS` 自动识别 RIFF/WAV 头并重采样至 24 kHz）
- **接入要求**：服务需监听本机回环地址 `127.0.0.1`（满足 `DataPolicy.local` 硬闸门），实现标准 OpenAI `POST /v1/audio/speech`。

### 3. Qwen3-TTS / MLX-Audio（待实机验证候选）

- **预设模板**：
  - 服务地址：`http://127.0.0.1:8882/v1`
  - 模型名：`mlx-community/Qwen3-TTS`
  - 音色名：`zh_female_warm`
  - 输出格式：`pcm`
- **接入提醒**：在 16 GiB 机型上与 `llama-server` 同时运行时，建议观察 Activity Monitor 的内存压力与 swap 情况，确认不挤压本地 LLM 的 KV 缓存后再长期启用。

### 4. Apple 本机系统语音（零部署兜底）

- **系统限制说明**：macOS 会对第三方签名应用隐藏 Siri 高级音色，仅暴露系统基础/增强/优质语音包。
- **安装增强中文包步骤**：
  1. 打开 macOS「系统设置 → 辅助功能 → 朗读内容 → 系统声音」；
  2. 在「中文（中国大陆）」中下载带 **增强型（Enhanced）** 或 **优质（Premium）** 标记的非 Siri 普通话语音包（例如 Tingting 增强版）；
  3. 回到 Home Jarvis「大脑设置 → 中文 TTS 预设」，选择「Apple 本机系统语音（需安装非 Siri 增强包）」并点击「测试播报」。

---

## 四、安全与网络边界

- 在 `DataPolicy.local` 策略下，所有 TTS 请求均经过 `SpeechServiceEndpoint` 与 `DataPolicy` 实时校验，仅允许本机回环地址（以及显式勾选「允许局域网端点」时的 RFC1918 / `.local` 地址），严禁静默外连公网。
- 每次 iPhone 打断（`.interrupt` / 新 `.startTalk`）或取消（`.cancelTalk`）都会立即递增轮次代数，中止在途 LLM SSE 字节流与 TTS 合成流，确保 0 旧音频字节泄露。
