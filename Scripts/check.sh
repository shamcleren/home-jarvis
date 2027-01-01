#!/bin/bash
set -euo pipefail
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$(dirname "$0")/.."
export JARVIS_FIXTURES="$(mktemp -d)"
trap 'find "$JARVIS_FIXTURES" -type f -delete; rmdir "$JARVIS_FIXTURES"' EXIT
for line in 暂停一下 继续播放 快进三十秒 倒退十秒 先别暂停 贾维斯客厅灯开着吗; do
    say -v Tingting -o "$JARVIS_FIXTURES/say.aiff" "$line"
    if command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -nostdin -loglevel error -i "$JARVIS_FIXTURES/say.aiff" -ac 1 -ar 16000 -f s16le "$JARVIS_FIXTURES/$line.pcm"
    else
        afconvert -f WAVE -d LEI16@16000 -c 1 "$JARVIS_FIXTURES/say.aiff" "$JARVIS_FIXTURES/say.wav"
        python3 -c "import sys,wave; w=wave.open(sys.argv[1],'rb'); open(sys.argv[2],'wb').write(w.readframes(w.getnframes()))" \
            "$JARVIS_FIXTURES/say.wav" "$JARVIS_FIXTURES/$line.pcm"
    fi
done
if [[ $# == 0 ]]; then
    swift test --no-parallel
else
    base="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer"
    export DYLD_FRAMEWORK_PATH="$base/Library/Frameworks" DYLD_LIBRARY_PATH="$base/usr/lib"
    "$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper" \
        --test-bundle-path "$1" --no-parallel "$1" --testing-library swift-testing
fi
