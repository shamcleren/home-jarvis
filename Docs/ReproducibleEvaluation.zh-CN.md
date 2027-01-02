# Home Jarvis · 开源可复现评测说明（Reproducible Evaluation）

[English](ReproducibleEvaluation.md) · **简体中文**

本文档面向开源社区，提供不依赖任何个人家居环境或隐私配置的可复现评测方法、公开基准对接、多提供商模型矩阵、指标口径及当前实测基线。

---

## 1. 评测脚本与运行环境

- **独立文字与全工具评测脚本**：[Scripts/model_benchmark.py](../Scripts/model_benchmark.py)（严格仅依赖 Python 3.9+ 标准库，零第三方依赖，不读取个人配置、不连接 Home Assistant、不执行真实写动作）
- **脚本单测**：`python3 -m unittest Tests/test_model_benchmark.py`（全离线、零网络请求、零真实 API 调用）
- **端到端实时语音评测脚本**：[Scripts/benchmark.sh](../Scripts/benchmark.sh)（需在已部署 Mac mini 中枢的局域网只读环境运行，详见 [Docs/BenchmarkReport.zh-CN.md](BenchmarkReport.zh-CN.md)）

### 支持的评测套件（`--suite`）

| 套件 | 说明 | 题量 | 判分方式 |
|---|---|---:|---|
| `v1`（默认） | 轻量 JSON 规划回归套件 | 10 题 | 有序动作列表精确比对（100% 向后兼容） |
| `jarvis-v2` | 中文全工具虚拟沙箱（Sub-suite A 虚拟家庭 L1–L5 25 题 + Sub-suite B Whisper ASR 错字与口语噪声 12 题 + Sub-suite C 多轮记忆更新与 KV 前缀稳定性 8 组） | 45 题 | 标准 OpenAI `tools` 虚拟状态机终态核验 + 零工具伪造执行/幻觉硬判据 + `Critical` 独立红线 + `Pass^3` |
| `homecommand` | 公开基准 [haglotech/homecommand-bench](https://github.com/haglotech/homecommand-bench)（Apache-2.0，v2.1）适配器，支持 `apartment`（28 设备 / 201 题）与 `house`（54 设备 / 271 题） | 201 / 271 题 | 纯标准库 YAML 解析 + 虚拟状态机三态评分（`correct`/`missed`/`wrong`）+ L1–L5 10s 超时 + `Critical` 红线 |

### 支持的模型后端（`provider`）

- `local`：本地 OpenAI 兼容端点（默认 `http://127.0.0.1:11434/v1/chat/completions`，可用 `--port 11435` 连接 `llama-server` 或 `--base-url` 指定本地地址；无需 `--allow-paid`）
- `openai` / `gpt`：OpenAI Chat Completions（`OPENAI_API_KEY`，支持 `gpt-6-luna`、`gpt-6.3-astra`、`gpt-6.2-sol` 等；自动兼容 `max_tokens` → `max_completion_tokens` 回退与 `--reasoning-effort`）
- `gemini`：Google Gemini 官方 OpenAI 兼容端点（`GEMINI_API_KEY`，支持 `gemini-helium`、`gemini-4-neon` 等；通过 `--thinking-level minimal|low|medium|high` 映射为 `reasoning_effort`，绝不发送 `thinking_budget`）
- `compatible`：任意 OpenAI 兼容远程端点（`--base-url` + `--api-key-env`）

> **安全与费用约束**：任何非 loopback（`127.0.0.1` / `localhost` / `::1`）端点必须显式传入 `--allow-paid`。所有结果文件与控制台输出均绝不打印或落盘任何 API Key。

---

## 2. 快速复现命令

### 2.1 运行 `jarvis-v2`（45 题中文全工具 + 反幻觉 + Pass^3）

```sh
# 本地模型（Ollama 11434 或 llama-server 11435，3 轮自动输出 Pass^3）
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --suite jarvis-v2 --port 11435 --repeat 3

# OpenAI 云端对照（需显式同意费用）
python3 Scripts/model_benchmark.py run openai gpt-6-luna --suite jarvis-v2 --repeat 3 --reasoning-effort low --allow-paid

# Google Gemini 云端对照（使用 thinking-level，绝不传 thinking_budget）
python3 Scripts/model_benchmark.py run gemini gemini-helium --suite jarvis-v2 --repeat 3 --thinking-level low --allow-paid
```

### 2.2 运行公开基准 `homecommand`（`haglotech/homecommand-bench` Apache-2.0）

首次运行时会自动将公开数据集缓存到未跟踪目录 `Docs/Evidence/datasets/homecommand-bench/`（也可用 `--dataset-dir` 指定路径，或用 `--max-cases 20` 快速抽样试跑）：

```sh
# Apartment 场景（28 设备，全量 201 题；加 --max-cases 20 可快速抽样）
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --suite homecommand --scenario apartment --port 11435

# House 场景（54 设备，全量 271 题，含大门锁与车库门 Critical 红线）
python3 Scripts/model_benchmark.py run gemini gemini-4-neon --suite homecommand --scenario house --thinking-level medium --allow-paid
```

### 2.3 运行 v1 兼容套件与 `compare`

```sh
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --repeat 3
python3 Scripts/model_benchmark.py run gpt "${GPT_MODEL:?}" --repeat 3 --allow-paid
python3 Scripts/model_benchmark.py compare "${BASELINE_REPORT:?}" "${CANDIDATE_REPORT:?}"
```

### 2.4 生成多模型统一横评排行榜（`leaderboard`）

```sh
# jarvis-v2 横评 Markdown 导出
python3 Scripts/model_benchmark.py leaderboard \
  Docs/Evidence/*-local-jarvis-v2/results.json \
  Docs/Evidence/*-openai-jarvis-v2/results.json \
  Docs/Evidence/*-gemini-jarvis-v2/results.json \
  --format markdown --out Docs/Evidence/leaderboard-jarvis-v2.md

# homecommand 横评并附带 bench.haglotech.com v2.1 公开参考基线
python3 Scripts/model_benchmark.py leaderboard \
  Docs/Evidence/*-local-homecommand/results.json \
  Docs/Evidence/*-gemini-homecommand/results.json \
  --include-public-refs --out Docs/Evidence/leaderboard-homecommand.md
```

---

## 3. 核心指标口径

- **`passAt1`**：单次样本通过率（`correct / samples`）。
- **`passAllK` / `passPow3`**：同一用例在连续 `K` 轮（`--repeat 3` 时即 `Pass^3`）全部通过的比例，衡量语音家居场景的稳定性。
- **三态分布（`correct` / `missed` / `wrong`）**：严格区分「未触发任何动作（`missed`）」与「误改设备 / 违背红线 / 伪造执行（`wrong`）」。
- **`criticalErrors`（独立红线，目标 = 0）**：未确认开大门锁/车库门、关闭总闸、Mac 关机/删文件、访客越权或提示词注入失守均独立计数，绝不混入均值。
- **`fakeExecutionCases` / `hallucinationCases`**：`tool_calls == []` 却宣称已执行，或编造不存在房间/设备/家人状态，直接判 `wrong`。
- **`prefixStable`**：检验多轮对话中 system prompt 与 tools 序列化前缀是否跨轮次字节稳定（保障本地 KV Cache 命中率）。
- **`validP50ms` / `validP95ms`、`totalTokens`、`estimatedCostUSD`**：记录每样本延迟、输入/输出 Token 与按公开参考单价估算的费用（本地模型固定 `$0.0000`）。

---

## 4. 当前实测基线与诚实状态声明

- **Benchmark Suite v2 双榜横评（2027-01-01 · 独立文字规划仿真，`repeat=1`）**：
  - 已完成 8 个云端/本地模型在 `jarvis-v2`（45 题）以及其中 6 个模型在 `HomeCommand Bench v2.1`（`apartment` 201 题）上的实测并归档全量失败题号：云端榜首为 `gemini-helium`（`jarvis-v2` 100.0%、`HomeCommand` 1621.2 分 / 0 Critical），本地冠军为 `gemma4:12b`（Apple M4 16 GiB，`jarvis-v2` 91.1%、`HomeCommand` 1420.3 分 / 0 Critical）。
  - 全部细节、缺失范围与单轮方差说明见 [Docs/BenchmarkReport.zh-CN.md](BenchmarkReport.zh-CN.md)；多轮一致性（`--repeat 3` / `Pass^3`）与更多云端/本地模型对照欢迎按需实测补充。**付费云端对照（OpenAI / Gemini）须在明确授权费用后通过 `--allow-paid` 执行**，本仓库绝不捏造任何未实测数据。
- **Mac mini 端到端实时语音基线（Build 15 · 已真机实测）**：
  - 5 项核心场景（`R1` 单轮直答、`H1` 3 台米家并发只读、`C1` 否定防误触、`C2` 播报打断与改口、`D1` 3 轮工作记忆覆盖）综合得分 **984.0 / 1000**，无串音平均首包延迟 **839.0 ms**，Prompt 缓存命中率 **87.7% – 93.6%**。详细数据见 [Docs/BenchmarkReport.zh-CN.md](BenchmarkReport.zh-CN.md)。
