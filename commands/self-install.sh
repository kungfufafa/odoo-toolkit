#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
need_root
install_toolkit_to "${INSTALL_DIR}"
log "Selesai. Jalankan: odoo-toolkit init-config"
