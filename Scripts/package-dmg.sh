#!/bin/bash
set -euo pipefail

# Home Jarvis 开源可分发 DMG 打包脚本（零个人路径、零个人 Team ID 硬编码）
# 用法：
#   Scripts/package-dmg.sh --dry-run [--app /path/to/HomeJarvis.app] [--out dist] [--version 0.5.0]
#   Scripts/package-dmg.sh [--app /path/to/HomeJarvis.app] [--out dist] [--version 0.5.0]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DRY_RUN=0
APP_PATH=""
OUT_DIR="$REPO_ROOT/.build/dist"
VERSION="0.5.0"

usage() {
    cat <<'EOF'
用法：Scripts/package-dmg.sh [选项]

选项：
  --dry-run             仅做预检与计划输出，不编译、不写入磁盘、不调用 hdiutil
  --app <path>          指定已构建的 HomeJarvis.app 路径（未指定时默认复用 Scripts/build.sh --build-only）
  --out <dir>           DMG 输出目录（默认：.build/dist）
  --version <ver>       版本号标签（默认：0.5.0）
  -h, --help            显示帮助信息

可选 Apple 公证说明（需自行配置开发者账号与 keychain profile，脚本绝不硬编码任何 Team ID）：
  xcrun notarytool submit <HomeJarvis-vX.Y.Z.dmg> --keychain-profile "<your-profile>" --wait
  xcrun stapler staple <HomeJarvis-vX.Y.Z.dmg>
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --app)
            APP_PATH="${2:-}"
            shift 2
            ;;
        --out)
            OUT_DIR="${2:-}"
            shift 2
            ;;
        --version)
            VERSION="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数：$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

DMG_NAME="HomeJarvis-v${VERSION}.dmg"
DMG_PATH="${OUT_DIR%/}/${DMG_NAME}"
SHA_PATH="${DMG_PATH}.sha256"

# 预检依赖工具
for tool in codesign hdiutil shasum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "缺少必要系统工具：$tool" >&2
        exit 1
    fi
done

if [[ ! -x "$REPO_ROOT/Scripts/build.sh" ]]; then
    echo "缺少可执行脚本：$REPO_ROOT/Scripts/build.sh" >&2
    exit 1
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Home Jarvis DMG 打包预检通过"
    if [[ -n "$APP_PATH" ]]; then
        echo "  - 应用来源：$APP_PATH"
    else
        echo "  - 应用来源：将调用 Scripts/build.sh --build-only 生成 .build/HomeJarvis.app"
    fi
    echo "  - 签名校验：codesign --verify --deep --strict <app>"
    echo "  - 目标镜像：$DMG_PATH"
    echo "  - 校验文件：${SHA_PATH}（shasum -a 256）"
    echo "  - 公证说明：完成后可按需执行 xcrun notarytool submit <dmg> --keychain-profile \"<your-profile>\" --wait"
    exit 0
fi

if [[ -z "$APP_PATH" ]]; then
    echo "正在通过 Scripts/build.sh --build-only 构建 Release 应用..."
    APP_PATH="$("$REPO_ROOT/Scripts/build.sh" --build-only | tail -n 1)"
fi

if [[ ! -d "$APP_PATH" ]]; then
    echo "未找到有效应用包：$APP_PATH" >&2
    exit 1
fi

echo "正在校验应用签名：$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

mkdir -p "$OUT_DIR"
STAGING_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGING_DIR"' EXIT

cp -R "$APP_PATH" "$STAGING_DIR/HomeJarvis.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$DMG_PATH" "$SHA_PATH"
echo "正在生成可分发镜像：$DMG_PATH"
hdiutil create \
    -volname "Home Jarvis" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")

echo "打包完成："
echo "  DMG:    $DMG_PATH"
echo "  SHA256: $(cat "$SHA_PATH")"
echo ""
echo "如需公证分发，请使用您自己的 Apple 开发者 keychain profile 执行："
echo "  xcrun notarytool submit \"$DMG_PATH\" --keychain-profile \"<your-profile>\" --wait"
echo "  xcrun stapler staple \"$DMG_PATH\""
