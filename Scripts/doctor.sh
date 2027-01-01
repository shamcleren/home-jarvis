#!/bin/bash
set -euo pipefail

# Home Jarvis 一键环境体检脚本（严格只读、零副作用、绝不读取或打印任何密钥/Token）

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="/Applications/HomeJarvis.app"
INSTALL_SERVICES_SCRIPT="$REPO_ROOT/Scripts/install-local-services.sh"

ok_count=0
warn_count=0

print_ok() {
    ok_count=$((ok_count + 1))
    printf "[通过] %s\n" "$1"
}

print_warn() {
    warn_count=$((warn_count + 1))
    printf "[提示] %s\n" "$1"
}

check_port() {
    local port="$1"
    local label="$2"
    if command -v lsof >/dev/null 2>&1; then
        if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
            print_ok "本机端口 ${port} 已监听（${label}）"
            return
        fi
    elif command -v nc >/dev/null 2>&1; then
        if nc -z 127.0.0.1 "$port" >/dev/null 2>&1; then
            print_ok "本机端口 ${port} 已监听（${label}）"
            return
        fi
    fi
    print_warn "本机端口 ${port} 未监听（${label}，按需启动）"
}

printf "========================================\n"
printf "Home Jarvis 本地环境一键体检（纯只读）\n"
printf "========================================\n"

# 1. macOS 版本
macos_ver="$(sw_vers -productVersion 2>/dev/null || echo '未知')"
macos_build="$(sw_vers -buildVersion 2>/dev/null || echo '')"
if [[ "$macos_ver" != "未知" ]]; then
    print_ok "macOS 版本：${macos_ver}${macos_build:+ (${macos_build})}"
else
    print_warn "未能读取 macOS 版本"
fi

# 2. Xcode / Swift 工具链
if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    xcode_ver="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version 2>/dev/null | head -n 1 || echo '已安装')"
    print_ok "Xcode 工具链：${xcode_ver}"
else
    print_warn "未检测到 /Applications/Xcode.app（如需编译 iOS 端或打包应用请安装 Xcode）"
fi

if command -v swift >/dev/null 2>&1; then
    swift_ver="$(swift --version 2>/dev/null | head -n 1 || echo '可用')"
    print_ok "Swift 编译器：${swift_ver}"
else
    print_warn "未检测到 swift 命令"
fi

# 3. ffmpeg（音频转码与本地语音回归依赖）
if command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg_ver="$(ffmpeg -version 2>/dev/null | head -n 1 | awk '{print $1, $2, $3}' || echo '可用')"
    print_ok "ffmpeg：${ffmpeg_ver}"
else
    print_warn "未检测到 ffmpeg（运行 Scripts/check.sh 或本地语音转码前建议安装：brew install ffmpeg）"
fi

# 4. 本地兼容服务端口监听检查
check_port 11434 "Ollama 本地推理"
check_port 11435 "llama-server 本地推理"
check_port 8080 "whisper-server 本地 ASR"
check_port 8880 "Kokoro-FastAPI 本地 TTS"

# 5. /Applications/HomeJarvis.app 安装与签名状态
if [[ -d "$APP_PATH" ]]; then
    if codesign --verify --deep --strict "$APP_PATH" >/dev/null 2>&1; then
        print_ok "已安装 ${APP_PATH}，且 codesign --verify 校验通过"
    else
        print_warn "已安装 ${APP_PATH}，但 codesign --verify 未通过（建议重新运行 Scripts/build.sh）"
    fi
else
    print_warn "尚未安装 ${APP_PATH}（首次部署可运行 Scripts/build.sh 构建并安装）"
fi

# 6. 本地 7x24 服务脚本就绪状态
if [[ -f "$INSTALL_SERVICES_SCRIPT" && -x "$INSTALL_SERVICES_SCRIPT" ]]; then
    print_ok "本地服务托管脚本就绪：Scripts/install-local-services.sh（可执行）"
elif [[ -f "$INSTALL_SERVICES_SCRIPT" ]]; then
    print_warn "存在 Scripts/install-local-services.sh，但缺少可执行权限（chmod +x Scripts/install-local-services.sh）"
else
    print_warn "未找到 Scripts/install-local-services.sh"
fi

printf "========================================\n"
printf "体检汇总：通过 %d 项，提示 %d 项（纯只读检查，未修改任何系统状态或钥匙串）\n" "$ok_count" "$warn_count"
printf "========================================\n"
