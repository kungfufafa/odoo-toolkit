#!/usr/bin/env bash
# Pulihkan Odoo dari 503 / service mati. Jalankan sebagai root.
set -euo pipefail

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Jalankan sebagai root: $0" >&2
    exit 1
  fi
}

need_root

echo "==== systemd ===="
systemctl start odoo
sleep 2
systemctl --no-pager --full status odoo | sed -n '1,16p' || true

echo
echo "==== memori ===="
free -h

echo
echo "==== log terakhir ===="
if [[ -r /var/log/odoo/odoo-server.log ]]; then
  tail -n 40 /var/log/odoo/odoo-server.log
else
  journalctl -u odoo -n 40 --no-pager
fi

echo
echo "==== tunggu HTTP (303 = redirect, itu normal) ===="
ok=0
for i in $(seq 1 24); do
  code="$(curl -sS -o /tmp/odoo-http-body.txt -w "%{http_code}" --max-time 15 "http://127.0.0.1:8069/web/login" || echo 000)"
  echo "percobaan ${i}/24 -> HTTP ${code}"
  if [[ "$code" =~ ^(200|302|303)$ ]]; then
    ok=1
    break
  fi
  sleep 5
done

echo
if [[ "$ok" -eq 1 ]]; then
  echo "Odoo merespons (${code}). Buka /web/database/selector lalu pilih mkli_local."
  echo "Hard refresh browser (Ctrl+Shift+R) atau jendela Incognito."
else
  echo "Masih belum 200. Cuplikan body:"
  head -c 400 /tmp/odoo-http-body.txt 2>/dev/null || true
  echo
  echo "Cek error Python:"
  grep -E "ERROR|Traceback|MemoryError|killed" /var/log/odoo/odoo-server.log | tail -n 20 || true
fi
