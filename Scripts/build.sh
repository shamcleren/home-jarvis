#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
app="$PWD/.build/HomeJarvis.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
icons="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$icons"
trap 'rm -rf "$icons"; rmdir "${icons%/*}"' EXIT
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        suffix=""
        if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
        sips -z "$pixels" "$pixels" Assets/AppIcon-macOS-1024.png \
            --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
# Remove retired assets from incremental builds and upgrades.
rm -f "$app/Contents/Resources/sample.mp4" \
      "$app/Contents/Resources/MiniSkydive-LICENSE.txt" \
      "$app/Contents/Resources/MiniSkydive.md"
cp "$(swift build -c release --show-bin-path)/HomeJarvis" "$app/Contents/MacOS/HomeJarvis"
cp MacInfo.plist "$app/Contents/Info.plist"
cp LICENSE NOTICE "$app/Contents/Resources/"
identity="${JARVIS_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning | awk '/"Apple Development:/ && !id {id=$2} END {print id}')"
fi
if [[ -z "$identity" ]]; then
    echo "未找到 Apple Development 证书，使用临时签名，更新时可能需要重新授权。" >&2
    identity="-"
fi
if [[ "$identity" == "-" ]]; then
    strip -S "$app/Contents/MacOS/HomeJarvis"
fi
codesign --force --sign "$identity" --identifier local.homejarvis.mac "$app"
codesign --verify --strict "$app"
touch "$app"

installed="/Applications/HomeJarvis.app"
registrar="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "${1:-}" != "--build-only" ]]; then
    if [[ -L "$installed" ]] || [[ -e "$installed" && "$(plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist" 2>/dev/null)" != local.homejarvis.mac ]]; then
        echo "安装路径已被其他应用占用，未覆盖。" >&2
        exit 1
    fi
    ditto "$app" "$installed"
    rm -f "$installed/Contents/Resources/sample.mp4" \
          "$installed/Contents/Resources/MiniSkydive-LICENSE.txt" \
          "$installed/Contents/Resources/MiniSkydive.md"
    codesign --verify --strict "$installed"
    app="$installed"
    touch "$app"
    "$registrar" -f "$app"
fi
echo "$app"
