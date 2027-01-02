#!/bin/bash
set -euo pipefail
# Home Jarvis 真机验收一键采集（在 Mac mini 上执行）。
#
# 流程：
#   1. Scripts/doctor.sh                —— 纯只读环境体检
#   2. Scripts/check.sh                 —— 全量自动化回归（强制要求语音夹具依赖齐全）
#   3. 人工按 Docs/AcceptanceChecklist.md 完成真机用例（语音/iPhone/HA），本脚本不代替人工操作
#   4. Scripts/acceptance_report.py     —— 从统一日志与脱敏审计台账汇总首包 P95、误执行、出网、未核实写入，
#                                          结果写入 Docs/Evidence/acceptance-<时间戳>/（已 gitignore）
#
# 用法：
#   Scripts/acceptance.sh                       # 体检 + 回归 + 汇总最近 2 小时
#   Scripts/acceptance.sh --report-only --window 3h --expect-local
#   其余参数原样传给 acceptance_report.py（见 --help）
#
# 退出码沿用 acceptance_report.py：0 通过 / 1 未通过 / 2 样本不足。

cd "$(dirname "$0")/.."

report_only=0
report_args=()
for arg in "$@"; do
    case "$arg" in
        --report-only) report_only=1 ;;
        *) report_args+=("$arg") ;;
    esac
done

if [[ "$report_only" == 0 ]]; then
    echo "== 1/3 环境体检 =="
    Scripts/doctor.sh || echo "[acceptance] doctor.sh 有提示项，请人工核对（不阻断）"
    echo "== 2/3 全量自动化回归 =="
    JARVIS_REQUIRE_FIXTURES=1 Scripts/check.sh
fi

echo "== 3/3 真机指标汇总 =="
python3 Scripts/acceptance_report.py ${report_args[@]+"${report_args[@]}"}
