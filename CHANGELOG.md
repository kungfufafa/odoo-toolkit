# Changelog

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
