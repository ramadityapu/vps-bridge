#!/usr/bin/env bash
# Cek cepat bridge dari luar (tanpa perlu masuk box):
#   bash verify.sh https://<host> [token]
#   BASE=https://<host> TOKEN=<token> bash verify.sh
# Kalau token tidak dikasih, dibaca dari /opt/vps-mcp/config.env (kalau ada).
#
# Yang diuji: /health, tolak tanpa token (401), tolak token salah (401),
# initialize dengan token (200), daftar 6 tool, dan panggilan server_status.
set -uo pipefail

BASE=${1:-${BASE:-}}
TOKEN=${2:-${TOKEN:-}}
CONFIG=${VPS_MCP_CONFIG:-/opt/vps-mcp/config.env}

if [ -z "$BASE" ]; then
  echo "Pakai: bash verify.sh https://<host> [token]" >&2
  exit 2
fi
BASE=${BASE%/}
if [ -z "$TOKEN" ] && [ -r "$CONFIG" ]; then
  TOKEN=$(sed -n 's/^VPS_MCP_TOKEN=//p' "$CONFIG" | head -n1)
fi
if [ -z "$TOKEN" ]; then
  echo "Token belum ada. Isi argumen kedua atau sediakan $CONFIG di box ini." >&2
  exit 2
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
HDRS=$TMP/h; BODY=$TMP/b
pass=0; fail=0
ok() { printf '[PASS] %s %s\n' "$1" "$2"; pass=$((pass+1)); }
no() { printf '[FAIL] %s %s\n' "$1" "$2"; fail=$((fail+1)); }
code() { curl -sS -m 20 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || echo 000; }

echo "Bridge   : $BASE"
echo "Endpoint : $BASE/mcp"
echo

# 1. health tanpa token
hcode=$(code "$BASE/health")
hbody=$(curl -sS -m 15 "$BASE/health" 2>/dev/null | head -c 300)
if [ "$hcode" = "200" ]; then ok "health" "$hbody"; else no "health" "HTTP $hcode"; fi

# 2. tanpa token harus 401
c=$(code -X POST "$BASE/mcp" -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
[ "$c" = "401" ] && ok "tanpa token ditolak" "HTTP 401" || no "tanpa token ditolak" "HTTP $c (harus 401)"

# 3. token salah harus 401
c=$(code -X POST "$BASE/mcp" -H 'Authorization: Bearer 0000000000000000000000000000000000000000000000000000000000000000' \
      -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
[ "$c" = "401" ] && ok "token salah ditolak" "HTTP 401" || no "token salah ditolak" "HTTP $c (harus 401)"

# 4. initialize dengan token benar
c=$(curl -sS -m 20 -D "$HDRS" -o "$BODY" -w '%{http_code}' -X POST "$BASE/mcp" \
      -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1.0"}}}' 2>/dev/null || echo 000)
if [ "$c" = "200" ] && grep -q '"serverInfo"\|"server_info"' "$BODY"; then
  ok "initialize" "$(grep -o '"name":"[^"]*"\|"version":"[^"]*"' "$BODY" | head -2 | tr '\n' ' ')"
elif [ "$c" = "200" ]; then
  ok "initialize" "HTTP 200"
else
  no "initialize" "HTTP $c"
fi
session=$(tr -d '\r' < "$HDRS" | sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: *//p' | head -n1)

# 5. notifikasi initialized (wajib sebelum request lain di Streamable HTTP)
if [ -n "$session" ]; then
  code -X POST "$BASE/mcp" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -H "mcp-session-id: $session" \
    -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
fi

# 6. daftar tool
if [ -n "$session" ]; then
  curl -sS -m 20 -o "$BODY" -X POST "$BASE/mcp" -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H "mcp-session-id: $session" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' >/dev/null 2>&1
  missing=""
  for t in run_command start_job get_job list_jobs kill_job server_status; do
    grep -q "\"$t\"" "$BODY" || missing="$missing $t"
  done
  if [ -z "$missing" ]; then ok "tools/list" "6 tool lengkap"; else no "tools/list" "hilang:$missing"; fi

  # 7. panggil server_status
  curl -sS -m 20 -o "$BODY" -X POST "$BASE/mcp" -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H "mcp-session-id: $session" \
    -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"server_status","arguments":{}}}' >/dev/null 2>&1
  if grep -q '"token_configured"' "$BODY" && grep -q '"ok"' "$BODY"; then
    ok "tools/call server_status" "$(grep -o '"version":"[^"]*"' "$BODY" | head -1)"
  else
    no "tools/call server_status" "$(head -c 160 "$BODY")"
  fi
else
  no "session id" "header mcp-session-id tidak ada; initialize gagal"
fi

echo
echo "TOTAL: $pass pass, $fail fail"
[ "$fail" -eq 0 ] || exit 1
