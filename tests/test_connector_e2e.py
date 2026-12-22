#!/usr/bin/env python3
"""Uji end-to-end bridge ini lewat Streamable HTTP + bearer token.

Di box (atau dari mesin mana pun yang bisa mencapai server):

    BASE=https://<host> TOKEN=$(sudo sed -n 's/^VPS_MCP_TOKEN=//p' /opt/vps-mcp/config.env) \
      python3 tests/test_connector_e2e.py

Lokal tanpa box (server dijalankan sendiri):

    VPS_MCP_TOKEN=$(openssl rand -hex 32) VPS_MCP_PORT=8899 VPS_MCP_LOG_DIR=/tmp/vps-mcp-logs \
      python3 server.py &
    BASE=http://127.0.0.1:8899 TOKEN=<token yang sama> python3 tests/test_connector_e2e.py

Token dibaca dari environment; nilainya tidak pernah ditulis ke file ini.
Butuh `mcp` (yang membawa httpx2) — sudah ada di venv box: /opt/vps-mcp/venv/bin/python.
"""
import asyncio, json, os, sys
import httpx2
from mcp import ClientSession
from mcp.client.streamable_http import streamable_http_client

BASE = os.environ["BASE"].rstrip("/")
TOKEN = os.environ["TOKEN"]
EXPECTED_TOOLS = ["get_job", "kill_job", "list_jobs", "run_command", "server_status", "start_job"]
results = []


def payload_of(res):
    sc = getattr(res, "structured_content", None)
    if sc:
        return sc
    return json.loads(res.content[0].text)


def check(name, ok, detail=""):
    results.append((name, ok, detail))
    print(f"[{'PASS' if ok else 'FAIL'}] {name} {detail}", flush=True)


async def main():
    # 1-3. permukaan HTTP: health terbuka, endpoint MCP tertutup token
    async with httpx2.AsyncClient(timeout=15) as c:
        r = await c.get(f"{BASE}/health")
        hb = r.json() if r.status_code == 200 else {}
        check("health no-token 200", r.status_code == 200, f"-> {r.status_code} svc={hb.get('service')} v{hb.get('version')}")
        check("health tidak bocorkan token", "token" not in json.dumps(hb).lower().replace("token_configured", ""), "")

        r = await c.post(f"{BASE}/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                         headers={"Accept": "application/json, text/event-stream"})
        check("mcp no-token 401", r.status_code == 401, f"-> {r.status_code}")

        r = await c.post(f"{BASE}/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                         headers={"Authorization": "Bearer " + "0" * 64,
                                  "Accept": "application/json, text/event-stream"})
        check("mcp wrong-token 401", r.status_code == 401, f"-> {r.status_code}")

    # 4. alur MCP penuh dengan token benar
    async with httpx2.AsyncClient(headers={"Authorization": f"Bearer {TOKEN}"}, timeout=60) as http:
        async with streamable_http_client(f"{BASE}/mcp", http_client=http) as streams:
            read, write = streams[0], streams[1]
            async with ClientSession(read, write) as session:
                init = await session.initialize()
                info = init.model_dump()
                sv = info.get("serverInfo") or info.get("server_info") or {}
                pv = info.get("protocolVersion") or info.get("protocol_version")
                check("initialize", bool(sv.get("name")), f"server={sv.get('name')} v{sv.get('version')} proto={pv}")

                tools = await session.list_tools()
                names = sorted(t["name"] if isinstance(t, dict) else t.name for t in tools.tools)
                check("tools/list", names == EXPECTED_TOOLS, str(names))

                res = await session.call_tool("run_command",
                                              {"command": "echo hello-from-vps; uname -srm; id -un", "cwd": "/tmp"})
                payload = payload_of(res)
                check("run_command", payload.get("exit_code") == 0 and "hello-from-vps" in payload.get("stdout", ""),
                      f"exit={payload.get('exit_code')} out={payload.get('stdout', '').strip()!r}")

                res = await session.call_tool("run_command", {"command": "echo error-line >&2; exit 3"})
                payload = payload_of(res)
                check("run_command nonzero exit", payload.get("exit_code") == 3 and "error-line" in payload.get("stderr", ""),
                      f"exit={payload.get('exit_code')}")

                res = await session.call_tool("run_command", {"command": "sleep 5", "timeout": 1})
                payload = payload_of(res)
                check("run_command timeout kill", payload.get("timed_out") is True, f"timed_out={payload.get('timed_out')}")

                res = await session.call_tool("run_command", {"command": "pwd", "cwd": "/tmp"})
                payload = payload_of(res)
                check("run_command cwd", payload.get("cwd") == "/tmp", f"cwd={payload.get('cwd')}")

                res = await session.call_tool("start_job",
                                              {"command": "for i in 1 2 3; do echo tick-$i; sleep 0.3; done", "name": "demo"})
                job = payload_of(res)
                check("start_job", bool(job.get("ok") and job.get("id")), f"id={job.get('id')} log={job.get('log_path')}")
                await asyncio.sleep(2.5)
                res = await session.call_tool("get_job", {"job_id": job["id"], "lines": 50})
                got = payload_of(res)
                check("get_job", got.get("status") == "done" and "tick-3" in got.get("tail", ""),
                      f"status={got.get('status')} tail={got.get('tail', '').strip()!r}")

                res = await session.call_tool("start_job", {"command": "sleep 30", "name": "kill-me"})
                victim = payload_of(res)
                res = await session.call_tool("kill_job", {"job_id": victim["id"]})
                killed = payload_of(res)
                check("kill_job", killed.get("ok") is True, f"status={killed.get('status')} signal={killed.get('signal')}")

                res = await session.call_tool("list_jobs", {})
                jobs = payload_of(res)
                check("list_jobs", jobs.get("count", 0) >= 2, f"count={jobs.get('count')}")

                res = await session.call_tool("server_status", {})
                st = payload_of(res)
                check("server_status", bool(st.get("ok") and st.get("auth", {}).get("token_configured") and st.get("endpoint_path")),
                      f"version={st.get('version')} bind={st.get('bind')} cwd={st.get('default_cwd')}")

                res = await session.call_tool("get_job", {"job_id": "deadbeef0000"})
                bad = payload_of(res)
                check("get_job unknown id", bad.get("ok") is False, str(bad.get("error"))[:60])

    failed = [r for r in results if not r[1]]
    print(f"\nTOTAL {len(results)} checks, {len(results) - len(failed)} pass, {len(failed)} fail")
    sys.exit(1 if failed else 0)


asyncio.run(main())
