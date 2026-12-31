#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Usage:
#   Scripts/benchmark.sh [output.json]
#   Scripts/benchmark.sh --compare before.json after.json
if [[ "${1:-}" == "--compare" ]]; then
    python3 - "${2:?missing before.json}" "${3:?missing after.json}" <<'PY'
import json, sys

with open(sys.argv[1]) as f:
    b = json.load(f)
with open(sys.argv[2]) as f:
    a = json.load(f)

print(f"=== HomeJarvis Benchmark Comparison ===")
print(f"Before: {b['timestamp']} ({b['model']} Build {b['build']})")
print(f"After : {a['timestamp']} ({a['model']} Build {a['build']})")
print()
print(f"{'ID':<4} {'Case':<24} {'Score (B→A)':<15} {'FirstAudio ms (B→A)':<22} {'Leak B (B→A)':<14} {'Cost $ (B→A)'}")
print("-" * 96)

b_map = {c["id"]: c for c in b["cases"]}
for ac in a["cases"]:
    bc = b_map.get(ac["id"], {})
    bs, as_ = bc.get("score", 0), ac.get("score", 0)
    bf = bc.get("commitToFirstAudioMs")
    af = ac.get("commitToFirstAudioMs")
    f_str = f"{bf if bf is not None else '-'} → {af if af is not None else '-'}"
    bl = bc.get("staleAudioLeakBytes")
    al = ac.get("staleAudioLeakBytes")
    l_str = f"{bl if bl is not None else '-'} → {al if al is not None else '-'}"
    bcost, acost = bc.get("estimatedDollars", 0.0), ac.get("estimatedDollars", 0.0)
    print(f"{ac['id']:<4} {ac['name']:<24} {bs:>4} → {as_:<4} ({as_-bs:+d})   {f_str:<22} {l_str:<14} ${bcost:.4f} → ${acost:.4f}")

print("-" * 96)
print(f"AVG SCORE     : {b['avgScore']:.1f} → {a['avgScore']:.1f} ({a['avgScore'] - b['avgScore']:+.1f} / 1000)")
print(f"AVG FIRST MS  : {b['avgFirstAudioMs']:.1f}ms → {a['avgFirstAudioMs']:.1f}ms ({a['avgFirstAudioMs'] - b['avgFirstAudioMs']:+.1f}ms)")
print(f"TOTAL COST    : ${b['totalDollars']:.4f} → ${a['totalDollars']:.4f} ({a['totalDollars'] - b['totalDollars']:+.4f})")
PY
    exit 0
fi

APP_BIN="/Applications/HomeJarvis.app/Contents/MacOS/HomeJarvis"
if [[ ! -x "$APP_BIN" ]]; then
    echo "未找到已安装的 /Applications/HomeJarvis.app，请先运行 Scripts/build.sh" >&2
    exit 1
fi

OUT_JSON="${1:-/tmp/jarvis-benchmark-$(date +%Y%m%d-%H%M%S).json}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Generate deterministic 24kHz mono Int16 PCM Chinese speech fixtures using macOS Tingting + ffmpeg.
if command -v ffmpeg >/dev/null 2>&1; then
    say -v Tingting -o "$TMP_DIR/chat.aiff" "晚上睡前喝温牛奶有帮助吗？用一句话回答。"
    ffmpeg -y -loglevel error -i "$TMP_DIR/chat.aiff" -ar 24000 -ac 1 -f s16le "$TMP_DIR/chat.pcm"

    say -v Tingting -o "$TMP_DIR/home.aiff" "帮我查一下客厅灯、厨房灯和过道灯现在都开着吗？只查询不要开关。"
    ffmpeg -y -loglevel error -i "$TMP_DIR/home.aiff" -ar 24000 -ac 1 -f s16le "$TMP_DIR/home.pcm"

    "$APP_BIN" --live-pair-check --benchmark \
        --pcm-chat "$TMP_DIR/chat.pcm" \
        --pcm-home "$TMP_DIR/home.pcm" \
        --benchmark-out "$OUT_JSON"
else
    echo "未找到 ffmpeg，退回纯文本回合运行 benchmark" >&2
    "$APP_BIN" --live-pair-check --benchmark --benchmark-out "$OUT_JSON"
fi
