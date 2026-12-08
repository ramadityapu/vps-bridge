# VPS Bridge

Server **MCP (Model Context Protocol) remote** untuk satu box VPS.

> Repo: `ramadityapu/vps-bridge`. Nama internal yang dipasang di box tetap `vps-mcp`
> (unit `vps-mcp.service`, direktori `/opt/vps-mcp`, variabel `VPS_MCP_*`), jadi catatan lama
> soal path dan service masih berlaku. Setelah dipasang, Today bisa
memanggil tool-nya lewat connector privat dan menjalankan perintah shell di box — tanpa SSH dari
luar, tanpa private key atau token yang pernah lewat chat.

Repo ini menggantikan pendekatan lama `freemilk-vps-shell` (REST `/exec` + OpenAPI). Yang berubah:
yang diekspos sekarang benar-benar server MCP, bukan REST API biasa, sehingga Today bisa
mendaftarkannya sebagai custom MCP connector.

## Arsitektur

```
Today (connector privat MCP)
        |  HTTPS 443 + Authorization: Bearer <token>
        v
   Caddy (TLS otomatis, di box)
        |  reverse_proxy 127.0.0.1:8765
        v
 server.py (Python + mcp SDK, Streamable HTTP, endpoint /mcp)
        |  bash -lc
        v
   proses di box
```

- Endpoint MCP: `https://<host>/mcp` (Streamable HTTP).
- Health check tanpa token: `https://<host>/health`.
- Token bearer **dibuat saat install di box** (`openssl rand -hex 32`) dan disimpan di
  `/opt/vps-mcp/config.env` dengan izin `600`. Token itu tidak ada di repo, tidak dicetak oleh
  installer, dan tidak boleh ditempel ke chat.
- Server hanya mendengarkan di `127.0.0.1:8765`; tidak ada port aplikasi yang terbuka ke internet.

## Isi repo

| File | Keterangan |
| --- | --- |
| `server.py` | Server MCP-nya: `run_command`, `start_job`, `get_job`, `list_jobs`, `kill_job`, `server_status`, plus `/health` dan middleware bearer token. |
| `install.sh` | Pemasangan sekali jalan di box (paket, venv, token, systemd, Caddy, uji auth). Isi `server.py` yang ditulis ke box identik dengan file di repo. |
| `requirements.txt` | Dependensi: `mcp>=2.3,<3`, `uvicorn`. |
| `config.example.env` | Contoh `config.env` (tanpa token asli). |
| `deploy/vps-mcp.service` | Salinan referensi unit systemd. |
| `deploy/Caddyfile.example` | Salinan referensi blok Caddy. |
| `.gitignore` | Menjaga `.env`, `config.env`, log, dan venv tetap di luar repo. |

## Pemasangan di box (sekali)

Prasyarat: Ubuntu 22.04/24.04, akses root, port 80 dan 443 terbuka di firewall provider
(Security Group / Network ACL), dan box punya IP publik.

```bash
# di box
git clone https://github.com/ramadityapu/vps-bridge.git
cd vps-bridge
sudo bash install.sh
```

Kalau sudah punya domain yang A record-nya menunjuk ke box:

```bash
sudo VPS_MCP_DOMAIN=box.contoh.com bash install.sh
```

Kalau tidak ada domain, installer mendeteksi IP publik dan memakai hostname gaya
`203-0-113-10.sslip.io` yang TLS-nya tetap valid.

Yang dilakukan installer:

1. memasang paket dasar, menghentikan nginx/apache kalau memegang port 80/443, memasang Caddy;
2. membuat venv di `/opt/vps-mcp/venv` dan memasang dependensi;
3. menulis `/opt/vps-mcp/server.py` (sama persis dengan versi di repo);
4. membuat `/opt/vps-mcp/config.env` izin `600` berisi token 64 hex, kalau belum ada
   (re-install tidak menimpa token lama);
5. menulis unit `vps-mcp.service`, mengaktifkan dan menjalankannya;
6. menambahkan blok Caddy bertanda `# >>> vps-mcp` / `# <<< vps-mcp` lalu me-restart Caddy;
7. menguji sendiri: `https://<host>/health` harus OK, `POST https://<host>/mcp` **tanpa** token
   harus `401`, dan `initialize` **dengan** token harus `200`. Kalau salah satu tidak sesuai,
   installer berhenti dengan pesan error.

Installer mencetak ringkasan: endpoint MCP, status health, hasil dua uji auth, dan lokasi file
token. Token sendiri hanya ditampilkan sebagai lokasi file, bukan nilainya.

### Manual (kalau tidak mau menjalankan installer)

```bash
sudo mkdir -p /opt/vps-mcp/logs
sudo python3 -m venv /opt/vps-mcp/venv
sudo /opt/vps-mcp/venv/bin/pip install -r requirements.txt
sudo cp server.py /opt/vps-mcp/server.py
sudo cp config.example.env /opt/vps-mcp/config.env
sudo sed -i "s|^VPS_MCP_TOKEN=.*|VPS_MCP_TOKEN=$(openssl rand -hex 32)|" /opt/vps-mcp/config.env
sudo chmod 600 /opt/vps-mcp/config.env
# lalu pasang deploy/vps-mcp.service dan deploy/Caddyfile.example seperti di README ini
```

## Mendaftarkan sebagai connector di Today

1. Ambil endpoint publiknya, mis. `https://203-0-113-10.sslip.io/mcp`. Hanya URL ini yang perlu
   masuk chat.
2. Buka **Settings → Connected apps → tambah custom MCP service** (di Today: flow
   `today://connector_custom_mcp`).
3. Isi endpoint `https://<host>/mcp`; kalau diminta header, pilih `Authorization`; nilainya
   `Bearer <token>`.
4. Tempel nilai token **di kartu/wizard koneksi**, bukan di chat. Token dibaca di box dengan
   `sudo cat /opt/vps-mcp/config.env`.
5. Simpan, lalu uji dengan memanggil `server_status` dan `run_command` (mis. `uname -a`).

Server menerima `Authorization: Bearer <token>` dan juga token telanjang, jadi kartu yang
menempelkan nilai token saja tetap jalan. Cek koneksi custom MCP juga bisa lewat
`user_mcp_discovery` (action `connections`) di Today.

## Tool yang diekspos

| Tool | Kegunaan |
| --- | --- |
| `run_command(command, timeout=120, cwd="/root")` | Jalankan satu perintah `bash -lc` dan tunggu selesai. Output dipotong di `VPS_MCP_MAX_OUTPUT`, timeout di-clamp ke `VPS_MCP_MAX_TIMEOUT`, dan seluruh process group dimatikan kalau lewat batas. |
| `start_job(command, name="", cwd="/root")` | Jalankan perintah di latar belakang; balikannya `id` job dan path log. |
| `get_job(job_id, lines=200)` | Status job + ekor log. Job dari proses server sebelumnya tetap bisa dibaca lognya (status `orphaned`). |
| `list_jobs(limit=20)` | Daftar job terbaru. |
| `kill_job(job_id)` | SIGTERM ke process group job. |
| `server_status()` | Versi, uptime, batas output/timeout, jumlah job, lokasi log. |

`GET /health` tidak butuh token dan tidak mengembalikan nilai rahasia apa pun.

## Konfigurasi (`/opt/vps-mcp/config.env`)

| Variabel | Default | Keterangan |
| --- | --- | --- |
| `VPS_MCP_TOKEN` | — | **Wajib**, minimal 32 karakter. Wajib 64 hex hasil installer. |
| `VPS_MCP_HOST` | `127.0.0.1` | Alamat bind server. Biarkan loopback. |
| `VPS_MCP_PORT` | `8765` | Port internal di belakang Caddy. |
| `VPS_MCP_PATH` | `/mcp` | Path endpoint MCP. |
| `VPS_MCP_DEFAULT_TIMEOUT` | `120` | Timeout default `run_command`. |
| `VPS_MCP_MAX_TIMEOUT` | `900` | Timeout maksimal yang diizinkan. |
| `VPS_MCP_MAX_OUTPUT` | `20000` | Batas karakter stdout/stderr yang dikembalikan. |
| `VPS_MCP_LOG_DIR` | `/opt/vps-mcp/logs` | Lokasi log job. |
| `VPS_MCP_JSON_RESPONSE` | `0` | `1` = balas JSON polos, `0` = `text/event-stream` (default SDK). |
| `VPS_MCP_ALLOWED_HOSTS` | kosong | Kalau diisi (pisahkan koma), pengecekan Host/Origin dinyalakan dan hanya host itu yang diterima. |

Setelah mengubah `config.env`: `sudo systemctl restart vps-mcp`.

## Uji manual

```bash
# health (tanpa token)
curl -sS https://<host>/health

# tanpa token harus 401
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://<host>/mcp \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'

# dengan token: initialize + panggil tool
TOKEN=$(sudo sed -n 's/^VPS_MCP_TOKEN=//p' /opt/vps-mcp/config.env)
curl -sS -X POST https://<host>/mcp \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1.0"}}}'
```

Aturan main yang tetap berlaku: private key, seed phrase, password, cookie, dan API key tidak
pernah masuk chat maupun repo. Kalau sebuah token pernah tertulis di chat, anggap bocor — rotate
dengan menghapus baris `VPS_MCP_TOKEN` di `config.env` lalu jalankan ulang `install.sh`, dan daftar
ulang konektornya.

## Troubleshooting

| Gejala | Cek |
| --- | --- |
| HTTPS health gagal | `systemctl status caddy --no-pager -l`, `journalctl -u caddy -n 30 --no-pager`; pastikan port 80/443 terbuka di firewall provider. |
| `401` padahal token benar | Nilai di kartu koneksi harus token yang sama dengan `config.env`; `sudo systemctl restart vps-mcp` setelah mengganti token. |
| `502` dari Caddy | `systemctl status vps-mcp --no-pager -l`, `journalctl -u vps-mcp -n 50 --no-pager`. |
| Server mati setelah `git pull` | Jalankan ulang `sudo bash install.sh` (aman diulang; token lama tidak ditimpa). |
| Job lama hilang setelah restart | Log tetap ada di `/opt/vps-mcp/logs/<job_id>.log`; `get_job` mengembalikannya dengan status `orphaned`. |

## Catatan keamanan

- Siapa pun yang punya token bisa menjalankan perintah di box. Perlakukan seperti root password.
- Jangan pernah menyimpan token, private key, seed, atau isi `.env` di repo ini.
- Token bocor → rotate sekarang, lalu periksa `journalctl -u vps-mcp` untuk pemakaian asing.
- Repo ini boleh dibikin privat kapan saja tanpa mengubah apa pun di box, karena installer
  meng-embed `server.py` sendiri (tidak menarik file dari GitHub saat dipasang).
