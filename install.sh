#!/usr/bin/env bash
# Bridge Today -> VPS : pemasangan / operasi server MCP di box.
#
#   sudo bash install.sh              # pasang atau perbarui (aman diulang)
#   sudo bash install.sh status       # cek unit, health, versi yang jalan
#   sudo bash install.sh rotate-token # ganti token bearer + restart
#   sudo bash install.sh uninstall    # lepas unit + blok Caddy (data tetap)
#
# Variabel opsional:
#   VPS_MCP_DOMAIN=box.contoh.com   pakai domain sendiri (default: <ip>.sslip.io)
#   VPS_MCP_PORT=8765               port internal di belakang Caddy
#   VPS_MCP_SKIP_CADDY=1            jangan sentuh Caddy (pakai proxy yang sudah ada)
#   VPS_MCP_TAKEOVER=1              izinkan installer menstop proses asing di port itu
#   VPS_MCP_PURGE=1                 saat uninstall: hapus juga APP_DIR
#
# Tidak ada rahasia di file ini: token digenerate di box dan disimpan di
# $APP_DIR/config.env (izin 600) — tidak pernah dicetak ke layar/chat.
set -euo pipefail

APP_DIR=${VPS_MCP_APP_DIR:-/opt/vps-mcp}
PORT=${VPS_MCP_PORT:-8765}
UNIT=vps-mcp
SERVICE_FILE=/etc/systemd/system/$UNIT.service
CADDYFILE=/etc/caddy/Caddyfile
MARK_BEGIN='# >>> vps-mcp'
MARK_END='# <<< vps-mcp'
ACTION=${1:-install}
SRC_DIR=$(cd -- "$(dirname -- "$0")" && pwd)

log()  { printf '==> %s\n' "$*"; }
warn() { printf '!!! %s\n' "$*" >&2; }
die()  { printf 'xx  %s\n' "$*" >&2; exit 1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "Jalankan sebagai root: sudo bash $0 $ACTION"
}

token_from_config() {
  [ -f "$APP_DIR/config.env" ] || return 0
  sed -n 's/^VPS_MCP_TOKEN=//p' "$APP_DIR/config.env" | head -n1
}

public_host() {
  if [ -n "${VPS_MCP_DOMAIN:-}" ]; then
    printf '%s' "$VPS_MCP_DOMAIN"
    return 0
  fi
  local ip slug candidate resolved
  ip=$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)
  [ -n "$ip" ] || ip=$(curl -4 -fsS --max-time 10 https://ifconfig.me || true)
  printf '%s' "${ip:-}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
    || die "Gagal mendeteksi IP publik. Jalankan: sudo VPS_MCP_DOMAIN=box.contoh.com bash $0"
  slug=$(printf '%s' "$ip" | tr '.' '-')
  for candidate in "$slug.sslip.io" "$slug.nip.io"; do
    resolved=$(dig +short A "$candidate" 2>/dev/null | tail -n1 || true)
    if [ "$resolved" = "$ip" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  printf '%s' "$slug.sslip.io"
}

port_holders() {
  ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p "$" {print}' | grep -oP 'pid=\K[0-9]+' | sort -u
}

stop_foreign_holders() {
  local holders pid
  holders=$(port_holders || true)
  [ -n "$holders" ] || return 0
  if systemctl is-active --quiet "$UNIT"; then
    return 0   # port dipegang unit kita sendiri; restart di bawah akan menanganinya
  fi
  warn "Port $PORT sudah dipakai proses lain:"
  ps -o pid,ppid,etime,cmd -p $(printf '%s' "$holders" | tr '\n' ',' | sed 's/,$//') >&2 || true
  if [ "${VPS_MCP_TAKEOVER:-0}" != "1" ]; then
    die "Installer berhenti supaya proses/bridge lama tidak dimatikan diam-diam. Kalau memang mau diganti, ulangi dengan: sudo VPS_MCP_TAKEOVER=1 bash $0"
  fi
  for pid in $holders; do
    warn "Menghentikan pid $pid (VPS_MCP_TAKEOVER=1)"
    kill -TERM "$pid" 2>/dev/null || true
    sleep 1
    kill -KILL "$pid" 2>/dev/null || true
  done
  sleep 1
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  log "Memasang paket dasar"
  apt-get update -qq
  apt-get install -y -qq python3 python3-venv python3-pip curl ca-certificates \
    gnupg debian-keyring debian-archive-keyring apt-transport-https openssl dnsutils iproute2 >/dev/null

  if [ "${VPS_MCP_SKIP_CADDY:-0}" = "1" ]; then
    log "VPS_MCP_SKIP_CADDY=1 — Caddy tidak disentuh"
    return 0
  fi

  log "Memeriksa port 80/443"
  if ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -Eq ':(80|443)$'; then
    local svc
    for svc in nginx apache2 httpd; do
      if systemctl is-active --quiet "$svc" 2>/dev/null; then
        log "Menghentikan $svc agar Caddy bisa memakai port 80/443"
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
      fi
    done
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    log "Membuka 80/443 di ufw"
    ufw allow 80/tcp >/dev/null 2>&1 || true
    ufw allow 443/tcp >/dev/null 2>&1 || true
  fi

  if ! command -v caddy >/dev/null 2>&1; then
    log "Memasang Caddy"
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
      | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
      > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -qq
    apt-get install -y -qq caddy >/dev/null
  fi
}

write_app() {
  [ -f "$SRC_DIR/server.py" ] || die "server.py tidak ada di $SRC_DIR — jalankan installer dari folder yang sama dengan server.py"
  python3 -m py_compile "$SRC_DIR/server.py" || die "server.py gagal dikompilasi; salin ulang file yang utuh"

  log "Menyiapkan aplikasi di $APP_DIR"
  mkdir -p "$APP_DIR/logs"
  if [ ! -x "$APP_DIR/venv/bin/python" ]; then
    python3 -m venv "$APP_DIR/venv"
  fi
  "$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
  "$APP_DIR/venv/bin/pip" install --quiet 'mcp>=2.3,<3' 'uvicorn>=0.30'

  install -m 0644 "$SRC_DIR/server.py" "$APP_DIR/server.py"
  log "server.py terpasang (sha256 $(sha256sum "$APP_DIR/server.py" | cut -c1-16)…)"
}

write_config() {
  local token
  if [ ! -f "$APP_DIR/config.env" ]; then
    token=$(openssl rand -hex 32)
    {
      printf 'VPS_MCP_TOKEN=%s\n' "$token"
      cat <<'CFG'
VPS_MCP_HOST=127.0.0.1
VPS_MCP_PORT=8765
VPS_MCP_PATH=/mcp
VPS_MCP_DEFAULT_TIMEOUT=120
VPS_MCP_MAX_TIMEOUT=900
VPS_MCP_MAX_OUTPUT=20000
VPS_MCP_DEFAULT_CWD=/root
VPS_MCP_LOG_DIR=/opt/vps-mcp/logs
# 1 = balas JSON polos, 0 = balas text/event-stream (default SDK)
VPS_MCP_JSON_RESPONSE=0
# Opsional: daftar Host header yang diterima, pisahkan dengan koma
# VPS_MCP_ALLOWED_HOSTS=
CFG
    } > "$APP_DIR/config.env"
    log "config.env baru dibuat (token 64 hex, izin 600)"
  else
    token=$(sed -n 's/^VPS_MCP_TOKEN=//p' "$APP_DIR/config.env" | head -n1)
    if [ "${#token}" -lt 32 ]; then
      warn "config.env ada tapi token kurang dari 32 karakter — token baru dibuat"
      sed -i "s|^VPS_MCP_TOKEN=.*|VPS_MCP_TOKEN=$(openssl rand -hex 32)|" "$APP_DIR/config.env"
    else
      log "config.env sudah ada, dibiarkan (token lama tetap dipakai)"
    fi
  fi
  # port boleh dikustom lewat env installer
  if [ "$PORT" != "8765" ]; then
    sed -i "s|^VPS_MCP_PORT=.*|VPS_MCP_PORT=$PORT|" "$APP_DIR/config.env"
  fi
  chmod 600 "$APP_DIR/config.env"
}

write_unit() {
  log "Menulis unit systemd ($UNIT)"
  cat > "$SERVICE_FILE" <<UNIT
[Unit]
Description=VPS MCP bridge (Streamable HTTP shell server untuk Today)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$APP_DIR/config.env
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/server.py
Restart=always
RestartSec=3
KillMode=control-group

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable "$UNIT" >/dev/null 2>&1 || true
  systemctl restart "$UNIT"
  sleep 1
  systemctl is-active --quiet "$UNIT" || {
    journalctl -u "$UNIT" -n 30 --no-pager >&2 || true
    die "Unit $UNIT tidak jalan. Cek log di atas."
  }
}

write_caddy() {
  if [ "${VPS_MCP_SKIP_CADDY:-0}" = "1" ]; then
    warn "VPS_MCP_SKIP_CADDY=1 — tambahkan sendiri: reverse_proxy 127.0.0.1:$PORT (lihat deploy/Caddyfile.example)"
    return 0
  fi
  local host backup
  host=$(public_host)
  log "Mengatur Caddy untuk $host"
  touch "$CADDYFILE"
  backup=$(mktemp /tmp/caddyfile.XXXXXX)
  cp "$CADDYFILE" "$backup"
  sed -i "\|$MARK_BEGIN|,\|$MARK_END|d" "$CADDYFILE"
  {
    printf '%s\n' "$MARK_BEGIN"
    printf '%s {\n' "$host"
    printf '\tencode zstd gzip\n'
    printf '\treverse_proxy 127.0.0.1:%s\n' "$PORT"
    printf '}\n'
    printf '%s\n' "$MARK_END"
  } >> "$CADDYFILE"

  if ! caddy validate --config "$CADDYFILE" >/dev/null 2>&1; then
    cp "$backup" "$CADDYFILE"
    caddy validate --config "$CADDYFILE" 2>&1 | tail -5 >&2 || true
    die "Caddyfile hasil suntingan tidak valid (sudah dikembalikan ke kondisi semula). Cek apakah sudah ada blok lain untuk $host."
  fi
  rm -f "$backup"
  systemctl enable caddy >/dev/null 2>&1 || true
  systemctl restart caddy
  printf '%s' "$host"
}

self_test() {
  local host=$1 token no_token token_ok session tools_ok
  token=$(token_from_config)
  log "Menunggu HTTPS untuk $host"
  local i
  for i in $(seq 1 30); do
    if curl -fsS --max-time 5 "https://$host/health" >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done

  no_token=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "https://$host/mcp" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' || true)

  token_ok=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "https://$host/mcp" \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"install-check","version":"1.0"}}}' || true)

  session=$(curl -sS -D - -o /dev/null --max-time 15 -X POST "https://$host/mcp" \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"install-check","version":"1.0"}}}' \
    | tr -d '\r' | sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: *//p' | head -n1 || true)

  tools_ok="-"
  if [ -n "$session" ]; then
    curl -sS -o /dev/null --max-time 15 -X POST "https://$host/mcp" \
      -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' -H "mcp-session-id: $session" \
      -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' || true
    body=$(curl -sS --max-time 15 -X POST "https://$host/mcp" \
      -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' -H "mcp-session-id: $session" \
      -d '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' || true)
    if printf '%s' "$body" | grep -q 'run_command' && printf '%s' "$body" | grep -q 'server_status'; then
      tools_ok="OK"
    else
      tools_ok="GAGAL"
    fi
  fi

  echo
  echo "================ RINGKASAN ================"
  echo "Endpoint MCP   : https://$host/mcp"
  echo "Health         : https://$host/health"
  echo "Header auth    : Authorization"
  echo "Token          : $APP_DIR/config.env (izin 600) — lihat: sudo cat $APP_DIR/config.env"
  echo "Uji tanpa token: HTTP $no_token (harus 401)"
  echo "Uji pakai token: HTTP $token_ok (harus 200)"
  echo "Daftar tool    : $tools_ok"
  echo "==========================================="
  echo
  echo "Langkah di Today: Settings -> Connected apps -> custom MCP"
  echo "  URL   : https://$host/mcp"
  echo "  Header: Authorization -> Bearer <token dari config.env> (tempel di kartu, bukan di chat)"
  echo

  [ "$no_token" = "401" ] || die "Tanpa token harus 401, dapat: $no_token"
  [ "$token_ok" = "200" ] || die "Dengan token harus 200, dapat: $token_ok. Cek: journalctl -u $UNIT -n 50 --no-pager"
  [ "$tools_ok" = "OK" ] || warn "Daftar tool belum terbaca lewat curl; cek manual dengan verify.sh"
}

do_install() {
  require_root
  install_packages
  stop_foreign_holders
  write_app
  write_config
  write_unit
  local host
  if [ "${VPS_MCP_SKIP_CADDY:-0}" = "1" ]; then
    host=${VPS_MCP_DOMAIN:-$(public_host)}
    warn "Caddy dilewati; pastikan https://$host/mcp sudah di-proxy ke 127.0.0.1:$PORT"
  else
    host=$(write_caddy)
  fi
  self_test "$host"
}

do_status() {
  require_root
  echo "Unit          : $(systemctl is-active $UNIT 2>/dev/null || true) / $(systemctl is-enabled $UNIT 2>/dev/null || true)"
  echo "Unit terpasang: $([ -f $SERVICE_FILE ] && echo yes || echo no)"
  echo "App dir       : $APP_DIR ($([ -f $APP_DIR/server.py ] && echo ada server.py || echo kosong))"
  echo "config.env    : $([ -f $APP_DIR/config.env ] && stat -c '%a %U:%G' $APP_DIR/config.env || echo belum ada)"
  local host
  host=${VPS_MCP_DOMAIN:-$(public_host 2>/dev/null || true)}
  if [ -n "$host" ]; then
    echo "Health        : $(curl -fsS --max-time 10 "https://$host/health" 2>/dev/null || echo 'tidak bisa dihubungi')"
    echo "Endpoint      : https://$host/mcp"
  fi
  echo "Caddy blok    : $(grep -c "$MARK_BEGIN" $CADDYFILE 2>/dev/null || echo 0) (vps-mcp)"
  echo
  echo "--- 15 baris log terakhir ---"
  journalctl -u "$UNIT" -n 15 --no-pager 2>/dev/null || true
}

do_rotate_token() {
  require_root
  [ -f "$APP_DIR/config.env" ] || die "config.env belum ada; jalankan install dulu"
  sed -i "s|^VPS_MCP_TOKEN=.*|VPS_MCP_TOKEN=$(openssl rand -hex 32)|" "$APP_DIR/config.env"
  chmod 600 "$APP_DIR/config.env"
  systemctl restart "$UNIT"
  sleep 1
  systemctl is-active --quiet "$UNIT" || die "Unit $UNIT gagal jalan setelah rotate"
  log "Token baru sudah ditulis ke $APP_DIR/config.env"
  echo "    Lihat nilainya di box: sudo sed -n 's/^VPS_MCP_TOKEN=//p' $APP_DIR/config.env"
  echo "    Lalu tempel ulang di kartu koneksi custom MCP Today (bukan di chat)."
  echo "    Uji: sudo bash $0 status"
}

do_uninstall() {
  require_root
  systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload
  if [ -f "$CADDYFILE" ] && grep -q "$MARK_BEGIN" "$CADDYFILE"; then
    sed -i "\|$MARK_BEGIN|,\|$MARK_END|d" "$CADDYFILE"
    if caddy validate --config "$CADDYFILE" >/dev/null 2>&1; then
      systemctl restart caddy || true
      log "Blok Caddy $UNIT dilepas"
    else
      warn "Caddyfile tidak valid setelah blok dilepas; cek manual: caddy validate --config $CADDYFILE"
    fi
  fi
  if [ "${VPS_MCP_PURGE:-1}" = "1" ]; then
    log "Menghapus $APP_DIR (termasuk config.env)"
    rm -rf "$APP_DIR"
  else
    log "Data di $APP_DIR dibiarkan"
  fi
  log "Uninstall selesai. Koneksi custom MCP di Today sebaiknya dihapus juga."
}

case "$ACTION" in
  install|update) do_install ;;
  status)         do_status ;;
  rotate-token)   do_rotate_token ;;
  uninstall)      do_uninstall ;;
  -h|--help|help)
    sed -n '2,18p' "$0"
    ;;
  *) die "Perintah tidak dikenal: $ACTION (pakai: install | status | rotate-token | uninstall)" ;;
esac
