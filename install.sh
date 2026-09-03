#!/usr/bin/env bash
# Install Odoo Toolkit ke /opt/odoo-toolkit
set -euo pipefail

FROM_GIT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-git) FROM_GIT="$2"; shift 2 ;;
    *) shift ;;
  esac
done

if [[ -n "$FROM_GIT" ]]; then
  REPO_DIR="$(mktemp -d)"
  git clone --depth 1 "$FROM_GIT" "$REPO_DIR"
  trap 'rm -rf "$REPO_DIR"' EXIT
else
  REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

TOOLKIT_ROOT="$REPO_DIR"
export TOOLKIT_ROOT
# shellcheck source=lib/common.sh
source "${REPO_DIR}/lib/common.sh"
load_config
need_root

install_toolkit_to "${INSTALL_DIR}"

if [[ ! -f "${TOOLKIT_CONF}" ]]; then
  "${INSTALL_DIR}/bin/odoo-toolkit" init-config 2>/dev/null || true
fi

echo
echo "Selesai. Jalankan: sudo odoo-toolkit"
