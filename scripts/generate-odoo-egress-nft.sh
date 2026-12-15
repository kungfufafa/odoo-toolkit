#!/usr/bin/env bash
# Generate nft rules: block Odoo outbound except whitelist + LAN.
#   generate-odoo-egress-nft.sh [WHITELIST_FILE] [LAN_CIDR[, CIDR...]] [OUT]
# Aturan divalidasi (nft -c) sebelum dipasang; bila tidak valid, file lama tidak disentuh.
# EGRESS_CHECK_ONLY=1: hanya generate + validasi ke file sementara, tanpa memasang apa pun.
set -euo pipefail

TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

WHITELIST_FILE="${1:-${WHITELIST_FILE:-/etc/odoo/egress-whitelist.conf}}"
LAN_CIDR="${2:-$(resolve_lan_cidr)}"
OUT="${3:-/etc/nftables.d/odoo-egress.nft}"
ODOO_USER="${ODOO_USER:-odoo}"

need_root
if [[ "${EGRESS_CHECK_ONLY:-0}" == "1" && "${EGRESS_MODE}" != "whitelist" ]]; then
  log "EGRESS_MODE=${EGRESS_MODE}: tidak ada aturan whitelist yang perlu dicek"
  exit 0
fi
command -v nft >/dev/null 2>&1 || die "nft belum terpasang (apt install nftables) — firewall egress tidak bisa dipasang"

resolve_entries() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line// /}"
    [[ -z "$line" ]] && continue
    if [[ "$line" == *"/"* ]] || [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$line"
      continue
    fi
    local host="$line"
    if [[ "$line" == *"*"* ]]; then
      host="${line#\*\.}"
    fi
    getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u || true
  done < "$file"
}

# Jaringan IPv4 dalam bentuk kanonik (30.30.30.39/24 → 30.30.30.0/24), tanpa duplikat maupun
# tumpang tindih — nft menolak interval yang bertabrakan. Masukan dipisah koma/spasi/baris.
normalize_nets() {
  python3 -I -c '
import ipaddress, sys
nets = []
for tok in sys.stdin.read().replace(",", " ").split():
    try:
        net = ipaddress.ip_network(tok, strict=False)
    except ValueError:
        continue
    if net.version == 4:
        nets.append(net)
print(", ".join(str(n) for n in ipaddress.collapse_addresses(nets)))
'
}

ALLOW_NETS="$(printf '%s\n' 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 "$LAN_CIDR" | normalize_nets)"
WHITELIST_NETS="$(resolve_entries "$WHITELIST_FILE" | normalize_nets)"

mkdir -p "$(dirname "$OUT")"
TMP="$(mktemp "$(dirname "$OUT")/.odoo-egress.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
{
  cat <<'HDR'
#!/usr/sbin/nft -f
# Dibuat oleh odoo-toolkit (generate-odoo-egress-nft.sh) — jangan diedit manual.
# "add" lalu "delete" = kosongkan tabel bila sudah ada (jalan di semua versi nft).
add table inet odoo_egress
delete table inet odoo_egress
table inet odoo_egress {
  set whitelist_ips {
    type ipv4_addr
    flags interval
HDR
  # Set tanpa isi tidak boleh ditulis "elements = { }" — itu salah sintaks bagi nft
  [[ -n "$WHITELIST_NETS" ]] && printf '    elements = { %s }\n' "$WHITELIST_NETS"
  cat <<HDR
  }
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid != ${ODOO_USER} accept
    ct state established,related accept
    ip daddr { ${ALLOW_NETS} } accept
    ip daddr @whitelist_ips accept
    ip6 daddr { ::1, fe80::/10, fc00::/7 } accept
    meta skuid ${ODOO_USER} reject with icmpx admin-prohibited
  }
}
HDR
} > "$TMP"

# Validasi tanpa menerapkan. Tanpa root, nft tetap mem-parse (error sintaks terlihat) tetapi
# tidak bisa membuka netlink — itu bukan kesalahan aturan.
CHECK_RC=0
CHECK_OUT="$(nft -c -f "$TMP" 2>&1)" || CHECK_RC=$?
if [[ "$CHECK_RC" -ne 0 ]]; then
  REAL_ERRORS="$(grep -i 'error' <<<"$CHECK_OUT" | grep -v 'Operation not permitted' || true)"
  if [[ -n "$REAL_ERRORS" || "${EUID}" -eq 0 ]]; then
    printf '%s\n' "$CHECK_OUT" >&2
    die "Aturan firewall egress tidak valid — tidak dipasang (whitelist: ${WHITELIST_FILE}, LAN: ${LAN_CIDR})"
  fi
fi

if [[ "${EGRESS_CHECK_ONLY:-0}" == "1" ]]; then
  log "Aturan egress valid (LAN: ${ALLOW_NETS}${WHITELIST_NETS:+; whitelist: ${WHITELIST_NETS}})"
  exit 0
fi

mv "$TMP" "$OUT"
trap - EXIT
chmod 0644 "$OUT"
log "Generated: $OUT"
