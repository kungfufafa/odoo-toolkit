#!/usr/bin/env bash
# Bootstrap server baru: deps + odoo + toolkit + config
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root

ODOO_DEB="${1:-${ODOO_DEB:-}}"
if [[ -z "$ODOO_DEB" && -n "${PACKAGES_DIR:-}" ]]; then
  ODOO_DEB="$(find "$PACKAGES_DIR" -maxdepth 1 -type f -name 'odoo_*.deb' 2>/dev/null | head -1 || true)"
fi
if [[ -z "$ODOO_DEB" ]] && ! command -v odoo >/dev/null 2>&1; then
  die "Setup butuh ODOO_DEB=/path/to/odoo_16.deb (atau PACKAGES_DIR=/folder berisi odoo_*.deb)"
fi

if [[ -n "$ODOO_DEB" ]]; then
  "${TOOLKIT_ROOT}/commands/install-odoo.sh" "$ODOO_DEB"
else
  "${TOOLKIT_ROOT}/commands/install-odoo.sh"
fi
install_toolkit_to "${INSTALL_DIR}"
TOOLKIT_ROOT="${INSTALL_DIR}"
source "${TOOLKIT_ROOT}/lib/common.sh"
"${TOOLKIT_ROOT}/commands/init-config.sh"

log "=== Setup selesai ==="
echo "Langkah berikutnya:"
echo "  odoo-toolkit restore /path/to/bundle.tar.zst   # restore migrasi"
echo "  odoo-toolkit init-db --db nama_db               # atau database baru"
