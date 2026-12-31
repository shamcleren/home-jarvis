#!/bin/bash
# Build first. Only the test bundle and its subprocesses run under the network restriction.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build --build-tests
export JARVIS_VISION=1
unset JARVIS_TENCENT
bundle="$(swift build --show-bin-path)/JarvisCoreTests.xctest/Contents/MacOS/JarvisCoreTests"
exec sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip "*:*"))(allow network-outbound (remote ip "localhost:*"))' /bin/bash Scripts/check.sh "$bundle"
