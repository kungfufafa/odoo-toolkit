#!/usr/bin/env bash
# Bootstrap server baru: deps + odoo + toolkit + config
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root

ODOO_DEB="${ODOO_DEB:-${1:-}}"
[[ -n "$ODOO_DEB" ]] || die "Setup butuh ODOO_DEB=/path/to/odoo_16.deb"

"${TOOLKIT_ROOT}/commands/install-odoo.sh" "$ODOO_DEB"
install_toolkit_to "${INSTALL_DIR}"
TOOLKIT_ROOT="${INSTALL_DIR}"
source "${TOOLKIT_ROOT}/lib/common.sh"
"${TOOLKIT_ROOT}/commands/init-config.sh"

log "=== Setup selesai ==="
echo "Langkah berikutnya:"
echo "  odoo-toolkit restore /path/to/bundle.tar.zst   # restore migrasi"
echo "  odoo-toolkit init-db --db nama_db               # atau database baru"
