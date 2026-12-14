#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

echo "=== Odoo Toolkit ==="
echo "  Root       : ${TOOLKIT_ROOT}"
echo "  Config     : ${TOOLKIT_CONF} $([ -f "${TOOLKIT_CONF}" ] && echo OK || echo '(belum ada)')"
echo "  INSTALL_DIR: ${INSTALL_DIR}"
echo "  ODOO_CONF  : ${ODOO_CONF}"
echo "  DB         : ${DB:-$(detect_primary_db 2>/dev/null || echo '?')}"
echo "  DATA_DIR   : $(conf_data_dir)"
echo "  Odoo pkg   : $(odoo_pkg_version)"
echo "  LAN CIDR   : $(resolve_lan_cidr)"
if odoo_user_is_login_user 2>/dev/null; then
  echo "  ODOO_USER  : ${ODOO_USER} (akun login — egress whitelist/strict dilewati otomatis)"
else
  echo "  ODOO_USER  : ${ODOO_USER}"
fi
echo
echo "=== Service ==="
odoo_service is-active 2>/dev/null || echo "  ${ODOO_SERVICE}: tidak aktif"
echo
echo "=== Custom addons ==="
detect_custom_addons 2>/dev/null | sed 's/^/  /' || echo "  (tidak ada)"
echo
echo "=== Hardening ==="
[[ -x "${SCRIPTS_ROOT}/disable-publisher-warranty.sh" ]] && \
  "${SCRIPTS_ROOT}/disable-publisher-warranty.sh" status 2>/dev/null || true
[[ -x "${SCRIPTS_ROOT}/block-odoo-servers.sh" ]] && \
  "${SCRIPTS_ROOT}/block-odoo-servers.sh" status 2>/dev/null || true
systemctl is-active odoo-egress-block 2>/dev/null || echo "  egress: tidak aktif"
