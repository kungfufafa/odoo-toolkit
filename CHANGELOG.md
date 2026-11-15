# Changelog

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
