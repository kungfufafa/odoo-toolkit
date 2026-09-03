#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
cat <<'HELP'
Odoo Toolkit — install, migrate, restore, harden (plug & play)

Instalasi toolkit:
  curl -fsSL .../install.sh | sudo bash
  git clone ... && cd odoo-toolkit && sudo ./install.sh

Server baru (Odoo belum ada):
  sudo odoo-toolkit init-config
  sudo ODOO_DEB=/path/odoo_16.deb odoo-toolkit setup
  sudo odoo-toolkit init-db --db production --modules base,sale

Migrasi / backup:
  sudo odoo-toolkit export
  scp /var/backups/odoo-toolkit-*.tar.zst root@TUJUAN:/var/backups/

Restore / pindah server:
  sudo ODOO_DEB=/path/odoo_16.deb odoo-toolkit setup    # jika Odoo belum ada
  sudo NEW_BASE_URL=https://odoo.domain.com odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst

Perintah:
  install          Pasang toolkit ke /opt/odoo-toolkit + symlink CLI
  setup            PostgreSQL + Odoo deb + toolkit + config (server baru)
  install-odoo     Pasang Odoo deb saja
  init-config      Buat /etc/odoo/toolkit.conf otomatis
  init-db          Buat database Odoo baru
  export|backup    Backup bundle siap pindah server
  import|restore   Restore bundle
  harden           Offline hardening (publisher, IAP, egress, UI)
  status           Cek konfigurasi & hardening

Flag global:
  --dry-run        Tampilkan aksi tanpa eksekusi
  --yes, -y        Lewati konfirmasi (hati-hati)
  --force          Paksa operasi destruktif

Variabel env: DB, ODOO_DEB, NEW_BASE_URL, EGRESS_MODE, INSTALL_DIR, ...
HELP
