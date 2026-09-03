#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
if declare -F toolkit_version >/dev/null 2>&1; then
  echo "odoo-toolkit $(toolkit_version)"
else
  ver="$(tr -d '[:space:]' < "${TOOLKIT_ROOT}/VERSION" 2>/dev/null || true)"
  echo "odoo-toolkit ${ver:-0.0.0-dev}"
fi
