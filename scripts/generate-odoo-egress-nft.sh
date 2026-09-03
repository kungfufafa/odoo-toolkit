#!/usr/bin/env bash
# Generate nft rules: block Odoo outbound except whitelist + LAN.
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

mkdir -p "$(dirname "$OUT")"
{
  cat <<'HDR'
#!/usr/sbin/nft -f
destroy table inet odoo_egress
table inet odoo_egress {
  set whitelist_ips {
    type ipv4_addr
    flags interval
    elements = {
HDR
  resolve_entries "$WHITELIST_FILE" | sort -u | while read -r ip; do
    [[ -n "$ip" ]] && printf '      %s,\n' "$ip"
  done
  cat <<HDR
    }
  }
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid != ${ODOO_USER} accept
    ct state established,related accept
    ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, ${LAN_CIDR} } accept
    ip daddr @whitelist_ips accept
    ip6 daddr { ::1, fe80::/10, fc00::/7 } accept
    meta skuid ${ODOO_USER} reject with icmpx admin-prohibited
  }
}
HDR
} > "$OUT"
chmod 0644 "$OUT"
log "Generated: $OUT"
