#!/usr/bin/env bash
# Perbaiki /web blank SETELAH LOGIN.
# Penyebab utama: overlay lisensi Enterprise expired + cache JS backend rusak.
# Jalankan sebagai root: /opt/odoo-cs/scripts/fix-blank-web.sh
set -euo pipefail

ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
DB="${DB:-}"
PG_PORT="${PG_PORT:-5432}"
ENTERPRISE_JS="/usr/lib/python3/dist-packages/odoo/addons/web_enterprise/static/src/webclient/home_menu/enterprise_subscription_service.js"
ENTERPRISE_JS_BAK="${ENTERPRISE_JS}.pre-archive.bak"
MARKER="OFFLINE_ARCHIVE_NO_BLOCKUI"

need_root() {
  [[ "${EUID}" -eq 0 ]] || { echo "Jalankan sebagai root" >&2; exit 1; }
}

conf_get() {
  local key="$1"
  python3 - "$ODOO_CONF" "$key" <<'PY'
import sys
from pathlib import Path
path, key = sys.argv[1], sys.argv[2]
for raw in Path(path).read_text(errors="replace").splitlines():
    line = raw.strip()
    if not line or line.startswith((";", "#", "[")):
        continue
    if "=" not in line:
        continue
    name, _, value = line.partition("=")
    if name.strip() == key:
        print(value.strip().strip("\"'"))
        break
PY
}

db_port() {
  local port
  port="$(conf_get db_port || true)"
  if [[ "$port" =~ ^[0-9]+$ ]]; then echo "$port"; elif [[ "$PG_PORT" =~ ^[0-9]+$ ]]; then echo "$PG_PORT"; fi
}

psql_db() {
  local -a args=()
  local port
  port="$(db_port)"
  [[ -n "$port" ]] && args+=(-p "$port")
  args+=(-d "$DB" -v ON_ERROR_STOP=1 "$@")
  su -s /bin/bash postgres -c "$(printf '%q ' psql "${args[@]}")"
}

patch_enterprise_blockui() {
  [[ -f "$ENTERPRISE_JS" ]] || { echo "Skip patch: $ENTERPRISE_JS tidak ada"; return 0; }
  if [[ ! -f "$ENTERPRISE_JS_BAK" ]]; then
    cp -a "$ENTERPRISE_JS" "$ENTERPRISE_JS_BAK"
    echo "Backup: $ENTERPRISE_JS_BAK"
  fi
  python3 - "$ENTERPRISE_JS" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
if "OFFLINE_ARCHIVE_NO_BLOCKUI" in text:
    print("Patch Enterprise block UI: sudah aktif")
    sys.exit(0)
old = "<t t-if=\"subscription.daysLeft &lt;= 0\">"
new = "<!-- OFFLINE_ARCHIVE_NO_BLOCKUI --><t t-if=\"false\">"
if old not in text:
    raise SystemExit(f"Tidak ketemu template block UI di {path}")
path.write_text(text.replace(old, new, 1))
print("Patch Enterprise block UI: AKTIF (overlay expired dimatikan)")
PY
}

need_root

if [[ -z "$DB" ]]; then
  DB="$(python3 - "$ODOO_CONF" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
m = re.search(r'dbfilter\s*=\s*\^?([^$\n]+)', text)
print(m.group(1).strip() if m else '')
PY
)"
fi
[[ -n "$DB" ]] || { echo "Set DB=... atau dbfilter di odoo.conf" >&2; exit 1; }

echo "=== 1/4 Perpanjang database.expiration_date lokal ==="
psql_db -c "
INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
SELECT 'database.expiration_date', '2099-12-31 23:59:59', 1, 1, (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc')
 WHERE NOT EXISTS (SELECT 1 FROM ir_config_parameter WHERE key = 'database.expiration_date');
UPDATE ir_config_parameter
   SET value = '2099-12-31 23:59:59', write_uid = 1, write_date = (now() AT TIME ZONE 'utc')
 WHERE key = 'database.expiration_date';
UPDATE ir_config_parameter
   SET value = '', write_uid = 1, write_date = (now() AT TIME ZONE 'utc')
 WHERE key = 'database.expiration_reason';
"

echo "=== 2/4 Matikan overlay Enterprise expired (JS) ==="
patch_enterprise_blockui

echo "=== 3/4 Hapus compiled assets (fix odoo.define) ==="
systemctl stop odoo
psql_db -c "
DELETE FROM ir_attachment
 WHERE url LIKE '/web/assets/%'
    OR name LIKE 'web.assets_%'
    OR name LIKE 'web.dark_mode_assets_%';
"

echo "=== 4/4 Restart Odoo ==="
systemctl start odoo
for i in $(seq 1 30); do
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:8069/web/login?db=${DB}" || echo 000)"
  echo "  tunggu HTTP ${i}/30 -> ${code}"
  [[ "$code" =~ ^(200|302|303)$ ]] && break
  sleep 2
done

echo
echo "SELESAI. Langkah browser (WAJIB):"
echo "  1) Tutup SEMUA tab Odoo"
echo "  2) Buka jendela Incognito / Private"
echo "  3) http://127.0.0.1:8069/web/login?db=${DB}"
echo "  4) Login"
echo
psql_db -Atqc "SELECT key||'='||value FROM ir_config_parameter WHERE key LIKE 'database.expiration%' ORDER BY key;"
