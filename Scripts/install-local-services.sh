#!/usr/bin/env bash
set -euo pipefail

# HomeJarvis 7x24 Local Services launchd Installer (macOS)
# Registers llama-server, whisper-server, Kokoro-FastAPI, and optionally HomeJarvis.app
# as user LaunchAgents strictly bound to 127.0.0.1 with RunAtLoad + KeepAlive.
#
# Usage:
#   Scripts/install-local-services.sh [--dry-run] <install|uninstall|status> [options]
#   Scripts/install-local-services.sh --dry-run

SPEECH_ROOT="${HOME_JARVIS_SPEECH_ROOT:-$HOME/.local/share/home-jarvis/speech}"
LAUNCH_AGENTS_DIR="${HOME_JARVIS_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
LOG_DIR="${HOME_JARVIS_LOG_DIR:-$HOME/Library/Logs/HomeJarvis}"

LLM_LABEL="local.homejarvis.llama-server"
OLLAMA_LABEL="local.homejarvis.ollama"
ASR_LABEL="local.homejarvis.whisper-server"
TTS_LABEL="local.homejarvis.kokoro-tts"
APP_LABEL="local.homejarvis.app"

LLM_BACKEND="${HOME_JARVIS_LLM_BACKEND:-llama-server}"
LLM_BIN="${HOME_JARVIS_LLM_BIN:-$SPEECH_ROOT/bin/llama-server}"
LLM_MODEL="${HOME_JARVIS_LLM_MODEL:-$SPEECH_ROOT/models/llm.gguf}"
LLM_PORT="${HOME_JARVIS_LLM_PORT:-11434}"
LLM_CTX="${HOME_JARVIS_LLM_CTX:-4096}"
LLM_CACHE_REUSE="${HOME_JARVIS_LLM_CACHE_REUSE:-256}"

# Recommended Ollama low-memory / high-KV-hit settings (16 GiB Apple Silicon, strictly 127.0.0.1)
OLLAMA_BIN="${HOME_JARVIS_OLLAMA_BIN:-/opt/homebrew/bin/ollama}"
OLLAMA_FLASH_ATTENTION="${HOME_JARVIS_OLLAMA_FLASH_ATTENTION:-1}"
OLLAMA_KV_CACHE_TYPE="${HOME_JARVIS_OLLAMA_KV_CACHE_TYPE:-q8_0}"
OLLAMA_KEEP_ALIVE="${HOME_JARVIS_OLLAMA_KEEP_ALIVE:-30m}"

WHISPER_BIN="${HOME_JARVIS_WHISPER_BIN:-$SPEECH_ROOT/bin/whisper-server}"
WHISPER_MODEL="${HOME_JARVIS_WHISPER_MODEL:-$SPEECH_ROOT/models/ggml-whisper.bin}"
WHISPER_PORT="${HOME_JARVIS_WHISPER_PORT:-8080}"
WHISPER_LANG="${HOME_JARVIS_WHISPER_LANG:-zh}"

KOKORO_PYTHON="${HOME_JARVIS_KOKORO_PYTHON:-$SPEECH_ROOT/kokoro/.venv/bin/python}"
KOKORO_DIR="${HOME_JARVIS_KOKORO_DIR:-$SPEECH_ROOT/kokoro}"
KOKORO_PORT="${HOME_JARVIS_KOKORO_PORT:-8880}"

APP_BIN="${HOME_JARVIS_APP_BIN:-/Applications/HomeJarvis.app/Contents/MacOS/HomeJarvis}"
INCLUDE_APP="${HOME_JARVIS_INCLUDE_APP:-1}"

DRY_RUN=0
ACTION=""

usage() {
  cat <<'EOF'
Usage:
  install-local-services.sh [--dry-run] <install|uninstall|status> [options]

Subcommands:
  install      Generate and register launchd LaunchAgents (127.0.0.1 only)
  uninstall    Unload and remove HomeJarvis LaunchAgents
  status       Check registration and loopback port status of local services

Options:
  --dry-run                Print generated plist XML and planned actions without writing files or calling launchctl
  --speech-root <dir>      Root directory for local binaries/models (default: $HOME/.local/share/home-jarvis/speech)
  --agents-dir <dir>       Target LaunchAgents directory (default: $HOME/Library/LaunchAgents)
  --log-dir <dir>          Log directory (default: $HOME/Library/Logs/HomeJarvis)
  --llm-backend <backend>       LLM daemon backend: llama-server (default) or ollama
  --llm-bin <path>              Path to llama-server binary
  --llm-model <path>            Path to GGUF model file
  --llm-port <port>             Loopback port for LLM service (default: 11434)
  --cache-reuse <n>             llama-server --cache-reuse value, 0 to disable (default: 256)
  --ollama-bin <path>           Path to ollama binary (default: /opt/homebrew/bin/ollama)
  --ollama-flash-attention <0|1> Ollama OLLAMA_FLASH_ATTENTION (default: 1)
  --ollama-kv-cache-type <type> Ollama OLLAMA_KV_CACHE_TYPE (default: q8_0)
  --ollama-keep-alive <dur>     Ollama OLLAMA_KEEP_ALIVE (default: 30m)
  --whisper-bin <path>     Path to whisper-server binary
  --whisper-model <path>   Path to whisper GGML model file
  --whisper-port <port>    Loopback port for whisper-server (default: 8080)
  --kokoro-dir <dir>       Kokoro-FastAPI working directory
  --kokoro-python <path>   Python binary inside Kokoro-FastAPI venv
  --kokoro-port <port>     Loopback port for Kokoro-FastAPI (default: 8880)
  --app-bin <path>         Path to HomeJarvis executable
  --no-app                 Skip HomeJarvis.app LaunchAgent
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    install|uninstall|status)
      ACTION="$1"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --speech-root)
      SPEECH_ROOT="$2"
      shift 2
      ;;
    --agents-dir)
      LAUNCH_AGENTS_DIR="$2"
      shift 2
      ;;
    --log-dir)
      LOG_DIR="$2"
      shift 2
      ;;
    --llm-backend)
      LLM_BACKEND="$2"
      shift 2
      ;;
    --llm-bin)
      LLM_BIN="$2"
      shift 2
      ;;
    --llm-model)
      LLM_MODEL="$2"
      shift 2
      ;;
    --llm-port)
      LLM_PORT="$2"
      shift 2
      ;;
    --cache-reuse)
      LLM_CACHE_REUSE="$2"
      shift 2
      ;;
    --ollama-bin)
      OLLAMA_BIN="$2"
      shift 2
      ;;
    --ollama-flash-attention)
      OLLAMA_FLASH_ATTENTION="$2"
      shift 2
      ;;
    --ollama-kv-cache-type)
      OLLAMA_KV_CACHE_TYPE="$2"
      shift 2
      ;;
    --ollama-keep-alive)
      OLLAMA_KEEP_ALIVE="$2"
      shift 2
      ;;
    --whisper-bin)
      WHISPER_BIN="$2"
      shift 2
      ;;
    --whisper-model)
      WHISPER_MODEL="$2"
      shift 2
      ;;
    --whisper-port)
      WHISPER_PORT="$2"
      shift 2
      ;;
    --kokoro-dir)
      KOKORO_DIR="$2"
      shift 2
      ;;
    --kokoro-python)
      KOKORO_PYTHON="$2"
      shift 2
      ;;
    --kokoro-port)
      KOKORO_PORT="$2"
      shift 2
      ;;
    --app-bin)
      APP_BIN="$2"
      shift 2
      ;;
    --no-app)
      INCLUDE_APP=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$ACTION" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    ACTION="install"
  else
    usage >&2
    exit 2
  fi
fi

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  printf '%s' "$s"
}

render_llm_plist() {
  local cache_block=""
  if [[ "$LLM_CACHE_REUSE" =~ ^[0-9]+$ ]] && [[ "$LLM_CACHE_REUSE" -gt 0 ]]; then
    cache_block=$'    <string>--cache-reuse</string>\n    <string>'"$LLM_CACHE_REUSE"$'</string>\n'
  fi
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LLM_LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$LLM_BIN")</string>
    <string>--host</string>
    <string>127.0.0.1</string>
    <string>--port</string>
    <string>$(xml_escape "$LLM_PORT")</string>
    <string>-m</string>
    <string>$(xml_escape "$LLM_MODEL")</string>
    <string>-c</string>
    <string>$(xml_escape "$LLM_CTX")</string>
${cache_block}  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/llama-server.stdout.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/llama-server.stderr.log")</string>
</dict>
</plist>
EOF
}

render_ollama_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$OLLAMA_LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$OLLAMA_BIN")</string>
    <string>serve</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>OLLAMA_HOST</key>
    <string>127.0.0.1:$(xml_escape "$LLM_PORT")</string>
    <key>OLLAMA_FLASH_ATTENTION</key>
    <string>$(xml_escape "$OLLAMA_FLASH_ATTENTION")</string>
    <key>OLLAMA_KV_CACHE_TYPE</key>
    <string>$(xml_escape "$OLLAMA_KV_CACHE_TYPE")</string>
    <key>OLLAMA_KEEP_ALIVE</key>
    <string>$(xml_escape "$OLLAMA_KEEP_ALIVE")</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/ollama.stdout.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/ollama.stderr.log")</string>
</dict>
</plist>
EOF
}

render_whisper_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$ASR_LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$WHISPER_BIN")</string>
    <string>--host</string>
    <string>127.0.0.1</string>
    <string>--port</string>
    <string>$(xml_escape "$WHISPER_PORT")</string>
    <string>-m</string>
    <string>$(xml_escape "$WHISPER_MODEL")</string>
    <string>-l</string>
    <string>$(xml_escape "$WHISPER_LANG")</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/whisper-server.stdout.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/whisper-server.stderr.log")</string>
</dict>
</plist>
EOF
}

render_kokoro_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$TTS_LABEL")</string>
  <key>WorkingDirectory</key>
  <string>$(xml_escape "$KOKORO_DIR")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$KOKORO_PYTHON")</string>
    <string>-m</string>
    <string>uvicorn</string>
    <string>api.src.main:app</string>
    <string>--host</string>
    <string>127.0.0.1</string>
    <string>--port</string>
    <string>$(xml_escape "$KOKORO_PORT")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOST</key>
    <string>127.0.0.1</string>
    <key>PORT</key>
    <string>$(xml_escape "$KOKORO_PORT")</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/kokoro-tts.stdout.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/kokoro-tts.stderr.log")</string>
</dict>
</plist>
EOF
}

render_app_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$APP_LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$APP_BIN")</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_DIR/home-jarvis.stdout.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_DIR/home-jarvis.stderr.log")</string>
</dict>
</plist>
EOF
}

install_one() {
  local label="$1"
  local render_fn="$2"
  local target="$LAUNCH_AGENTS_DIR/${label}.plist"
  local content
  content="$("$render_fn")"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "=== [DRY-RUN] $target ==="
    printf '%s\n' "$content"
    echo "[DRY-RUN] Would run: launchctl bootstrap gui/$(id -u) $target"
    return 0
  fi

  mkdir -p "$LAUNCH_AGENTS_DIR" "$LOG_DIR"
  printf '%s\n' "$content" > "$target"
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$target" >/dev/null
  fi
  launchctl bootout "gui/$(id -u)" "$target" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$target"
  echo "Installed and started: $label ($target)"
}

uninstall_one() {
  local label="$1"
  local target="$LAUNCH_AGENTS_DIR/${label}.plist"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would bootout and remove: $target"
    return 0
  fi
  launchctl bootout "gui/$(id -u)" "$target" >/dev/null 2>&1 || true
  rm -f "$target"
  echo "Uninstalled: $label"
}

status_one() {
  local label="$1"
  local port="$2"
  local target="$LAUNCH_AGENTS_DIR/${label}.plist"
  local plist_state="missing"
  [[ -f "$target" ]] && plist_state="installed"
  local launch_state="not-loaded"
  if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
    launch_state="loaded"
  fi
  local port_state="n/a"
  if [[ -n "$port" ]]; then
    if curl -fsS --max-time 1 "http://127.0.0.1:${port}/health" >/dev/null 2>&1 \
      || curl -fsS --max-time 1 "http://127.0.0.1:${port}/v1/models" >/dev/null 2>&1; then
      port_state="http-ok(127.0.0.1:${port})"
    else
      port_state="unreachable(127.0.0.1:${port})"
    fi
  fi
  printf '%-34s plist=%-10s launchd=%-11s probe=%s\n' "$label" "$plist_state" "$launch_state" "$port_state"
}

ACTIVE_LLM_LABEL="$LLM_LABEL"
ACTIVE_LLM_RENDER="render_llm_plist"
if [[ "$LLM_BACKEND" == "ollama" ]]; then
  ACTIVE_LLM_LABEL="$OLLAMA_LABEL"
  ACTIVE_LLM_RENDER="render_ollama_plist"
elif [[ "$LLM_BACKEND" != "llama-server" ]]; then
  echo "Unknown --llm-backend: $LLM_BACKEND (expected llama-server or ollama)" >&2
  exit 2
fi

case "$ACTION" in
  install)
    install_one "$ACTIVE_LLM_LABEL" "$ACTIVE_LLM_RENDER"
    install_one "$ASR_LABEL" render_whisper_plist
    install_one "$TTS_LABEL" render_kokoro_plist
    if [[ "$INCLUDE_APP" -eq 1 ]]; then
      install_one "$APP_LABEL" render_app_plist
    fi
    ;;
  uninstall)
    uninstall_one "$ACTIVE_LLM_LABEL"
    uninstall_one "$ASR_LABEL"
    uninstall_one "$TTS_LABEL"
    if [[ "$INCLUDE_APP" -eq 1 ]]; then
      uninstall_one "$APP_LABEL"
    fi
    ;;
  status)
    status_one "$ACTIVE_LLM_LABEL" "$LLM_PORT"
    status_one "$ASR_LABEL" "$WHISPER_PORT"
    status_one "$TTS_LABEL" "$KOKORO_PORT"
    if [[ "$INCLUDE_APP" -eq 1 ]]; then
      status_one "$APP_LABEL" ""
    fi
    ;;
esac
