# Changelog

## 1.3.0 — Pindah server yang persis sama: repack paket, sinkron langsung, verifikasi tiap tabel

### Fitur
- `migrate` ditulis ulang menjadi sinkron langsung: filestore & custom addons di-`rsync` folder-ke-folder
  (pra-sinkron saat Odoo masih jalan, tanpa arsip sementara), database di-dump dari satu snapshot lalu
  di-restore paralel. Tidak ada lagi bundle ganda di disk sumber, dan PostgreSQL + Odoo di tujuan
  dipasang **sebelum** Odoo lama dihentikan (downtime cutover lebih pendek)
- File `.deb` Odoo tidak wajib: bila tidak ada, atau paket terpasang sudah di-patch, `.deb` dibuat ulang
  dari paket terpasang (repack) sehingga kode di server baru identik. `wkhtmltox` ikut dibawa & dipasang
- Verifikasi otomatis saat `restore`/`migrate`, sebelum Odoo dinyalakan: jumlah baris **setiap tabel**,
  sidik jari data (user + hash password, grup, jurnal debit/kredit, payment, stok, order, attachment) dan
  kelengkapan filestore dibandingkan dengan data sumber yang diambil pada snapshot yang sama dengan dump.
  Bila berbeda, proses berhenti dan Odoo tidak dinyalakan (`--force` untuk tetap lanjut)
- Mode SALIN kini uji coba tanpa downtime: Odoo sumber tidak dihentikan, dan salinan **dinetralkan** secara
  default (cron, email keluar, fetchmail) — `--live-copy` untuk salinan aktif penuh
- Perintah baru `inventory`: apa saja yang ikut pindah, ukuran, dan hal yang perlu dibereskan
- `export --with-packages` menyertakan paket Odoo + wkhtmltopdf; `restore` di server kosong memasangnya
- `restore` menerima folder bundle (dipakai `migrate`), `pg_restore -j` paralel (`RESTORE_JOBS`), dump
  zstd (PostgreSQL ≥ 16), database dibuat dengan encoding/collation yang sama dengan sumber
- `web.base.url` berbasis domain dipertahankan; hanya URL ber-IP/hostname server lama yang diganti
  (`--base-url URL|keep`). Ringkasan akhir menampilkan parameter sistem yang masih menunjuk ke server lama
- Egress block mengikuti sumber (tidak dipasang bila sumber tidak memakai; LAN sumber tetap diizinkan);
  paket `odoo` di-hold bila di sumber di-hold; password role PostgreSQL & `db_port` disesuaikan

### Perbaikan bug
- **Custom addons tidak terbaca setelah restore bundle**: arsip terpasang di
  `custom-addons/custom-addons/<key>` sedangkan `addons_path` menunjuk satu tingkat di atasnya. Urutan
  `addons_path` kini juga dipertahankan seperti sumber
- **Filestore bisa terlewat tanpa peringatan** bila `data_dir` tidak diset di `odoo.conf` (bawaan paket
  .deb): lokasi bawaan Odoo `~odoo/.local/share/Odoo` kini dideteksi, dan export berhenti bila database
  punya lampiran berbasis file tetapi filestore tidak ditemukan
- Verifikasi `migrate` lama membandingkan jumlah `ir_attachment` setelah compiled assets dihapus —
  selalu berbeda pada database yang pernah dibuka. Diganti verifikasi sebelum ada perubahan
- Paket berstatus `hold` dianggap belum terpasang oleh `install-odoo`
- Kompresi `zstd -19 -T0` memakai ratusan MB RAM & sangat lambat untuk isi yang sudah terkompresi —
  default kini level 3 (`ZSTD_LEVEL`), pembungkus bundle level 1
- `core/` dengan garis miring akhir atau symlink tidak lagi dianggap custom addons (1,4 GB ikut ter-bundle)

- **Firewall egress gagal dipasang bila whitelist kosong** (bawaan): generator menulis `elements = { }`
  yang ditolak `nft`. Aturan kini valid untuk whitelist kosong, jaringan LAN dinormalkan (tanpa
  tumpang tindih), divalidasi `nft -c` sebelum dipasang, dan tidak lagi memakai `destroy table`
  (tidak ada di nft lama)

- Ringkasan restore melaporkan modul Studio/impor (`studio_customization`, hasil Import Module) sebagai
  "kode tidak ada di addons_path", padahal modul itu memang tersimpan di database
- Daftar "parameter yang masih menunjuk ke server lama" memuat endpoint `odoo-server-disabled` buatan
  hardening toolkit sendiri

- **Odoo sempat berjalan tanpa firewall egress saat hardening**: aturan `nft` baru dimuat setelah
  langkah-langkah yang menyalakan ulang Odoo. Sekarang firewall dimuat paling awal
- **Firewall egress bisa hilang diam-diam** (unit gagal saat boot, atau tabelnya terhapus oleh
  `nft flush ruleset` / service `nftables`). Service Odoo kini `Requires=` unit blokir dan mengecek
  tabelnya sebelum start (dimuat ulang bila hilang; bila gagal, Odoo tidak start), dan penjaga
  `odoo-egress-guard.timer` memuat ulang tabel tiap menit bila terhapus saat Odoo berjalan

### Reliabilitas
- `migrate` tetap berjalan walau sesi terminal/SSH operator tertutup: setelah password dan
  konfirmasi, pekerjaan dijalankan di process group tersendiri (sudo mode pty mematikan process
  group perintahnya saat terminal hilang — mengabaikan SIGHUP saja tidak cukup) dan menulis ke
  `/var/log/odoo-toolkit/migrate-DB-*.log`
- `restore` menghitung ruang yang bebas lagi saat database/filestore lama di server itu ditimpa
- Aturan egress divalidasi di server tujuan sebelum pra-sinkron (sebelum ada downtime). Bila hardening
  gagal setelah restore, Odoo tujuan dihentikan dan pesannya menyebut bahwa data sudah ter-restore
- `pg_restore` memakai `maintenance_work_mem` besar (seperempat RAM dibagi antar job) agar indeks cepat
- `inventory`/`migrate` menampilkan role PostgreSQL lain dan default privileges yang tidak ikut pindah
- `export`/`migrate` berhenti di awal bila RAM tersedia < 300 MB (server bisa macet total)
- PostgreSQL tujuan yang lebih lama dari sumber ditolak sejak pre-check
- Estimasi ruang disk memperhitungkan staging + bundle; progres ukuran dump tiap menit
- Perkiraan dump dihitung dari data tabel saja (indeks tidak ikut dump). Bila disk tujuan kurang,
  `migrate` menampilkan rincian kebutuhan, ruang LVM tujuan yang belum dialokasikan beserta perintah
  `lvextend`-nya, dan mount lain yang lebih lega; ruang diukur di filesystem tempat PostgreSQL berada
- Test baru: `tests/pg.sh` (cluster PostgreSQL sementara) dan `tests/e2e-mock.sh` (alur migrate/restore
  lengkap dengan ssh/sudo/systemctl tiruan) — tanpa root

## 1.2.0 — Pindah server via SSH, restore backup .zip Odoo & pengalaman restore lebih ramah

### Fitur
- Perintah baru `migrate USER@HOST`: export → rsync (checksum SHA256) → install toolkit + setup + restore di server tujuan → verifikasi data & HTTP. Mode `--cutover` mematikan server lama dengan rollback otomatis bila gagal; `--dry-run` untuk cek dulu
- TUI: menu **Backup / Pindah** dengan wizard pindah server (dry-run otomatis sebelum eksekusi)
- `export` mendukung `KEEP_STOPPED=1` dan mencatat versi toolkit yang benar di manifest
- `restore` menerima backup `.zip` Odoo (Database Manager / odoo.com / Odoo.sh): `dump.sql` dialirkan langsung dari zip ke PostgreSQL dengan progres, filestore diekstrak aman
- Opsi `--db NAMA` dan `--neutralize` (`odoo neutralize`) untuk restore
- Laporan pasca-restore: identitas database (perusahaan, URL sumber, aktivitas terakhir, login admin), modul custom yang hilang, filestore kosong/tidak lengkap
- `web.base.url` *.odoo.com otomatis diganti ke `http://IP:8069`
- TUI restore: daftar file `.zip`, tanya nama database, opsi netralkan

### Reliabilitas
- Pre-check ruang disk untuk database + saran `lvextend` bila VG LVM masih punya ruang
- Extension non-trusted dibuat superuser; restore SQL dijalankan sebagai user Odoo; error wajar disaring dan dicatat ke `/var/log/odoo-toolkit/`
- `ANALYZE` setelah restore
- Ubuntu 24.04: pasang `python3-lxml-html-clean` otomatis; cek `import odoo` dan diagnosa service yang gagal start
- `apt_install`: retry + mirror cadangan sementara saat mirror lokal 403
- Ekstraksi bundle ke `/var/tmp` (bukan `/tmp` yang bisa tmpfs)

### Perbaikan bug
- CLI lewat symlink `/usr/local/bin/odoo-toolkit` gagal mencari `lib/common.sh`
- `harden` tidak lagi memasang firewall egress bila `ODOO_USER` adalah akun login (memutus SSH/tool user); paksa dengan `EGRESS_FORCE=1`
- `restore` bundle bisa menimpa database yang salah: `DB=` di `toolkit.conf` mengalahkan nama database dari manifest/`--db` saat config dimuat ulang. Sekarang database yang sudah ditentukan tidak pernah ditimpa config
- Variabel environment (`DB`, `STOP_ODOO`, `EGRESS_MODE`, `OUTPUT_DIR`, …) sekarang menang atas nilai di `toolkit.conf`
- `export`: `pg_dump` gagal `Permission denied` saat folder output milik root — dump kini ditulis lewat stdout
- `export` yang gagal kini membersihkan folder sementara dan menyalakan lagi Odoo (sebelumnya Odoo dibiarkan mati)

## 1.1.0 — Menu TUI interaktif

- `odoo-toolkit` tanpa argumen di TTY membuka menu TUI (panah / j-k / angka / Enter / Q)
- Wizard untuk setup, database baru, backup, restore, dan hardening — tidak perlu hafal flag
- Perintah `tui` / `menu`; `OTK_NO_TUI=1` tetap menampilkan help (aman untuk skrip)
- Help, README, dan pesan install mengarah ke menu interaktif

## 1.0.2 — Rapikan struktur CLI

- Satu jalur install: `install.sh` dan `self-install` memanggil `install_toolkit_to`
- Flag global (`--dry-run`, `--yes`, `--force`, `--version`) diterima sebelum dan sesudah subcommand
- File `VERSION` + perintah `odoo-toolkit version`
- Perintah baru: `scan`, `recover`, `fix-assets` (wrapper ke `scripts/`)
- Unit systemd egress dipindah ke `scripts/odoo-egress-block.service`
- Smoke test mencakup `scripts/*.sh`; CI GitHub Actions (smoke + shellcheck)
- README memakai `kungfufafa` (bukan placeholder `YOUR_USER`)

## 1.0.1 — Hardening & stabilitas

### Keamanan
- Password admin `init-db` di-generate acak jika tidak diset (tidak lagi default `admin`)
- `admin_passwd` di odoo.conf di-generate acak
- Konfirmasi sebelum menimpa database yang sudah ada (`--yes` untuk lewati)
- Validasi nama database (hanya alfanumerik, `_`, `-`)

### Reliabilitas
- Cek ruang disk sebelum export
- Verifikasi integritas bundle setelah export (`zstd -t` / `gzip -t`)
- Cek kompatibilitas versi Odoo saat restore (major version harus sama)
- Health check HTTP setelah restore
- Flag `--dry-run` untuk simulasi

### Perbaikan bug
- `fix-blank-web.sh` tidak lagi hardcode domain
- `fix-blank-web.sh` auto-detect DB dari dbfilter jika `DB` kosong
- `init-db` set password via ORM (bukan SQL mentah)

## 1.0.0 — Rilis awal

- CLI `odoo-toolkit`: install, setup, init-db, export, restore, harden, status
- Bundle self-contained (bootstrap restore tanpa git clone)
- Hardening offline: publisher-warranty, IAP, egress whitelist
- Konfigurasi terpusat `/etc/odoo/toolkit.conf`
