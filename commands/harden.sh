#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

DB="${1:-${DB:-$(detect_primary_db 2>/dev/null || true)}}"
[[ -n "$DB" ]] || die "Set DB=... atau: odoo-toolkit harden nama_db"
validate_db_name "$DB"
LAN_CIDR="$(resolve_lan_cidr)"
WHITELIST="${WHITELIST_FILE}"
EGRESS_EXAMPLE="${TOOLKIT_ROOT}/config/egress-whitelist.example"
need_root

if [[ "$EGRESS_MODE" != "off" ]] && odoo_user_is_login_user && [[ "${EGRESS_FORCE:-0}" != "1" ]]; then
  warn_box "Egress ${EGRESS_MODE} DILEWATI: user '${ODOO_USER}' adalah akun login" \
    "Firewall egress memblokir koneksi keluar per-uid '${ODOO_USER}'. Karena user ini" \
    "juga dipakai login (SSH/tool), koneksi keluar sesi Anda ikut terputus." \
    "Solusi: jalankan Odoo dengan user sistem terpisah (useradd -r), set ODOO_USER," \
    "atau paksa dengan EGRESS_FORCE=1 jika memang disengaja."
  EGRESS_MODE=off
fi

log "Hardening: ${DB} | egress=${EGRESS_MODE} | LAN=${LAN_CIDR}"

# Firewall egress DULU — sebelum langkah-langkah di bawah menyalakan ulang Odoo — supaya tidak
# ada saat di mana Odoo berjalan di server ini tanpa blokir (penting saat cutover: database
# tidak dinetralkan, cron yang jatuh tempo bisa langsung jalan).
case "$EGRESS_MODE" in
  whitelist)
    [[ -f "$WHITELIST" ]] || { mkdir -p /etc/odoo; cp -a "$EGRESS_EXAMPLE" "$WHITELIST"; }
    ODOO_USER="$ODOO_USER" EGRESS_LAN_CIDR="$LAN_CIDR" \
      "${SCRIPTS_ROOT}/generate-odoo-egress-nft.sh" "$WHITELIST" "$LAN_CIDR"
    install_egress_block_unit
    nft -f /etc/nftables.d/odoo-egress.nft
    install_egress_guard
    systemctl daemon-reload
    systemctl enable --now odoo-egress-block.service odoo-egress-guard.timer
    log "Egress whitelist aktif (dimuat sebelum Odoo dinyalakan; Odoo tidak bisa start tanpa aturan ini)"
    ;;
  strict)
    if [[ -x "${SCRIPTS_ROOT}/odoo-egress.sh" ]]; then
      "${SCRIPTS_ROOT}/odoo-egress.sh" apply
      install_egress_guard
      systemctl daemon-reload
      systemctl enable --now odoo-egress-guard.timer
    fi
    ;;
  off)
    remove_egress_guard
    log "Egress dilewati"
    ;;
  *)
    die "EGRESS_MODE invalid: ${EGRESS_MODE}"
    ;;
esac

[[ -x "${SCRIPTS_ROOT}/disable-publisher-warranty.sh" ]] && \
  ODOO_CONF="$ODOO_CONF" "${SCRIPTS_ROOT}/disable-publisher-warranty.sh" apply

[[ -x "${SCRIPTS_ROOT}/block-odoo-servers.sh" ]] && \
  ODOO_CONF="$ODOO_CONF" "${SCRIPTS_ROOT}/block-odoo-servers.sh" apply

if [[ -x "${SCRIPTS_ROOT}/fix-blank-web.sh" ]]; then
  DB="$DB" ODOO_CONF="$ODOO_CONF" "${SCRIPTS_ROOT}/fix-blank-web.sh"
else
  psql_as_postgres -d "$DB" -c "
    UPDATE ir_config_parameter SET value='2099-12-31 23:59:59' WHERE key='database.expiration_date';
    UPDATE ir_config_parameter SET value='' WHERE key='database.expiration_reason';
  " 2>/dev/null || true
fi

log "Hardening selesai"
