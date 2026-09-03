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
  TOOLKIT_ROOT="$REPO_DIR"
else
  TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# shellcheck source=lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
need_root
install_toolkit_to "${INSTALL_DIR:-/opt/odoo-toolkit}"

if [[ ! -f /etc/odoo/toolkit.conf ]]; then
  "${INSTALL_DIR}/bin/odoo-toolkit" init-config 2>/dev/null || true
fi

echo
echo "Selesai. Perintah: odoo-toolkit help"
