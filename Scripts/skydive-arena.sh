#!/bin/bash
set -euo pipefail

# On-demand launcher for upstream Skydive-Arena (zero files vendored into HomeJarvis).
# Clones only the standalone browser arena into /tmp and serves it locally for C1/C2/D1/D2/B1 comparison.
ARENA_DIR="${TMPDIR:-/tmp}/skydive-arena-eval"
PORT="${1:-8765}"

if [[ ! -f "$ARENA_DIR/skydive-arena/index.html" ]]; then
    echo "正在按需拉取 Skydive-Arena 离线浏览器评测环境到 $ARENA_DIR ..."
    rm -rf "$ARENA_DIR"
    git clone --depth 1 --filter=blob:none --sparse https://github.com/MiG-NJU/MiniSkydive.git "$ARENA_DIR"
    git -C "$ARENA_DIR" sparse-checkout set skydive-arena
fi

echo ""
echo "Skydive-Arena 已就绪：http://127.0.0.1:${PORT}/?lang=zh"
echo "推荐优先对照的 4 个与 HomeJarvis 定位最匹配的子任务："
echo "  - C1 Stop (选择性语音抑制，对应 HomeJarvis 否定防误触)"
echo "  - C2 Studio (实时语音协作改口，对应 HomeJarvis 打断与改口)"
echo "  - D1 Courier / D2 Festival (多轮长时记忆与规则覆盖)"
echo "  - B1 That (语音+屏幕视觉指示定位)"
echo ""
exec python3 -m http.server "$PORT" -d "$ARENA_DIR/skydive-arena"
