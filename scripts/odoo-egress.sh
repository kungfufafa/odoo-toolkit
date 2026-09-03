#!/usr/bin/env bash
# Block or restore outbound Internet for the Odoo service user only.
# Usage (as root): odoo-egress.sh apply|remove|status
set -euo pipefail

NFT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/odoo-egress.nft"
NFT_DST="/etc/nftables.d/odoo-egress.nft"
UNIT_DST="/etc/systemd/system/odoo-egress-block.service"
TABLE="inet odoo_egress"

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Jalankan dengan sudo: sudo $0 ${1:-apply}" >&2
    exit 1
  fi
}

install_unit() {
  mkdir -p /etc/nftables.d
  install -m 0644 "$NFT_SRC" "$NFT_DST"
  cat >"$UNIT_DST" <<EOF
[Unit]
Description=Block Odoo outbound Internet (uid odoo)
After=network-pre.target
Before=odoo.service
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${NFT_DST}
ExecStop=/usr/sbin/nft delete table ${TABLE}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable odoo-egress-block.service
}

apply_rules() {
  need_root apply
  command -v nft >/dev/null || { echo "nft tidak ditemukan" >&2; exit 1; }
  getent passwd odoo >/dev/null || { echo "user odoo tidak ditemukan" >&2; exit 1; }
  install_unit
  nft -f "$NFT_DST"
  echo "Aturan egress Odoo aktif dan akan dimuat ulang saat boot."
  status_rules
  verify_rules
}

remove_rules() {
  need_root remove
  if nft list table $TABLE >/dev/null 2>&1; then
    nft delete table $TABLE
  fi
  if [[ -f "$UNIT_DST" ]]; then
    systemctl disable --now odoo-egress-block.service 2>/dev/null || true
    rm -f "$UNIT_DST"
    systemctl daemon-reload
  fi
  rm -f "$NFT_DST"
  echo "Blokir internet keluar Odoo sudah dicabut."
  status_rules
}

status_rules() {
  echo "---- nft table ${TABLE} ----"
  if nft list table $TABLE >/dev/null 2>&1; then
    nft list table $TABLE
  else
    echo "(tidak aktif)"
  fi
  echo "---- systemd ----"
  systemctl is-enabled odoo-egress-block.service 2>/dev/null || echo "unit tidak terpasang"
  systemctl is-active odoo-egress-block.service 2>/dev/null || true
}

verify_rules() {
  echo "---- uji koneksi sebagai user odoo ----"
  if su -s /bin/bash odoo -c 'python3 - <<'"'"'PY'"'"'
import socket, sys
try:
    socket.create_connection(("127.0.0.1", 5432), 5).close()
    print("OK   localhost:5432 (PostgreSQL)")
except Exception as exc:
    print("GAGAL localhost:5432:", exc)
    sys.exit(1)
try:
    socket.create_connection(("1.1.1.1", 443), 5).close()
    print("GAGAL blokir: 1.1.1.1:443 masih tembus")
    sys.exit(1)
except OSError:
    print("OK   internet 1.1.1.1:443 ditolak")
PY'; then
    echo "Verifikasi berhasil."
  else
    echo "Verifikasi gagal. Cek aturan nft di atas." >&2
    exit 1
  fi
}

cmd="${1:-}"
case "$cmd" in
  apply) apply_rules ;;
  remove) remove_rules ;;
  status) status_rules ;;
  *)
    echo "Usage: sudo $0 apply|remove|status" >&2
    exit 1
    ;;
esac
