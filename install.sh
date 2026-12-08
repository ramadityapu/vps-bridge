#!/usr/bin/env bash
# VPS MCP connector — pemasangan sekali jalan.
#
# Server MCP (Streamable HTTP) untuk satu box VPS, dipakai sebagai connector
# privat di Today. TLS diterminasi Caddy di port 443; token bearer dibuat di box.
#
# Jalan di Ubuntu 22.04 / 24.04 sebagai root:
#   sudo bash install.sh
# Domain sendiri (kalau sudah ada A record ke box):
#   sudo VPS_MCP_DOMAIN=box.contoh.com bash install.sh
#
# Tidak ada rahasia di file ini: token digenerate di box dan disimpan di
# $APP_DIR/config.env (izin 600).
set -euo pipefail

# Penjaga: tempelan yang terpotong harus gagal di awal, bukan setengah jalan.
INSTALL_SENTINEL='# end-of-install.sh'
if [ -f "$0" ] && ! tail -n3 "$0" | tr -d '\r' | grep -qx "$INSTALL_SENTINEL"; then
  echo "install.sh tidak lengkap: baris sentinel di akhir file tidak ditemukan." >&2
  echo "Salin ulang seluruh isi file, lalu cek: tail -1 $0 ; wc -l $0" >&2
  exit 1
fi

APP_DIR=/opt/vps-mcp
PORT=8765

if [ "$(id -u)" -ne 0 ]; then
  echo "Jalankan sebagai root." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "==> Memasang paket dasar"
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip curl ca-certificates \
  gnupg debian-keyring debian-archive-keyring apt-transport-https openssl dnsutils >/dev/null

echo "==> Memilih hostname HTTPS"
if [ -n "${VPS_MCP_DOMAIN:-}" ]; then
  HOST="$VPS_MCP_DOMAIN"
else
  IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)
  if [ -z "${IP:-}" ]; then
    IP=$(curl -4 -fsS --max-time 10 https://ifconfig.me || true)
  fi
  if ! echo "${IP:-}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "Gagal mendeteksi IP publik. Jalankan ulang dengan: VPS_MCP_DOMAIN=box.contoh.com bash install.sh" >&2
    exit 1
  fi
  SLUG=$(echo "$IP" | tr '.' '-')
  HOST="${SLUG}.sslip.io"
  for candidate in "${SLUG}.sslip.io" "${SLUG}.nip.io"; do
    resolved=$(dig +short A "$candidate" 2>/dev/null | tail -n1 || true)
    if [ "$resolved" = "$IP" ]; then
      HOST="$candidate"
      break
    fi
  done
fi

echo "==> Memeriksa port 80/443"
if ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -Eq ':(80|443)$'; then
  for svc in nginx apache2 httpd; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
      echo "    menghentikan $svc agar Caddy bisa memakai port 80/443"
      systemctl disable --now "$svc" >/dev/null 2>&1 || true
    fi
  done
fi

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  echo "==> Membuka 80/443 di ufw"
  ufw allow 80/tcp >/dev/null 2>&1 || true
  ufw allow 443/tcp >/dev/null 2>&1 || true
fi

if ! command -v caddy >/dev/null 2>&1; then
  echo "==> Memasang Caddy"
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
  apt-get install -y -qq caddy >/dev/null
fi

echo "==> Menyiapkan aplikasi di $APP_DIR"
mkdir -p "$APP_DIR/logs"
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet 'mcp>=2.3,<3' 'uvicorn>=0.30'

cat > "$APP_DIR/server.py" <<'PYEOF'
#!/usr/bin/env python3
"""Server MCP (Streamable HTTP) untuk menjalankan perintah di satu box VPS.

Dipakai sebagai connector privat di Today:

    endpoint : https://<host>/mcp
    auth     : header Authorization: Bearer <token>

Token dibaca dari environment (VPS_MCP_TOKEN) yang diisi config.env izin 600.
Token, private key, dan isi .env tidak pernah ada di repo ini.

Jalankan: VPS_MCP_TOKEN=... python3 server.py
"""

from __future__ import annotations

import asyncio
import hmac
import os
import platform
import signal
import time
import uuid
from pathlib import Path
from typing import Any, Iterable

import uvicorn
from mcp.server.mcpserver import MCPServer
from mcp.server.transport_security import TransportSecuritySettings
from mcp.types import ToolAnnotations
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.types import ASGIApp, Receive, Scope, Send

SERVICE_NAME = "vps-mcp"
SERVICE_VERSION = "1.0.0"
MAX_TAIL_BYTES = 262144  # 256 KiB terakhir dari file log job


def env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        print(f"[{SERVICE_NAME}] {name} bukan angka ({raw!r}), pakai default {default}", flush=True)
        return default


TOKEN = os.environ.get("VPS_MCP_TOKEN", "").strip()
if len(TOKEN) < 32:
    raise SystemExit(
        "VPS_MCP_TOKEN kosong atau kurang dari 32 karakter. "
        "Isi dulu config.env (lihat config.example.env) sebelum menjalankan server."
    )

HOST = os.environ.get("VPS_MCP_HOST", "127.0.0.1").strip() or "127.0.0.1"
PORT = env_int("VPS_MCP_PORT", 8765)
MCP_PATH = os.environ.get("VPS_MCP_PATH", "/mcp").strip() or "/mcp"
HEALTH_PATH = "/health"
DEFAULT_TIMEOUT = env_int("VPS_MCP_DEFAULT_TIMEOUT", 120)
MAX_TIMEOUT = env_int("VPS_MCP_MAX_TIMEOUT", 900)
MAX_OUTPUT = env_int("VPS_MCP_MAX_OUTPUT", 20000)
LOG_DIR = Path(os.environ.get("VPS_MCP_LOG_DIR", "/opt/vps-mcp/logs"))
JSON_RESPONSE = os.environ.get("VPS_MCP_JSON_RESPONSE", "0").strip().lower() not in ("0", "false", "no", "off", "")
ALLOWED_HOSTS = [item.strip() for item in os.environ.get("VPS_MCP_ALLOWED_HOSTS", "").split(",") if item.strip()]
STARTED_AT = time.time()

try:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
except OSError as exc:  # pragma: no cover - hanya muncul kalau path tidak bisa ditulis
    print(f"[{SERVICE_NAME}] tidak bisa membuat log dir {LOG_DIR}: {exc}", flush=True)


def build_transport_security() -> TransportSecuritySettings:
    """Caddy yang menerminasi TLS, jadi Host header = hostname publik box.

    Pengecekan Host/Origin hanya dinyalakan kalau VPS_MCP_ALLOWED_HOSTS diisi.
    """
    if ALLOWED_HOSTS:
        return TransportSecuritySettings(
            enable_dns_rebinding_protection=True,
            allowed_hosts=ALLOWED_HOSTS,
            allowed_origins=[],
        )
    return TransportSecuritySettings(enable_dns_rebinding_protection=False)


def clip(text: str) -> tuple[str, bool]:
    if len(text) <= MAX_OUTPUT:
        return text, False
    return text[:MAX_OUTPUT] + "\n...[dipotong]", True


def clamp_timeout(value: Any) -> int:
    try:
        number = int(value)
    except (TypeError, ValueError):
        number = DEFAULT_TIMEOUT
    return max(1, min(number, MAX_TIMEOUT))


def tail_lines(path: Path, lines: int, max_bytes: int = MAX_TAIL_BYTES) -> str:
    if not path.exists():
        return ""
    with path.open("rb") as handle:
        handle.seek(0, os.SEEK_END)
        size = handle.tell()
        handle.seek(max(0, size - max_bytes))
        data = handle.read().decode("utf-8", "replace")
    return "\n".join(data.splitlines()[-max(1, lines):])


JOBS: dict[str, dict[str, Any]] = {}


def job_status(job: dict[str, Any]) -> str:
    proc = job["proc"]
    if proc.returncode is None:
        return "running"
    return "done" if proc.returncode == 0 else "failed"


async def _reap(handle: Any, proc: Any) -> None:
    await proc.wait()
    try:
        handle.close()
    except Exception:
        pass


def _job_view(job: dict[str, Any]) -> dict[str, Any]:
    return {
        "id": job["id"],
        "name": job.get("name"),
        "command": job["command"],
        "cwd": job["cwd"],
        "status": job_status(job),
        "exit_code": job["proc"].returncode,
        "pid": job["proc"].pid,
        "started_at": job["started_at"],
        "log_path": job["log_path"],
    }


server = MCPServer(
    name=SERVICE_NAME,
    title="VPS Shell (MCP)",
    description="Jalankan perintah shell dan job latar di satu box VPS lewat MCP Streamable HTTP.",
    instructions=(
        "Server ini menjalankan perintah shell di satu box VPS milik pemilik token. "
        "Pakai run_command untuk perintah pendek (output ikut balik), start_job + get_job untuk "
        "perintah panjang (log ditulis ke file), list_jobs/server_status untuk cek keadaan, "
        "kill_job untuk menghentikan job. Private key dan isi .env tetap di box dan tidak boleh "
        "dibaca lewat tool ini tanpa persetujuan pemiliknya."
    ),
    version=SERVICE_VERSION,
)


@server.custom_route(HEALTH_PATH, methods=["GET"], include_in_schema=False)
async def health(_: Request) -> Response:
    """Liveness check tanpa token; tidak membocorkan nilai rahasia apa pun."""
    return JSONResponse(
        {
            "ok": True,
            "service": SERVICE_NAME,
            "version": SERVICE_VERSION,
            "unix_time": time.time(),
            "uptime_seconds": int(time.time() - STARTED_AT),
            "jobs_running": sum(1 for job in JOBS.values() if job_status(job) == "running"),
        }
    )


@server.tool(
    name="run_command",
    description=(
        "Jalankan satu perintah shell di box (bash -lc) dan tunggu sampai selesai. "
        "Pakai untuk perintah pendek; kalau perintahnya lama pakai start_job."
    ),
    annotations=ToolAnnotations(read_only_hint=False, destructive_hint=True, idempotent_hint=False),
)
async def run_command(command: str, timeout: int = DEFAULT_TIMEOUT, cwd: str = "/root") -> dict[str, Any]:
    working_dir = Path(cwd)
    if not working_dir.is_dir():
        return {"ok": False, "error": f"cwd tidak ada: {cwd}"}

    limit = clamp_timeout(timeout)
    started = time.time()
    try:
        proc = await asyncio.create_subprocess_exec(
            "/bin/bash",
            "-lc",
            command,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            cwd=str(working_dir),
            start_new_session=True,
        )
    except OSError as exc:
        return {"ok": False, "error": f"tidak bisa menjalankan perintah: {exc}"}

    timed_out = False
    try:
        out, err = await asyncio.wait_for(proc.communicate(), timeout=limit)
    except asyncio.TimeoutError:
        timed_out = True
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
        out, err = await proc.communicate()

    stdout, cut_a = clip(out.decode("utf-8", "replace"))
    stderr, cut_b = clip(err.decode("utf-8", "replace"))
    exit_code = proc.returncode if proc.returncode is not None else -1
    return {
        "ok": exit_code == 0 and not timed_out,
        "command": command,
        "cwd": str(working_dir),
        "exit_code": exit_code,
        "stdout": stdout,
        "stderr": stderr,
        "timed_out": timed_out,
        "truncated": cut_a or cut_b,
        "duration_ms": int((time.time() - started) * 1000),
    }


@server.tool(
    name="start_job",
    description="Mulai perintah shell di latar belakang. Balikannya berisi id job dan path log; ambil hasilnya dengan get_job.",
    annotations=ToolAnnotations(read_only_hint=False, destructive_hint=True, idempotent_hint=False),
)
async def start_job(command: str, name: str = "", cwd: str = "/root") -> dict[str, Any]:
    working_dir = Path(cwd)
    if not working_dir.is_dir():
        return {"ok": False, "error": f"cwd tidak ada: {cwd}"}

    job_id = uuid.uuid4().hex[:12]
    log_path = LOG_DIR / f"{job_id}.log"
    handle = log_path.open("ab", buffering=0)
    try:
        proc = await asyncio.create_subprocess_exec(
            "/bin/bash",
            "-lc",
            command,
            stdout=handle,
            stderr=asyncio.subprocess.STDOUT,
            cwd=str(working_dir),
            start_new_session=True,
        )
    except OSError as exc:
        handle.close()
        return {"ok": False, "error": f"tidak bisa mulai job: {exc}"}

    JOBS[job_id] = {
        "id": job_id,
        "name": name or None,
        "command": command,
        "cwd": str(working_dir),
        "proc": proc,
        "started_at": time.time(),
        "log_path": str(log_path),
    }
    asyncio.ensure_future(_reap(handle, proc))
    return {"ok": True, "id": job_id, "log_path": str(log_path), "pid": proc.pid, "status": "running"}


@server.tool(
    name="get_job",
    description="Cek status satu job dan baca ekor log-nya.",
    annotations=ToolAnnotations(read_only_hint=True, idempotent_hint=True),
)
async def get_job(job_id: str, lines: int = 200) -> dict[str, Any]:
    wanted = max(1, min(int(lines or 200), 2000))
    job = JOBS.get(job_id)
    if job is None:
        orphan = LOG_DIR / f"{job_id}.log"
        if orphan.exists():
            text, cut = clip(tail_lines(orphan, wanted))
            return {
                "ok": True,
                "id": job_id,
                "status": "orphaned",
                "note": "job ini tidak ada di memori server (server pernah restart); cuma log yang tersisa.",
                "log_path": str(orphan),
                "truncated": cut,
                "tail": text,
            }
        return {"ok": False, "error": f"job tidak dikenal: {job_id}"}

    view = _job_view(job)
    text, cut = clip(tail_lines(Path(job["log_path"]), wanted))
    view.update({"ok": True, "truncated": cut, "tail": text})
    return view


@server.tool(
    name="list_jobs",
    description="Daftar job yang pernah dijalankan server ini, terbaru dulu.",
    annotations=ToolAnnotations(read_only_hint=True, idempotent_hint=True),
)
async def list_jobs(limit: int = 20) -> dict[str, Any]:
    count = max(1, min(int(limit or 20), 200))
    items = sorted(JOBS.values(), key=lambda item: item["started_at"], reverse=True)[:count]
    return {"ok": True, "count": len(items), "jobs": [_job_view(job) for job in items]}


@server.tool(
    name="kill_job",
    description="Hentikan satu job yang masih jalan (SIGTERM ke seluruh process group).",
    annotations=ToolAnnotations(read_only_hint=False, destructive_hint=True, idempotent_hint=False),
)
async def kill_job(job_id: str) -> dict[str, Any]:
    job = JOBS.get(job_id)
    if job is None:
        return {"ok": False, "error": f"job tidak dikenal: {job_id}"}
    proc = job["proc"]
    if proc.returncode is None:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
        except ProcessLookupError:
            pass
    return {"ok": True, "id": job_id, "status": job_status(job), "signal": "SIGTERM"}


@server.tool(
    name="server_status",
    description="Status server connector: versi, uptime, batas output/timeout, dan jumlah job.",
    annotations=ToolAnnotations(read_only_hint=True, idempotent_hint=True),
)
async def server_status() -> dict[str, Any]:
    return {
        "ok": True,
        "service": SERVICE_NAME,
        "version": SERVICE_VERSION,
        "unix_time": time.time(),
        "uptime_seconds": int(time.time() - STARTED_AT),
        "python": platform.python_version(),
        "kernel": platform.release(),
        "endpoint_path": MCP_PATH,
        "bind": f"{HOST}:{PORT}",
        "log_dir": str(LOG_DIR),
        "limits": {
            "default_timeout_seconds": DEFAULT_TIMEOUT,
            "max_timeout_seconds": MAX_TIMEOUT,
            "max_output_characters": MAX_OUTPUT,
        },
        "auth": {"scheme": "bearer", "token_configured": True},
        "jobs": {
            "total": len(JOBS),
            "running": sum(1 for job in JOBS.values() if job_status(job) == "running"),
        },
    }


class BearerAuthMiddleware:
    """Wajibkan `Authorization: Bearer <token>` (token telanjang juga diterima).

    Health check dibiarkan terbuka supaya Caddy dan monitoring mudah mengecek box.
    """

    def __init__(self, app: ASGIApp, token: str, open_paths: Iterable[str] = (HEALTH_PATH,)):
        self.app = app
        self.token = token.encode("utf-8")
        self.open_paths = set(open_paths)

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        if scope.get("path", "/") in self.open_paths:
            await self.app(scope, receive, send)
            return

        supplied = ""
        for key, value in scope.get("headers", []):
            if key.lower() == b"authorization":
                supplied = value.decode("latin-1").strip()
                break

        candidate = ""
        if supplied:
            parts = supplied.split(None, 1)
            if len(parts) == 2 and parts[0].lower() in ("bearer", "token"):
                candidate = parts[1].strip()
            else:
                candidate = supplied

        if not candidate or not hmac.compare_digest(candidate.encode("utf-8"), self.token):
            response = JSONResponse(
                {"error": "invalid_token", "detail": "Authorization: Bearer <token> wajib."},
                status_code=401,
                headers={"WWW-Authenticate": 'Bearer realm="vps-mcp", error="invalid_token"'},
            )
            await response(scope, receive, send)
            return

        await self.app(scope, receive, send)


def build_app() -> ASGIApp:
    inner = server.streamable_http_app(
        streamable_http_path=MCP_PATH,
        json_response=JSON_RESPONSE,
        transport_security=build_transport_security(),
    )
    return BearerAuthMiddleware(inner, TOKEN)


def main() -> None:
    print(
        f"[{SERVICE_NAME}] v{SERVICE_VERSION} siap di http://{HOST}:{PORT}{MCP_PATH} "
        f"(json_response={JSON_RESPONSE}, log_dir={LOG_DIR})",
        flush=True,
    )
    uvicorn.run(build_app(), host=HOST, port=PORT, log_level=os.environ.get("VPS_MCP_LOG_LEVEL", "info"), lifespan="on")


if __name__ == "__main__":
    main()
PYEOF

echo "==> Menulis konfigurasi"
if [ ! -f "$APP_DIR/config.env" ]; then
  printf 'VPS_MCP_TOKEN=%s\n' "$(openssl rand -hex 32)" > "$APP_DIR/config.env"
  cat >> "$APP_DIR/config.env" <<'CFG'
VPS_MCP_HOST=127.0.0.1
VPS_MCP_PORT=8765
VPS_MCP_PATH=/mcp
VPS_MCP_DEFAULT_TIMEOUT=120
VPS_MCP_MAX_TIMEOUT=900
VPS_MCP_MAX_OUTPUT=20000
VPS_MCP_LOG_DIR=/opt/vps-mcp/logs
# 1 = balas JSON polos, 0 = balas text/event-stream (default SDK)
VPS_MCP_JSON_RESPONSE=0
# Opsional: daftar Host header yang diterima, pisahkan dengan koma
# VPS_MCP_ALLOWED_HOSTS=
CFG
else
  echo "    config.env sudah ada, dibiarkan (token lama tetap dipakai)"
fi
chmod 600 "$APP_DIR/config.env"

echo "==> Menulis unit systemd"
cat > /etc/systemd/system/vps-mcp.service <<UNIT
[Unit]
Description=VPS MCP connector (Streamable HTTP shell server)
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
systemctl enable vps-mcp >/dev/null 2>&1 || true
systemctl restart vps-mcp

echo "==> Mengatur Caddy untuk $HOST"
touch /etc/caddy/Caddyfile
sed -i '/# >>> vps-mcp/,/# <<< vps-mcp/d' /etc/caddy/Caddyfile
cat >> /etc/caddy/Caddyfile <<CADDY
# >>> vps-mcp
$HOST {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$PORT
}
# <<< vps-mcp
CADDY
caddy validate --config /etc/caddy/Caddyfile >/dev/null

systemctl enable caddy >/dev/null 2>&1 || true
systemctl restart caddy

echo "==> Menunggu HTTPS untuk $HOST"
reachable=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 "https://$HOST/health" >/dev/null 2>&1; then
    reachable=1
    break
  fi
  sleep 2
done

if [ "$reachable" -eq 1 ]; then
  health_label=OK
else
  health_label="BELUM OK"
fi

echo "==> Uji auth di endpoint MCP"
no_token_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "https://$HOST/mcp" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' || true)

token=$(sed -n 's/^VPS_MCP_TOKEN=//p' "$APP_DIR/config.env")
with_token_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "https://$HOST/mcp" \
  -H "Authorization: Bearer $token" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"install-check","version":"1.0"}}}' || true)

echo
echo "================ RINGKASAN ================"
echo "Endpoint MCP : https://$HOST/mcp"
echo "Health       : https://$HOST/health ($health_label)"
echo "Header auth  : Authorization"
echo "Token        : ada di $APP_DIR/config.env (izin 600) — lihat dengan: sudo cat $APP_DIR/config.env"
echo "Uji tanpa token : HTTP $no_token_code (harus 401)"
echo "Uji pakai token : HTTP $with_token_code (harus 200)"
echo "==========================================="
echo
echo "Langkah berikutnya di Today:"
echo "  Settings -> Connected apps -> tambah custom MCP, endpoint https://$HOST/mcp,"
echo "  header 'Authorization', nilainya 'Bearer <token dari config.env>'."
echo "  Nilai token ditempel di kartu koneksi, jangan lewat chat."
echo

if [ "$reachable" -ne 1 ]; then
  echo "Health check HTTPS gagal. Cek:"
  echo "  systemctl status vps-mcp caddy --no-pager -l | tail -30"
  echo "  journalctl -u vps-mcp -n 30 --no-pager"
  echo "  journalctl -u caddy -n 30 --no-pager"
  echo "Pastikan port 80 dan 443 terbuka di firewall provider (Security Group / Network ACL)."
  exit 1
fi

if [ "$no_token_code" != "401" ] || [ "$with_token_code" != "200" ]; then
  echo "Uji auth tidak sesuai harapan (tanpa token: $no_token_code, pakai token: $with_token_code)." >&2
  echo "Cek log: journalctl -u vps-mcp -n 50 --no-pager" >&2
  exit 1
fi

echo "Selesai. Kirim hanya URL endpoint di atas ke chat; token tetap di config.env."

# end-of-install.sh
