#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root

mkdir -p /etc/odoo
db="$(detect_primary_db 2>/dev/null || true)"
data="$(conf_data_dir 2>/dev/null || echo /var/lib/odoo)"
lan="$(detect_lan_cidr 2>/dev/null || true)"

cat > "${TOOLKIT_CONF}" <<EOF
# Odoo Toolkit — $(date '+%Y-%m-%d %H:%M:%S')
DB=${db}
INSTALL_DIR=${INSTALL_DIR}
ODOO_CONF=${ODOO_CONF}
DATA_DIR=${data}
ODOO_SERVICE=${ODOO_SERVICE}
ODOO_USER=${ODOO_USER}
OUTPUT_DIR=${OUTPUT_DIR}
STOP_ODOO=${STOP_ODOO}
APPLY_HARDENING=${APPLY_HARDENING}
EGRESS_MODE=${EGRESS_MODE}
EGRESS_LAN_CIDR=${lan}
WHITELIST_FILE=${WHITELIST_FILE}
INIT_MODULES=${INIT_MODULES:-base}
WITHOUT_DEMO=${WITHOUT_DEMO:-1}
EOF

if [[ ! -f "${WHITELIST_FILE}" ]]; then
  cp -a "${TOOLKIT_ROOT}/config/egress-whitelist.example" "${WHITELIST_FILE}"
  log "Whitelist template: ${WHITELIST_FILE}"
fi

log "Config: ${TOOLKIT_CONF}"
echo "  DB=${db:-'(auto)'}"
echo "  DATA_DIR=${data}"
echo "  EGRESS_LAN_CIDR=${lan:-'(auto saat runtime)'}"
