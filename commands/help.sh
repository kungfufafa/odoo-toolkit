#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
cat <<'HELP'
Odoo Toolkit — install, migrate, restore, harden (plug & play)

Tanpa argumen di terminal interaktif, membuka menu TUI (panah / angka / Enter).
  sudo odoo-toolkit
  sudo odoo-toolkit tui          # paksa buka menu interaktif

Instalasi toolkit:
  git clone ... && cd odoo-toolkit && sudo ./install.sh

Server baru (Odoo belum ada):
  sudo odoo-toolkit init-config
  sudo ODOO_DEB=/path/odoo_16.deb odoo-toolkit setup
  sudo odoo-toolkit init-db --db production --modules base,sale

Migrasi / backup:
  sudo odoo-toolkit export
  scp /var/backups/odoo-toolkit-*.tar.zst root@TUJUAN:/var/backups/

Pindah server otomatis via SSH — hanya Odoo (DB, filestore, addons, config, paket), bukan
seluruh isi server. File .deb Odoo tidak wajib: di-repack dari paket terpasang bila perlu.
  sudo odoo-toolkit inventory                           # apa saja yang ikut pindah
  sudo odoo-toolkit migrate USER@IP-BARU --dry-run      # cek dulu
  sudo odoo-toolkit migrate USER@IP-BARU                # uji coba, server ini tetap jalan
  sudo odoo-toolkit migrate USER@IP-BARU --cutover      # pindah final, Odoo di sini dimatikan

Restore / pindah server manual:
  sudo ODOO_DEB=/path/odoo_16.deb odoo-toolkit setup    # jika Odoo belum ada
  sudo NEW_BASE_URL=https://odoo.domain.com odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst

Restore backup .zip Odoo (Database Manager / odoo.com / Odoo.sh):
  sudo odoo-toolkit restore "/path/Backup Odoo.zip" --db production
  sudo odoo-toolkit restore backup.zip --db staging --neutralize   # server uji

Perintah:
  (tanpa argumen)  Menu interaktif TUI
  tui|menu         Paksa buka menu interaktif
  install          Pasang toolkit ke /opt/odoo-toolkit + symlink CLI
  setup            PostgreSQL + Odoo deb + toolkit + config (server baru)
  install-odoo     Pasang Odoo deb saja
  init-config      Buat /etc/odoo/toolkit.conf otomatis
  init-db          Buat database Odoo baru
  export|backup    Backup bundle siap pindah server
  import|restore   Restore bundle toolkit atau backup .zip Odoo
  migrate|move     Pindahkan Odoo ke server lain via SSH (satu perintah)
  inventory|audit  Lihat apa yang akan dipindah + hal yang perlu dibereskan
  harden           Offline hardening (publisher, IAP, egress, UI)
  status           Cek konfigurasi & hardening
  scan             Pindai koneksi outbound Odoo
  recover          Pulihkan service Odoo yang mati / 503
  fix-assets       Hapus compiled assets (UI blank)
  version          Cetak versi toolkit

Flag global:
  --dry-run        Tampilkan aksi tanpa eksekusi
  --yes, -y        Lewati konfirmasi (hati-hati)
  --force          Paksa operasi destruktif

Variabel env: DB, ODOO_DEB, NEW_BASE_URL, EGRESS_MODE, INSTALL_DIR, NEUTRALIZE, ...
  RESTORE_JOBS=N   Job paralel pg_restore (default: jumlah CPU, maks 8)
  VERIFY=0         Lewati verifikasi jumlah baris tiap tabel saat export/restore
  ZSTD_LEVEL=3     Level kompresi arsip (naikkan hanya bila RAM longgar)
  EGRESS_FORCE=1   Paksa firewall egress walau ODOO_USER adalah akun login
  APT_FALLBACK_MIRROR  Mirror apt cadangan bila mirror utama gagal (default archive.ubuntu.com)
  OTK_NO_TUI=1     Jangan buka TUI saat tanpa argumen (tetap tampilkan help)
HELP
