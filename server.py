#!/usr/bin/env python3
"""Bridge Today -> VPS: server MCP (Streamable HTTP) untuk satu box VPS.

Dipakai sebagai connector privat (custom MCP) di Today:

    endpoint : https://<host>/mcp
    auth     : header Authorization: Bearer <token>

Token dibaca dari VPS_MCP_TOKEN atau dari file di VPS_MCP_TOKEN_FILE
(config.env izin 600). Token, private key, dan isi .env tidak pernah ada di
repo ini dan tidak boleh ditempel ke chat.

Jalankan: VPS_MCP_TOKEN=... python3 server.py
Lihat README.md untuk pemasangan lewat install.sh (systemd + Caddy).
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
SERVICE_VERSION = "1.1.0"
MAX_TAIL_BYTES = 262144  # 256 KiB terakhir dari file log job
MIN_TOKEN_LENGTH = 32


def env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        print(f"[{SERVICE_NAME}] {name} bukan angka ({raw!r}), pakai default {default}", flush=True)
        return default


def read_token() -> str:
    """Token dari VPS_MCP_TOKEN, atau dari file VPS_MCP_TOKEN_FILE kalau env kosong."""
    token = os.environ.get("VPS_MCP_TOKEN", "").strip()
    if token:
        return token
    token_file = os.environ.get("VPS_MCP_TOKEN_FILE", "").strip()
    if token_file and Path(token_file).is_file():
        for line in Path(token_file).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("VPS_MCP_TOKEN="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
            return line
    return ""


TOKEN = read_token()
if len(TOKEN) < MIN_TOKEN_LENGTH:
    raise SystemExit(
        f"Token bridge kosong atau kurang dari {MIN_TOKEN_LENGTH} karakter. "
        "Isi VPS_MCP_TOKEN (atau VPS_MCP_TOKEN_FILE) dulu; contohnya ada di config.example.env."
    )

HOST = os.environ.get("VPS_MCP_HOST", "127.0.0.1").strip() or "127.0.0.1"
PORT = env_int("VPS_MCP_PORT", 8765)
MCP_PATH = os.environ.get("VPS_MCP_PATH", "/mcp").strip() or "/mcp"
if not MCP_PATH.startswith("/"):
    MCP_PATH = "/" + MCP_PATH
HEALTH_PATH = "/health"
DEFAULT_TIMEOUT = env_int("VPS_MCP_DEFAULT_TIMEOUT", 120)
MAX_TIMEOUT = env_int("VPS_MCP_MAX_TIMEOUT", 900)
MAX_OUTPUT = env_int("VPS_MCP_MAX_OUTPUT", 20000)
DEFAULT_CWD = os.environ.get("VPS_MCP_DEFAULT_CWD", "/root").strip() or "/root"
LOG_DIR = Path(os.environ.get("VPS_MCP_LOG_DIR", "/opt/vps-mcp/logs"))
JSON_RESPONSE = os.environ.get("VPS_MCP_JSON_RESPONSE", "0").strip().lower() not in ("0", "false", "no", "off", "")
ALLOWED_HOSTS = [item.strip() for item in os.environ.get("VPS_MCP_ALLOWED_HOSTS", "").split(",") if item.strip()]
STARTED_AT = time.time()
STARTED_AT_HUMAN = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(STARTED_AT))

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


def resolve_cwd(cwd: str | None) -> Path:
    candidate = (cwd or DEFAULT_CWD).strip() or DEFAULT_CWD
    return Path(candidate).expanduser()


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
            "mcp_path": MCP_PATH,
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
async def run_command(command: str, timeout: int = DEFAULT_TIMEOUT, cwd: str = DEFAULT_CWD) -> dict[str, Any]:
    working_dir = resolve_cwd(cwd)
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
async def start_job(command: str, name: str = "", cwd: str = DEFAULT_CWD) -> dict[str, Any]:
    working_dir = resolve_cwd(cwd)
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
        "started_at": STARTED_AT_HUMAN,
        "pid": os.getpid(),
        "python": platform.python_version(),
        "kernel": platform.release(),
        "endpoint_path": MCP_PATH,
        "bind": f"{HOST}:{PORT}",
        "default_cwd": DEFAULT_CWD,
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
