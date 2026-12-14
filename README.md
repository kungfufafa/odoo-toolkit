# Odoo Toolkit

**Plug & play CLI** untuk install Odoo, migrasi antar server, backup/restore, dan hardening offline — tanpa phone-home ke Odoo S.A.

Cocok untuk Odoo **16** (Community/Enterprise `.deb`). Enterprise `.deb` **tidak** disertakan (lisensi Odoo S.A.) — sediakan file `.deb` sendiri.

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
| `migrate` | **Pindahkan Odoo ke server lain via SSH** dalam satu perintah |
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

Dari server lama (yang Odoo-nya sedang jalan), cukup:

```bash
sudo odoo-toolkit migrate root@IP-SERVER-BARU --dry-run   # cek koneksi, versi, disk, rencana
sudo odoo-toolkit migrate root@IP-SERVER-BARU             # mode SALIN: server lama tetap jalan
sudo odoo-toolkit migrate root@IP-SERVER-BARU --cutover   # pindah FINAL
```

Server tujuan cukup **Ubuntu 22.04/24.04 fresh** dengan SSH + sudo (root, sudo tanpa password,
atau password yang diketik sekali). Toolkit akan:

1. Cek SSH, sudo, OS, versi Odoo, ruang disk tujuan, dan mencari file `.deb` Odoo yang sama
2. `export` bundle (DB + filestore + custom addons + config)
3. Kirim bundle + `.deb` + toolkit dengan `rsync` (bisa dilanjutkan bila putus) + verifikasi SHA256
4. Di tujuan: install toolkit, `setup` (PostgreSQL + Odoo), `restore` dengan URL baru
5. Verifikasi: jumlah modul / perusahaan / user / lampiran sama, dan `/web/login` merespons

`--cutover` mematikan Odoo lama **sebelum** export (tidak ada transaksi tertinggal) lalu menonaktifkannya
setelah server baru terverifikasi; bila gagal, Odoo lama otomatis dinyalakan lagi.
Opsi lain: `-p PORT`, `-i KEY`, `--db`, `--deb`, `--base-url URL`, `--neutralize`, `--keep-remote-files`.
Lewat menu: `sudo odoo-toolkit` → **Backup / Pindah** → 2.

### 2c. Migrasi manual (tanpa akses SSH langsung)

**Server sumber:**
```bash
sudo odoo-toolkit init-config
sudo nano /etc/odoo/egress-whitelist.conf   # domain integrasi bisnis
sudo odoo-toolkit export
scp /var/backups/odoo-toolkit-*.tar.zst root@TUJUAN:/var/backups/
```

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

## Struktur repo

```
odoo-toolkit/
├── bin/odoo-toolkit       # CLI entry
├── commands/              # subcommands
├── config/                # contoh config
├── lib/                   # helpers + TUI
├── scripts/               # helper ops + unit systemd
├── tests/smoke.sh
├── VERSION
└── install.sh
```

## Persyaratan

- Ubuntu 22.04 / 24.04 (Debian-compatible)
- Root access
- PostgreSQL (diinstall otomatis via `setup`)
- `python3`, `rsync`, `zstd`, `nftables`, `openssl` (`setup` memasang sebagian)
- Odoo `.deb` versi **sama** antara sumber & tujuan migrasi

## Lisensi

MIT — lihat [LICENSE](LICENSE).

Odoo adalah trademark Odoo S.A. Proyek ini **tidak** afiliasi dengan Odoo S.A.
