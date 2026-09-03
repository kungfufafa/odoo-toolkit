#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root
[[ -x "${SCRIPTS_ROOT}/recover-odoo.sh" ]] || die "Script tidak ada: ${SCRIPTS_ROOT}/recover-odoo.sh"
exec "${SCRIPTS_ROOT}/recover-odoo.sh" "$@"
