#!/bin/bash
set -euo pipefail
# Full automated regression. Requires Xcode (Command Line Tools alone cannot build/test this package).
# Voice fixture tests need the macOS `Tingting` voice plus either `ffmpeg` or `afconvert` + `python3`;
# when unavailable they are skipped with a warning. Set JARVIS_REQUIRE_FIXTURES=1 to turn missing fixture
# tooling into a hard failure (recommended on the Mac mini acceptance host).
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$(dirname "$0")/.."

# Isolate every store (memory, audit ledger, family timers/lists/scenes/members) from the real household data,
# so running the suite on the Mac mini acceptance host never touches ~/Library/Application Support/HomeJarvis.
export JARVIS_DATA_DIR="$(mktemp -d)"
fixtures_dir=""
cleanup() {
    rm -rf "$JARVIS_DATA_DIR"
    if [[ -n "$fixtures_dir" ]]; then rm -rf "$fixtures_dir"; fi
}
trap cleanup EXIT

fixtures_ready=1
converter=""
if command -v ffmpeg >/dev/null 2>&1; then
    converter="ffmpeg"
elif command -v afconvert >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    converter="afconvert"
else
    echo "[check] 缺少 ffmpeg 且无法回退到 afconvert+python3，语音夹具测试将被跳过" >&2
    fixtures_ready=0
fi
if [[ "$fixtures_ready" == 1 ]] && ! say -v '?' 2>/dev/null | grep -q '^Tingting '; then
    echo "[check] 未找到 Tingting 中文语音（系统设置 → 辅助功能 → 朗读内容 → 系统语音），语音夹具测试将被跳过" >&2
    fixtures_ready=0
fi
if [[ "$fixtures_ready" == 0 && "${JARVIS_REQUIRE_FIXTURES:-0}" == 1 ]]; then
    echo "[check] JARVIS_REQUIRE_FIXTURES=1，缺少语音夹具依赖，终止" >&2
    exit 1
fi

if [[ "$fixtures_ready" == 1 ]]; then
    fixtures_dir="$(mktemp -d)"
    export JARVIS_FIXTURES="$fixtures_dir"
    for line in 暂停一下 继续播放 快进三十秒 倒退十秒 先别暂停 贾维斯客厅灯开着吗; do
        say -v Tingting -o "$JARVIS_FIXTURES/say.aiff" "$line"
        if [[ "$converter" == "ffmpeg" ]]; then
            ffmpeg -nostdin -loglevel error -i "$JARVIS_FIXTURES/say.aiff" -ac 1 -ar 16000 -f s16le "$JARVIS_FIXTURES/$line.pcm"
        else
            afconvert -f WAVE -d LEI16@16000 -c 1 "$JARVIS_FIXTURES/say.aiff" "$JARVIS_FIXTURES/say.wav"
            python3 -c "import sys,wave; w=wave.open(sys.argv[1],'rb'); open(sys.argv[2],'wb').write(w.readframes(w.getnframes()))" \
                "$JARVIS_FIXTURES/say.wav" "$JARVIS_FIXTURES/$line.pcm"
        fi
    done
else
    unset JARVIS_FIXTURES
fi

if [[ $# == 0 ]]; then
    swift test --no-parallel
else
    base="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer"
    export DYLD_FRAMEWORK_PATH="$base/Library/Frameworks" DYLD_LIBRARY_PATH="$base/usr/lib"
    "$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper" \
        --test-bundle-path "$1" --no-parallel "$1" --testing-library swift-testing
fi
