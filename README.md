# Odoo Toolkit

**Plug & play CLI** untuk install Odoo, migrasi antar server, backup/restore, dan hardening offline — tanpa phone-home ke Odoo S.A.

Cocok untuk Odoo **16** (Community/Enterprise `.deb`). Enterprise `.deb` **tidak** disertakan (lisensi Odoo S.A.) — sediakan file `.deb` sendiri.
Saat pindah server, `migrate` bisa membuat ulang `.deb` dari paket yang **sudah terpasang di server Anda** (repack) untuk
dipasang di server baru Anda sendiri — pastikan pemakaiannya sesuai lisensi Odoo Anda.

Versi toolkit: lihat file [`VERSION`](VERSION) atau `odoo-toolkit version`.

## Menu interaktif (TUI)

Di terminal, jalankan tanpa argumen — tidak perlu hafal flag:

```bash
sudo odoo-toolkit
```

Navigasi seperti [Mole](https://github.com/tw93/Mole): panah atau `j`/`k`, Enter, angka `1–9`, `Q` keluar. Setiap aksi punya wizard (path `.deb`, nama DB, bundle restore, URL baru, dsb).

Perintah CLI lama tetap ada untuk skrip. `OTK_NO_TUI=1 odoo-toolkit` menampilkan help.

## Fitur

| Perintah | Fungsi |
|----------|--------|
| *(tanpa argumen)* / `tui` | Menu interaktif |
| `setup` | Server baru: PostgreSQL + Odoo deb + toolkit |
| `init-db` | Database Odoo baru |
| `export` | Backup bundle (DB + filestore + addons + config) |
| `migrate` | **Pindahkan Odoo ke server lain via SSH** dalam satu perintah (hanya Odoo, bukan seluruh isi server) |
| `inventory` | Lihat apa saja yang akan ikut pindah + hal yang perlu dibereskan (hanya membaca) |
| `restore` | Restore bundle toolkit **atau backup `.zip` Odoo** (Database Manager / odoo.com / Odoo.sh) |
| `harden` | Matikan publisher-warranty, IAP, egress whitelist |
| `status` | Cek konfigurasi & hardening |
| `version` | Cetak versi toolkit |
| `scan` | Pindai koneksi outbound Odoo |
| `recover` | Pulihkan service Odoo yang mati / 503 |
| `fix-assets` | Hapus compiled assets (UI blank) |

## Quick start

### 1. Install toolkit

```bash
git clone https://github.com/kungfufafa/odoo-toolkit.git
cd odoo-toolkit
sudo ./install.sh
```

Atau one-liner:

```bash
curl -fsSL https://raw.githubusercontent.com/kungfufafa/odoo-toolkit/main/install.sh | sudo bash -s -- --from-git https://github.com/kungfufafa/odoo-toolkit.git
```

### 2a. Server baru — install Odoo + DB baru

Paling mudah lewat menu:

```bash
sudo odoo-toolkit          # pilih Setup, lalu Database baru
```

Atau CLI:

```bash
sudo odoo-toolkit init-config
sudo ODOO_DEB=/path/to/odoo_16.xxx.deb odoo-toolkit setup
sudo odoo-toolkit init-db --db production --modules base,sale
```

### 2b. Pindah server otomatis via SSH (paling mudah)

Memindahkan **hanya Odoo** — database, filestore (attachment), custom addons, konfigurasi, paket Odoo
dan wkhtmltopdf. Aplikasi lain di server lama (Docker, nginx, database lain) tidak disentuh.

Dari server lama (yang Odoo-nya sedang jalan):

```bash
sudo odoo-toolkit inventory                                # apa saja yang ikut pindah? (hanya membaca)
sudo odoo-toolkit migrate USER@IP-SERVER-BARU --dry-run    # cek koneksi, versi, disk, rencana
sudo odoo-toolkit migrate USER@IP-SERVER-BARU              # UJI COBA: server lama tetap jalan
sudo odoo-toolkit migrate USER@IP-SERVER-BARU --cutover    # pindah FINAL
```

Server tujuan cukup **Ubuntu 24.04 fresh** (atau 22.04 bila PostgreSQL-nya tidak lebih lama dari sumber)
dengan SSH + sudo (root, sudo tanpa password, atau password yang diketik sekali). Urutannya:

1. **Cek** SSH, sudo, OS, versi Odoo & PostgreSQL, ruang disk kedua server, RAM, filestore
2. **Paket**: file `.deb` Odoo tidak wajib ada — bila tidak ketemu (atau paket terpasang sudah di-patch),
   `.deb` dibuat ulang dari paket yang terpasang (*repack*), jadi kode di server baru **identik**
   termasuk patch lokal. wkhtmltopdf (`wkhtmltox`) ikut dibawa agar laporan PDF tetap jalan
3. **Siapkan tujuan**: toolkit + PostgreSQL + Odoo dipasang — Odoo lama masih jalan
4. **Pra-sinkron** filestore & custom addons dengan `rsync` langsung folder-ke-folder (tanpa arsip
   sementara, bisa dilanjutkan bila putus) — Odoo lama masih jalan
5. **Dump** database dari satu snapshot (`pg_dump -Fc`, kompresi zstd) + sinkron akhir + cek SHA256
6. **Restore paralel** (`pg_restore -j`), database dibuat dengan encoding/collation yang sama, lalu
   **verifikasi sebelum Odoo dinyalakan**: jumlah baris **setiap tabel**, sidik jari data (user +
   hash password, debit/kredit jurnal, stok, order) dan kelengkapan filestore harus identik dengan sumber.
   Bila ada yang berbeda, proses berhenti dan Odoo baru **tidak** dinyalakan
7. **Cek akhir** HTTP + ringkasan waktu (termasuk perkiraan downtime untuk cutover)

Mode:

- **Uji coba (default)** — tanpa downtime. Salinan di server baru **dinetralkan** (cron, email keluar,
  fetchmail mati) supaya tidak ada dua Odoo aktif yang mengirim email / menjalankan integrasi ganda.
  `--live-copy` bila salinan memang harus aktif penuh.
- **`--cutover`** — Odoo lama dihentikan tepat sebelum dump (tidak ada transaksi tertinggal) dan
  dinonaktifkan setelah server baru lolos verifikasi; bila gagal, Odoo lama otomatis dinyalakan lagi.
  Database & filestore di server lama tidak dihapus (cadangan/rollback).

`web.base.url` berbasis domain dipertahankan (tinggal arahkan DNS / reverse proxy); URL yang menunjuk
IP/hostname server lama diganti ke host baru. Atur dengan `--base-url URL` atau `--base-url keep`.
Hardening mengikuti server lama: egress block hanya dipasang bila sumber memakainya, dan LAN server lama
tetap diizinkan.

Opsi lain: `-p PORT`, `-i KEY`, `--db`, `--deb`, `--jobs N`, `--no-verify`, `--neutralize`,
`--keep-remote-files`. Lewat menu: `sudo odoo-toolkit` → **Backup / Pindah** → 2.

Yang **tidak** ikut dipindah (kerjakan manual bila ada): reverse proxy/sertifikat TLS, cron sistem,
sesi login pengguna (login ulang), dan aplikasi lain yang memanggil Odoo lewat IP server lama —
ringkasan akhir `migrate` menampilkan parameter sistem yang masih menunjuk ke server lama.

### 2c. Migrasi manual (tanpa akses SSH langsung)

**Server sumber:**
```bash
sudo odoo-toolkit init-config
sudo nano /etc/odoo/egress-whitelist.conf   # domain integrasi bisnis
sudo odoo-toolkit export                    # --with-packages: sertakan .deb Odoo + wkhtmltopdf
scp /var/backups/odoo-toolkit/odoo-toolkit-*.tar.zst root@TUJUAN:/var/backups/
```

Bundle memuat data verifikasi (jumlah baris tiap tabel + sidik jari) dari snapshot yang sama dengan
dump, sehingga `restore` di tujuan otomatis memastikan hasilnya identik. `STOP_ODOO=0` membuat backup
tanpa menghentikan Odoo (dump tetap konsisten). Dengan `--with-packages`, server tujuan yang masih
kosong tidak perlu file `.deb` terpisah.

**Server tujuan:**
```bash
git clone git@github.com:kungfufafa/odoo-toolkit.git
cd odoo-toolkit && sudo ./install.sh
sudo ODOO_DEB=/path/to/odoo_16.xxx.deb odoo-toolkit setup
sudo NEW_BASE_URL=https://odoo.example.com odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst
```

Restore **tanpa git clone** (bootstrap dari bundle):
```bash
zstd -dc /var/backups/odoo-toolkit-*.tar.zst | tar -xf - -C /tmp
sudo /tmp/odoo-toolkit-*/staging/toolkit/install.sh
sudo odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst
```

### 2d. Restore backup `.zip` Odoo (odoo.com / Odoo.sh / Database Manager)

Backup `.zip` standar Odoo (`dump.sql` + `filestore/`) bisa langsung di-restore — tidak perlu dikonversi:

```bash
sudo ODOO_DEB=/path/to/odoo_16.xxx.deb odoo-toolkit setup
sudo odoo-toolkit restore "/path/Backup Odoo.zip" --db production
# server uji / salinan: matikan email keluar & cron
sudo odoo-toolkit restore backup.zip --db staging --neutralize
```

Yang dilakukan otomatis:

- `dump.sql` dialirkan langsung dari zip ke PostgreSQL (tanpa ekstrak puluhan GB ke disk), dengan progres %
- Cek ruang disk sebelum mulai; jika kurang dan LVM masih punya ruang kosong, ditampilkan perintah `lvextend`
- Extension non-trusted dibuat sebagai superuser; semua objek dimiliki user Odoo; error wajar disaring
- `web.base.url` yang masih menunjuk `*.odoo.com` diganti ke `http://IP:8069` (atau `NEW_BASE_URL`)
- `ANALYZE` setelah restore, hapus compiled assets, hardening

Laporan akhir menampilkan:

- **Identitas database** (nama perusahaan, URL sumber, aktivitas terakhir, login admin) — pastikan backup yang benar
- **Modul custom yang hilang** (terinstal di DB tapi kodenya tidak ada di `addons_path`) → daftar di `/var/log/odoo-toolkit/missing-modules-DB.txt`
- **Filestore kosong / tidak lengkap** (backup tanpa filestore → gambar & PDF tidak tampil)
- Peringatan bila DB belum dinetralkan (masih bisa kirim email ke pelanggan)

## Troubleshooting

| Gejala | Penyebab | Penanganan toolkit |
|--------|----------|--------------------|
| `odoo-toolkit: /usr/local/lib/common.sh: No such file` | CLI dipanggil lewat symlink (≤ 1.1.0) | Diperbaiki di 1.2.0 (symlink di-resolve) |
| Service Odoo `failed`, log: `lxml.html.clean module is now a separate project` | Ubuntu 24.04 memakai lxml ≥ 5.2 | `setup`/`restore` otomatis pasang `python3-lxml-html-clean` |
| `apt-get` gagal `403 Forbidden` dari mirror lokal | Mirror negara menolak | Retry otomatis via mirror cadangan sementara (`APT_FALLBACK_MIRROR`) tanpa mengubah sources.list |
| `ERROR: must be owner of extension ...` saat restore | Extension dibuat superuser | Disaring sebagai pesan wajar |
| Koneksi SSH / internet user ikut terblokir setelah `harden` | `ODOO_USER` juga akun login (uid ≥ 1000) | Egress otomatis dilewati + peringatan; paksa dengan `EGRESS_FORCE=1` |
| Restore berhenti karena disk penuh | Dump SQL besar (DB ≈ ukuran dump.sql) | Pre-check ruang disk + saran `lvextend` |
| `migrate`: file `.deb` Odoo tidak ada | `.deb` asli sudah dihapus | 1.3.0: di-repack otomatis dari paket terpasang |
| Attachment hilang setelah pindah | `data_dir` tidak diset di `odoo.conf` → filestore ada di `~odoo/.local/share/Odoo` | 1.3.0: lokasi bawaan Odoo dideteksi; export berhenti bila filestore tidak ketemu |
| Modul custom "tidak ada di addons_path" setelah restore bundle | Folder addons terpasang satu tingkat terlalu dalam (≤ 1.2.0) | Diperbaiki di 1.3.0 (bundle lama juga bisa di-restore dengan benar) |
| Laporan PDF gagal di server baru | wkhtmltopdf tidak ikut pindah | 1.3.0: `wkhtmltox` dibawa & dipasang otomatis |
| Server macet saat export/migrate | RAM/swap sudah penuh sebelum mulai | 1.3.0: berhenti di awal bila RAM tersedia < 300 MB (`--force` untuk memaksa); kompresi zstd level 3 |
| `Verifikasi data GAGAL` | Isi database hasil restore beda dengan sumber | Odoo baru tidak dinyalakan; lihat `/var/log/odoo-toolkit/restore-DB-*.err` |

## Konfigurasi

File: `/etc/odoo/toolkit.conf` (dibuat via `init-config`)

```bash
sudo odoo-toolkit init-config
sudo nano /etc/odoo/toolkit.conf
sudo nano /etc/odoo/egress-whitelist.conf
```

Variabel penting:

| Variabel | Keterangan |
|----------|------------|
| `DB` | Nama database (kosong = auto) |
| `ODOO_DEB` | Path file `.deb` Odoo |
| `NEW_BASE_URL` | URL setelah migrasi |
| `EGRESS_MODE` | `whitelist` / `strict` / `off` |
| `INSTALL_DIR` | Default `/opt/odoo-toolkit` |
| `OUTPUT_DIR` | Folder dump/bundle (default `/var/backups/odoo-toolkit`) |
| `RESTORE_JOBS` | Job paralel `pg_restore` (default: jumlah CPU, maks 8) |
| `ZSTD_LEVEL` | Level kompresi arsip (default `3` — cepat & hemat RAM) |
| `DUMP_COMPRESS` | Kompresi `pg_dump`: `auto` (zstd bila PostgreSQL ≥ 16), `gzip`, `none` |
| `VERIFY` | `0` = lewati hitung-verifikasi jumlah baris tiap tabel |

Flag global (`--dry-run`, `--yes`/`-y`, `--force`, `--version`) boleh di depan atau belakang subcommand.

## Hardening

Secara default, `restore` menerapkan hardening:

1. Blok phone-home `publisher-warranty`
2. Redirect IAP/SMS ke localhost
3. Perbaiki overlay Enterprise blank
4. Firewall egress whitelist (LAN + domain di `egress-whitelist.conf`)

```bash
sudo odoo-toolkit harden
sudo odoo-toolkit status
```

Unit systemd egress diambil dari `scripts/odoo-egress-block.service` (bukan ditulis inline).

Firewall egress dimuat **sebelum** Odoo dinyalakan, dan Odoo dibuat bergantung padanya:

- drop-in `odoo.service.d/10-egress-block.conf`: `Requires=` unit blokir + cek tabel `nft` sebelum
  start (dimuat ulang bila hilang; bila gagal dimuat, Odoo tidak start)
- `odoo-egress-guard.timer`: tiap menit memuat ulang tabel bila terhapus (mis. oleh
  `nft flush ruleset`)

Yang **tidak** dicakup firewall ini: proses yang bukan user Odoo (mis. `sudo odoo shell`), layanan di
LAN/IP privat yang meneruskan ke internet (proxy, relay SMTP, n8n), dan browser pengguna yang membuka
tautan ke odoo.com.

## Struktur repo

```
odoo-toolkit/
├── bin/odoo-toolkit       # CLI entry
├── commands/              # subcommands
├── config/                # contoh config
├── lib/                   # helpers + TUI
├── scripts/               # helper ops + unit systemd
├── tests/                 # smoke.sh, tui.sh, pg.sh (PostgreSQL sementara), e2e-mock.sh
├── VERSION
└── install.sh
```

## Persyaratan

- Ubuntu 22.04 / 24.04 (Debian-compatible)
- Root access
- PostgreSQL (diinstall otomatis via `setup`)
- `python3`, `rsync`, `zstd`, `nftables`, `openssl` (`setup` memasang sebagian)
- Odoo `.deb` versi **sama** antara sumber & tujuan migrasi (`migrate` membuatnya dari paket terpasang bila perlu)
- PostgreSQL tujuan **tidak lebih lama** dari sumber (dump PostgreSQL 16 butuh tujuan ≥ 16 → Ubuntu 24.04)

## Test

```bash
bash tests/smoke.sh        # sintaks + unit test (tanpa root, tanpa PostgreSQL)
bash tests/pg.sh           # dump snapshot → restore paralel → verifikasi, di cluster PostgreSQL sementara
bash tests/e2e-mock.sh     # alur migrate + restore lengkap dengan ssh/sudo/systemctl tiruan
```

`pg.sh` dan `e2e-mock.sh` berjalan sebagai user biasa, tidak menyentuh PostgreSQL/Odoo sistem, dan
otomatis dilewati bila `initdb` tidak ada atau RAM tersedia < 700 MB.

## Lisensi

MIT — lihat [LICENSE](LICENSE).

Odoo adalah trademark Odoo S.A. Proyek ini **tidak** afiliasi dengan Odoo S.A.
