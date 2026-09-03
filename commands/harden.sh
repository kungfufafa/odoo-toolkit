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

log "Hardening: ${DB} | egress=${EGRESS_MODE} | LAN=${LAN_CIDR}"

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

case "$EGRESS_MODE" in
  whitelist)
    [[ -f "$WHITELIST" ]] || { mkdir -p /etc/odoo; cp -a "$EGRESS_EXAMPLE" "$WHITELIST"; }
    ODOO_USER="$ODOO_USER" EGRESS_LAN_CIDR="$LAN_CIDR" \
      "${SCRIPTS_ROOT}/generate-odoo-egress-nft.sh" "$WHITELIST" "$LAN_CIDR"
    cat >/etc/systemd/system/odoo-egress-block.service <<EOF
[Unit]
Description=Block Odoo outbound (whitelist)
After=network-pre.target
Before=${ODOO_SERVICE}.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables.d/odoo-egress.nft
ExecStop=/usr/sbin/nft delete table inet odoo_egress

[Install]
WantedBy=multi-user.target
EOF
    nft -f /etc/nftables.d/odoo-egress.nft
    systemctl daemon-reload
    systemctl enable odoo-egress-block.service
    log "Egress whitelist aktif"
    ;;
  strict)
    [[ -x "${SCRIPTS_ROOT}/odoo-egress.sh" ]] && "${SCRIPTS_ROOT}/odoo-egress.sh" apply
    ;;
  off)
    log "Egress dilewati"
    ;;
  *)
    die "EGRESS_MODE invalid: ${EGRESS_MODE}"
    ;;
esac

log "Hardening selesai"
