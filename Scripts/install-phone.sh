#!/bin/bash
set -euo pipefail
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$(dirname "$0")/.."
devices="$(mktemp -d)"
trap 'rm -f "$devices/list.json"; rmdir "$devices"' EXIT
xcrun devicectl list devices --json-output "$devices/list.json" >/dev/null
device="$(python3 - "$devices/list.json" <<'PY'
import json, sys
devices=json.load(open(sys.argv[1]))["result"]["devices"]
phones=[d["identifier"] for d in devices
        if d["hardwareProperties"].get("reality")=="physical"
        and d["hardwareProperties"].get("deviceType")=="iPhone"
        and d["connectionProperties"].get("pairingState")=="paired"]
if len(phones)!=1:
    sys.exit("请连接并信任一台 iPhone。多台 iPhone 时请在 Xcode 里选择目标。")
print(phones[0])
PY
)"
xcodebuild -quiet -project Phone/JarvisRemote.xcodeproj -scheme JarvisRemote -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath "$PWD/.build/PhoneSigned" build
app="$PWD/.build/PhoneSigned/Build/Products/Debug-iphoneos/JarvisRemote.app"
codesign --verify --strict "$app"
xcrun devicectl device install app --device "$device" "$app"
bundle="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
xcrun devicectl device process launch --device "$device" "$bundle"
