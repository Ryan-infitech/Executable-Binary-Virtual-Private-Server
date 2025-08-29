#!/usr/bin/env bash
set -Eeuo pipefail

#############################################
# CONFIG — ubah sesuai kebutuhan
#############################################

# N8N
N8N_ENABLE=true
N8N_PORT=${N8N_PORT:-5678}
N8N_HOST=${N8N_HOST:-0.0.0.0}
# (opsional) Basic Auth n8n
N8N_BASIC_AUTH_ACTIVE=${N8N_BASIC_AUTH_ACTIVE:-false}
N8N_BASIC_AUTH_USER=${N8N_BASIC_AUTH_USER:-""}
N8N_BASIC_AUTH_PASSWORD=${N8N_BASIC_AUTH_PASSWORD:-""}
# eksekusi single-process (stabil untuk server kecil)
N8N_EXECUTIONS_PROCESS=${N8N_EXECUTIONS_PROCESS:-main}

# NGROK (tunnel ke n8n)
NGROK_ENABLE=true
NGROK_AUTHTOKEN=${NGROK_AUTHTOKEN:-""}   # isi token-mu
NGROK_REGION=${NGROK_REGION:-"ap"}       # ap, us, eu, au, in, jp, sa
NGROK_DOMAIN=${NGROK_DOMAIN:-""}         # reserved domain (opsional)

# CLOUDFLARED alternatif (set true kalau ingin pakai)
CLOUDFLARED_ENABLE=false


#############################################
# INTERNAL — jangan ubah kalau tidak perlu
#############################################
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${SCRIPT_DIR}/logs"
PID_DIR="${SCRIPT_DIR}/pids"
mkdir -p "$LOG_DIR" "$PID_DIR"

SUDO="sudo"
if [ "${EUID:-$(id -u)}" -eq 0 ]; then SUDO=""
fi

log() { echo -e "[\e[1m$(date +'%F %T')\e[0m] $*"; }

need_cmd() { command -v "$1" >/dev/null 2>&1; }

start_cmd() {
  local name="$1"; shift
  local cmd="$*"
  local pidf="${PID_DIR}/${name}.pid"
  local logf="${LOG_DIR}/${name}.out"

  # sudah jalan?
  if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
    log "✔ ${name} already running (PID $(cat "$pidf"))."
    return 0
  fi

  log "▶ starting ${name} ..."
  nohup bash -lc "$cmd" >"$logf" 2>&1 & echo $! >"$pidf"
  sleep 0.5
  if kill -0 "$(cat "$pidf")" 2>/dev/null; then
    log "✔ ${name} started (PID $(cat "$pidf")). logs: $logf"
  else
    log "✖ ${name} failed to start. See logs: $logf"
    return 1
  fi
}

stop_cmd() {
  local name="$1"
  local pidf="${PID_DIR}/${name}.pid"
  if [[ -f "$pidf" ]]; then
    local pid
    pid="$(cat "$pidf")"
    if kill -0 "$pid" 2>/dev/null; then
      log "■ stopping ${name} (PID $pid) ..."
      kill "$pid" 2>/dev/null || true
      sleep 1
      if kill -0 "$pid" 2>/dev/null; then
        log "… force killing ${name}."
        kill -9 "$pid" 2>/dev/null || true
      fi
    fi
    rm -f "$pidf"
    log "✔ ${name} stopped."
  else
    log "ℹ ${name} not running."
  fi
}

status_cmd() {
  local name="$1"
  local pidf="${PID_DIR}/${name}.pid"
  if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
    echo "RUNNING  - ${name} (PID $(cat "$pidf"))"
  else
    echo "STOPPED  - ${name}"
  fi
}

logs_cmd() {
  local name="${1:-}"
  if [[ -z "$name" ]]; then
    log "Gunakan: $0 logs <service>"
    echo "Service tersedia: n8n, ngrok, cloudflared"
    exit 1
  fi
  local logf="${LOG_DIR}/${name}.out"
  if [[ ! -f "$logf" ]]; then
    log "Log tidak ditemukan: $logf"
    exit 1
  fi
  tail -n 200 -f "$logf"
}

#############################################
# INSTALL — deps & apps
#############################################
install_common() {
  log "Update dan paket dasar ..."
  $SUDO apt-get update -y
  $SUDO apt-get install -y curl wget git ca-certificates lsb-release jq
}

install_node() {
  if need_cmd node && need_cmd npm; then
    log "Node.js sudah terpasang: $(node -v)"
    return
  fi
  log "Install Node.js 20.x ..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | $SUDO -E bash -
  $SUDO apt-get install -y nodejs build-essential python3
  log "Node.js: $(node -v)"
}

install_n8n() {
  if need_cmd n8n; then
    log "n8n sudah terpasang: $(n8n --version || true)"
    return
  fi
  log "Install n8n (global) ..."
  $SUDO npm install -g n8n
  log "n8n: $(n8n --version || true)"
}

install_ngrok() {
  if ! $NGROK_ENABLE; then return; fi
  if need_cmd ngrok; then
    log "ngrok sudah terpasang: $(ngrok version | head -n1 || true)"
    return
  fi

  if need_cmd snap; then
    log "Install ngrok via snap ..."
    $SUDO snap install ngrok
  else
    log "Install ngrok via apt repo ..."
    curl -fsSL https://ngrok-agent.s3.amazonaws.com/ngrok.asc | $SUDO tee /etc/apt/trusted.gpg.d/ngrok.asc >/dev/null
    echo "deb https://ngrok-agent.s3.amazonaws.com buster main" | $SUDO tee /etc/apt/sources.list.d/ngrok.list >/dev/null
    $SUDO apt-get update -y && $SUDO apt-get install -y ngrok
  fi

  if [[ -n "${NGROK_AUTHTOKEN}" ]]; then
    log "Menambahkan ngrok authtoken ..."
    ngrok config add-authtoken "${NGROK_AUTHTOKEN}" || true
  else
    log "PERINGATAN: NGROK_AUTHTOKEN belum diisi. Isi di CONFIG agar tunnel stabil."
  fi
}

install_cloudflared() {
  if ! $CLOUDFLARED_ENABLE; then return; fi
  if need_cmd cloudflared; then
    log "cloudflared sudah terpasang: $(cloudflared --version | head -n1 || true)"
    return
  fi
  log "Install cloudflared ..."
  local os_codename
  os_codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-$(lsb_release -cs 2>/dev/null || echo jammy)}")"
  $SUDO mkdir -p /usr/share/keyrings
  curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | $SUDO gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-main.gpg
  echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/ $os_codename main" | $SUDO tee /etc/apt/sources.list.d/cloudflare.list >/dev/null
  $SUDO apt-get update -y && $SUDO apt-get install -y cloudflared
}

install_all() {
  install_common
  $N8N_ENABLE && install_node && install_n8n
  install_ngrok
  install_cloudflared
  log "✔ Install selesai."
}

#############################################
# START/STOP — tiap service
#############################################
start_n8n() {
  $N8N_ENABLE || { log "n8n disabled."; return; }
  local envs=(
    "N8N_PORT=${N8N_PORT}"
    "N8N_HOST=${N8N_HOST}"
    "N8N_PROTOCOL=http"
    "EXECUTIONS_PROCESS=${N8N_EXECUTIONS_PROCESS}"
    "N8N_EDITOR_BASE_URL=http://localhost:${N8N_PORT}"
    "N8N_BASIC_AUTH_ACTIVE=${N8N_BASIC_AUTH_ACTIVE}"
    "N8N_BASIC_AUTH_USER=${N8N_BASIC_AUTH_USER}"
    "N8N_BASIC_AUTH_PASSWORD=${N8N_BASIC_AUTH_PASSWORD}"
	"WEBHOOK_URL=${WEBHOOK_URL}"
	"N8N_DEFAULT_BINARY_DATA_MODE=${N8N_DEFAULT_BINARY_DATA_MODE}"
	"N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE=${N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE}"
  )
  start_cmd "n8n" "${envs[*]} n8n start"
}

start_ngrok() {
  $NGROK_ENABLE || { log "ngrok disabled."; return; }
  local base="ngrok http --region=${NGROK_REGION} ${N8N_PORT}"
  if [[ -n "$NGROK_DOMAIN" ]]; then
    base="ngrok http --region=${NGROK_REGION} --url=${NGROK_DOMAIN} ${N8N_PORT}"
  fi
  start_cmd "ngrok" "$base"
}

start_cloudflared() {
  $CLOUDFLARED_ENABLE || { return; }
  start_cmd "cloudflared" "cloudflared tunnel --no-autoupdate --url http://localhost:${N8N_PORT}"
}


stop_all() {
  stop_cmd "ngrok" || true
  stop_cmd "cloudflared" || true
  stop_cmd "n8n" || true
}

start_all() {
  start_n8n
  start_ngrok
  start_cloudflared
}

status_all() {
  status_cmd "n8n"
  status_cmd "ngrok"
  status_cmd "cloudflared"
}

#############################################
# CLI
#############################################
usage() {
  cat <<EOF
Usage: $0 <command>

Commands:
  install        Install dependencies (Node, n8n, ngrok/cloudflared)
  start          Start enabled services
  stop           Stop all services
  restart        Stop then start
  status         Show status of each service
  logs <name>    Tail logs (n8n|ngrok|cloudflared)
  env-example    Print example .env to override configs

Tips:
  - Edit variabel di bagian CONFIG, atau buat file .env di folder ini agar override.
  - .env akan di-load otomatis jika ada.
EOF
}

env_example() {
  cat <<'ENVX'
# Simpan sebagai .env di folder yang sama untuk override cepat
N8N_PORT=5678
N8N_HOST=0.0.0.0
N8N_BASIC_AUTH_ACTIVE=false
N8N_BASIC_AUTH_USER=admin
N8N_BASIC_AUTH_PASSWORD=supersecret
N8N_EXECUTIONS_PROCESS=main
N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE=true
N8N_DEFAULT_BINARY_DATA_MODE=filesystem
WEBHOOK_URL=xxxx

NGROK_ENABLE=true
NGROK_AUTHTOKEN=xxx
NGROK_REGION=ap
NGROK_DOMAIN=xxxx

CLOUDFLARED_ENABLE=false
ENVX
}

# load .env jika ada
if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  # shellcheck disable=SC2046
  export $(grep -vE '^\s*#' "${SCRIPT_DIR}/.env" | sed -E 's/\s*$//' | xargs -d '\n' -I {} echo {})
fi

cmd="${1:-}"
case "$cmd" in
  install) install_all ;;
  start) start_all ;;
  stop) stop_all ;;
  restart) stop_all; start_all ;;
  status) status_all ;;
  logs) logs_cmd "${2:-}" ;;
  env-example) env_example ;;
  ""|help|-h|--help) usage ;;
  *) log "Unknown command: $cmd"; usage; exit 1 ;;
esac
