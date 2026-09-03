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

INSTALL_DIR="${INSTALL_DIR:-/opt/odoo-toolkit}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Jalankan sebagai root: sudo $0" >&2
  exit 1
fi

echo "[install] Copy ke ${INSTALL_DIR}..."
mkdir -p "${INSTALL_DIR}"
rsync -a --exclude='.git' "${REPO_DIR}/" "${INSTALL_DIR}/"
chmod +x "${INSTALL_DIR}/bin/odoo-toolkit" "${INSTALL_DIR}/commands/"*.sh "${INSTALL_DIR}/scripts/"*.sh
ln -sf "${INSTALL_DIR}/bin/odoo-toolkit" /usr/local/bin/odoo-toolkit

if [[ ! -f /etc/odoo/toolkit.conf ]]; then
  "${INSTALL_DIR}/bin/odoo-toolkit" init-config 2>/dev/null || true
fi

echo
echo "Selesai. Perintah: odoo-toolkit help"
