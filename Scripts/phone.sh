#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
# The simulator needs its normal signature to exercise iOS Keychain.
platform="${1:-iOS Simulator}"
set --
if [[ "$platform" != "iOS Simulator" ]]; then set -- CODE_SIGNING_ALLOWED=NO; fi
xcodebuild -project Phone/JarvisRemote.xcodeproj -scheme JarvisRemote -configuration Debug \
    -destination "generic/platform=$platform" -derivedDataPath "$PWD/.build/Phone" "$@" build
