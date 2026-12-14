#!/usr/bin/env bash
# Pasang PostgreSQL + Odoo .deb
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root

ODOO_DEB="${ODOO_DEB:-${1:-}}"
[[ -n "$ODOO_DEB" ]] || die "Set ODOO_DEB=/path/to/odoo.deb atau: odoo-toolkit install-odoo /path/to/odoo.deb"
[[ -f "$ODOO_DEB" ]] || die "File deb tidak ditemukan: ${ODOO_DEB}"

log "Install dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || warn "apt-get update gagal — lanjut dengan index yang ada"
apt_install postgresql postgresql-client python3 python3-pip \
  zstd rsync nftables wget curl libxml2-dev libxslt1-dev libldap2-dev \
  libsasl2-dev libjpeg-dev libpq-dev libffi-dev || die "Gagal memasang dependency dasar"

if ! command -v odoo >/dev/null 2>&1; then
  log "Install Odoo deb: ${ODOO_DEB}"
  if ! dpkg -i "$ODOO_DEB"; then
    log "dpkg butuh dependency — melengkapi lewat apt-get install -f"
    apt_install -f || die "Dependency Odoo belum lengkap. Cek: sudo apt-get install -f"
  fi
else
  log "Odoo sudah terpasang: $(odoo_pkg_version)"
fi
dpkg-query -W -f='${Status}' odoo 2>/dev/null | grep -q 'install ok installed' || \
  die "Paket odoo belum terkonfigurasi penuh. Jalankan: sudo apt-get install -f"

ensure_odoo_python_deps
odoo_import_check || warn "Lanjut, tetapi service Odoo kemungkinan gagal start"

if odoo_user_is_login_user; then
  warn_box "User '${ODOO_USER}' adalah akun login (bukan user sistem)" \
    "Odoo akan berjalan sebagai user yang juga dipakai login SSH." \
    "Firewall egress (EGRESS_MODE=whitelist/strict) memblokir per-uid," \
    "sehingga ikut memutus koneksi keluar sesi login Anda." \
    "Saran: set EGRESS_MODE=off di /etc/odoo/toolkit.conf, atau jalankan Odoo" \
    "dengan user sistem terpisah (useradd -r) lalu set ODOO_USER."
fi

ensure_odoo_user
mkdir -p /var/log/odoo "$(conf_data_dir)" /etc/odoo
chown -R "${ODOO_USER}:${ODOO_USER}" /var/log/odoo "$(conf_data_dir)" 2>/dev/null || true

if [[ ! -f "$ODOO_CONF" ]]; then
  if [[ -f /etc/odoo/odoo.conf ]]; then
    :
  elif [[ -f /usr/share/odoo/odoo.conf ]]; then
    cp -a /usr/share/odoo/odoo.conf "$ODOO_CONF"
  else
    ADMIN_PASSWD="$(openssl rand -hex 16 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    cat > "$ODOO_CONF" <<EOF
[options]
admin_passwd = ${ADMIN_PASSWD}
db_host = False
db_port = False
db_user = ${ODOO_USER}
db_password = False
addons_path = $(core_addons_path)
data_dir = $(conf_data_dir)
logfile = /var/log/odoo/odoo.log
EOF
  fi
  chown "${ODOO_USER}:${ODOO_USER}" "$ODOO_CONF"
  chmod 640 "$ODOO_CONF"
fi

systemctl enable "${ODOO_SERVICE}" 2>/dev/null || true
# Service mungkin sudah start (dan gagal) dari postinst sebelum dependency lengkap
odoo_service restart || true
sleep 3
odoo_service_diagnose || true
log "Odoo siap. Versi: $(odoo_pkg_version)"
