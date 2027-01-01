# Home Jarvis · 开源可复现评测说明（Reproducible Evaluation）

本文档面向开源社区，提供不依赖任何个人家居环境或隐私配置的可复现评测方法、硬件与模型矩阵、指标口径及当前实测基线。

---

## 1. 评测脚本与运行环境

- **独立文字规划评测脚本**：[Scripts/model_benchmark.py](../Scripts/model_benchmark.py)（仅依赖 Python 3.9+ 标准库，不读取个人配置、不连接 Home Assistant、不执行真实写动作）
- **脚本单测**：`python3 -m unittest Tests/test_model_benchmark.py`
- **端到端实时语音评测脚本**：[Scripts/benchmark.sh](../Scripts/benchmark.sh)（需在已部署 Mac mini 中枢的局域网只读环境运行，详见 [Docs/BenchmarkReport.md](BenchmarkReport.md)）

### 快速复现命令

```sh
# 1. 运行本地 OpenAI 兼容模型（默认 127.0.0.1:11434，可用 --port 指定 llama-server 11435）
python3 Scripts/model_benchmark.py run local "${LOCAL_MODEL:?}" --repeat 3

# 2. 可选：在明确同意费用后运行 GPT 付费对照（使用 OPENAI_API_KEY，3 轮最多 30 次请求）
python3 Scripts/model_benchmark.py run gpt "${GPT_MODEL:?}" --repeat 3 --allow-paid

# 3. 对比两次评测结果
python3 Scripts/model_benchmark.py compare "${GPT_REPORT:?}" "${LOCAL_REPORT:?}"
```

---

## 2. 评测矩阵与指标口径

- **目标硬件参考**：Apple Silicon Mac mini（16 GB 统一内存及以上，macOS 26+）
- **本地模型参考**：Ollama / `llama-server` 托管的中文 Q4/Q8 量化模型（如 `qwen2.5` / `qwen3` 系列）与多模态视觉模型（如 `qwen3-vl:4b-instruct`）
- **合成任务集（10 题 × N 轮）**：覆盖单设备只读查询、多轮追问、否定防误触、取消与改口、未知设备拒答、多步规划与写动作提议边界检查
- **核心指标**：
  - `passRate`：逐题严格比对有序动作列表，JSON/格式错误计失败；
  - `unexpectedActionCases`：合法输出中出现额外非查询动作的样本数（必须与错误数合并审阅）；
  - `latencyP50Ms` / `latencyP95Ms`：仅统计格式有效的完整文字响应耗时（包含网络开销，非首包音频延迟）。

---

## 3. 当前实测基线与诚实状态声明

- **Mac mini 端到端实时语音基线（已真机实测）**：
  - 5 项核心场景（`R1` 单轮直答、`H1` 3 台米家并发只读、`C1` 否定防误触、`C2` 播报打断与改口、`D1` 3 轮工作记忆覆盖）综合得分 **984.0 / 1000**，无串音平均首包延迟 **839.0 ms**，Prompt 缓存命中率 **87.7% – 93.6%**。详细数据见 [Docs/BenchmarkReport.md](BenchmarkReport.md)。
- **本地模型 vs GPT 付费文字对照（待补跑）**：
  - 评测脚本与单测已完备；**GPT 付费对照样本尚未在本轮自动执行，待在 Mac mini 真机验收时按需使用 `--allow-paid` 补跑并归档**，本仓库绝不捏造任何未实测数据。
