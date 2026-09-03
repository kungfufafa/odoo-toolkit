#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root
[[ -x "${SCRIPTS_ROOT}/scan-odoo-outbound.sh" ]] || die "Script tidak ada: ${SCRIPTS_ROOT}/scan-odoo-outbound.sh"
export ODOO_CONF
exec "${SCRIPTS_ROOT}/scan-odoo-outbound.sh" "$@"
