# vps-bridge — bridge Today ⇄ VPS lewat MCP

Server MCP kecil (Streamable HTTP) yang jalan di satu box VPS, supaya Today bisa
memanggil box itu sebagai **custom MCP service**: jalankan perintah shell, jalankan
job latar, baca log job, cek status server.

Pola yang dipakai sama dengan bridge yang sudah jalan di box ini: HTTP server kecil di
`127.0.0.1` → diteruskan Caddy (`reverse_proxy` + TLS otomatis) → diakses Today sebagai
`https://<host>/mcp` dengan header `Authorization: Bearer <token>`.

## Isi paket

| File | Fungsi |
| --- | --- |
| `server.py` | Script bridge-nya (MCP + auth bearer + 6 tool). Satu file, tidak ada dependensi lokal. |
| `install.sh` | Pasang/perbarui di box: venv, systemd unit, blok Caddy, self-test. Aman dijalankan berulang. |
| `verify.sh` | Cek dari luar: health, 401 tanpa token, 401 token salah, initialize, daftar tool, panggil satu tool. |
| `config.example.env` | Contoh isi `/opt/vps-mcp/config.env` (yang asli dibuat installer, izin 600). |
| `deploy/vps-mcp.service` | Salinan referensi unit systemd. |
| `deploy/Caddyfile.example` | Salinan referensi blok Caddy. |
| `tests/test_connector_e2e.py` | Uji end-to-end lewat SDK MCP (16 pemeriksaan). |
| `requirements.txt` | `mcp>=2.3,<3`, `uvicorn>=0.30`. |

## Tool yang tersedia untuk Today

| Tool | Kegunaan |
| --- | --- |
| `run_command` | Satu perintah shell, tunggu sampai selesai. Ada `timeout` (default 120 s, maks 900 s) dan `cwd`. |
| `start_job` | Mulai perintah di latar belakang, balik id job + path log. |
| `get_job` | Status satu job + ekor log-nya. |
| `list_jobs` | Daftar job di server ini. |
| `kill_job` | Hentikan job yang masih jalan (SIGTERM ke process group). |
| `server_status` | Versi, uptime, batas timeout/output, jumlah job, path endpoint. |

`GET /health` terbuka tanpa token (untuk Caddy/monitoring) dan tidak memuat rahasia apa pun.
Semua path lain wajib `Authorization: Bearer <token>`.

## Pasang di box (3 langkah)

```bash
# 1. kirim folder ini ke box, mis. dari laptop:
scp -r vps-bridge ubuntu@<ip-box>:~/

# 2. di box:
cd ~/vps-bridge && sudo bash install.sh

# 3. lihat tokennya (jangan ditempel ke chat/commit):
sudo sed -n 's/^VPS_MCP_TOKEN=//p' /opt/vps-mcp/config.env
```

Installer akan: memasang paket + Caddy (kalau belum ada), membuat venv di `/opt/vps-mcp`,
menaruh `server.py`, membuat `config.env` (izin 600) + unit `vps-mcp.service`,
menambahkan blok Caddy bertanda khusus untuk hostname box, lalu menjalankan self-test
(health 200, tanpa token 401, dengan token 200, daftar tool).

Hostname default mengikuti IP publik box: `43-134-102-178.sslip.io`. Mau domain sendiri:
`sudo VPS_MCP_DOMAIN=box.domainku.com bash install.sh`.

Kalau port 8765 sudah dipakai proses lain, installer **berhenti** dan menampilkan prosesnya
dulu, supaya bridge lama tidak dimatikan tanpa sengaja. Kalau memang mau diganti:
`sudo VPS_MCP_TAKEOVER=1 bash install.sh`.

Kalau TLS/proxy sudah diurus sendiri: `sudo VPS_MCP_SKIP_CADDY=1 bash install.sh`
(lalu arahkan `https://<host>/mcp` ke `127.0.0.1:8765` sesuai `deploy/Caddyfile.example`).

## Daftarkan di Today

Settings → Connected apps → Custom MCP service:

* **URL**: `https://<host>/mcp`
* **Header**: `Authorization` = `Bearer <token dari /opt/vps-mcp/config.env>`

Kalau kartu koneksi untuk hostname itu sudah ada, cukup pastikan URL-nya sama dan
tokennya cocok. Kalau token di box baru dibuat ulang (token lama hilang), tempel token
baru di kartu itu — token tidak perlu dan sebaiknya tidak pernah dikirim lewat chat.

## Operasi harian

```bash
sudo bash install.sh status         # unit, config, health, 15 baris log terakhir
sudo bash verify.sh https://<host>  # uji end-to-end dari box (token diambil dari config.env)
sudo bash install.sh rotate-token   # token baru + restart, lalu tempel ulang di Today
sudo bash install.sh uninstall      # lepas unit + blok Caddy; VPS_MCP_PURGE=1 untuk hapus /opt/vps-mcp
journalctl -u vps-mcp -f            # log server
tail -f /opt/vps-mcp/logs/<job>.log # log job latar
```

## Kalau ada masalah

| Gejala | Cek |
| --- | --- |
| `502` dari Caddy / `upstream_unavailable` di Today | Upstream mati: `systemctl status vps-mcp` lalu `journalctl -u vps-mcp -n 50`. Kalau unit tidak ada, jalankan `sudo bash install.sh`. |
| `401` terus | Token di kartu Today ≠ `/opt/vps-mcp/config.env`. Pakai `rotate-token` atau tempel ulang. |
| Unit jalan tapi HTTPS gagal | `caddy validate --config /etc/caddy/Caddyfile`, cek port 80/443 tidak dipakai nginx/apache, cek DNS `dig +short <host>`. |
| Hostname berubah | IP box berubah → hostname gaya `sslip.io` ikut berubah. Pasang `VPS_MCP_DOMAIN` tetap atau perbarui URL di Today. |
| Job hilang setelah restart | Status job ada di memori; log-nya tetap di `/opt/vps-mcp/logs`, `get_job` masih bisa membaca ekornya (`status: orphaned`). |

## Catatan keamanan

* Token = kunci penuh ke shell box. Simpan hanya di `config.env` (600) dan di kartu
  koneksi Today; jangan pernah ke chat, repo, atau screenshot.
* Server hanya mendengarkan `127.0.0.1`; jangan ubah ke `0.0.0.0` tanpa firewall.
* Mau lebih ketat: isi `VPS_MCP_ALLOWED_HOSTS=<hostname>` untuk menyalakan pengecekan
  Host/Origin di SDK MCP.
* Jalankan installer dengan akun root hanya di box milik sendiri.

## Beda dengan bridge versi lama

Versi lama menempelkan `server.py` di dalam `install.sh` dan pernah dijalankan dari file
sementara di `/tmp`, jadi hilang setelah box restart. Versi ini memisahkan file, memasang
aplikasi di `/opt/vps-mcp` dengan unit systemd `Restart=always`, menyimpan rahasia di
`config.env` (600), dan menambah `verify.sh` + preflight yang menolak menimpa proses/bridge
lain di port yang sama.
