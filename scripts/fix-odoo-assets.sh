#!/usr/bin/env bash
# Perbaiki layar login/backend blank: odoo.define is not a function
# (bundle JS web.assets_* korup setelah restart). Jalankan sebagai root.
set -euo pipefail

ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
PG_PORT="${PG_PORT:-5432}"

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Jalankan sebagai root: $0" >&2
    exit 1
  fi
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
  if [[ "$port" =~ ^[0-9]+$ ]]; then
    echo "$port"
  elif [[ "${PG_PORT}" =~ ^[0-9]+$ ]]; then
    echo "$PG_PORT"
  fi
}

psql_as_postgres() {
  local -a args=()
  local port
  port="$(db_port)"
  if [[ -n "${port}" ]]; then
    args+=(-p "$port")
  fi
  args+=("$@")
  su -s /bin/bash postgres -c "$(printf '%q ' psql "${args[@]}")"
}

odoo_databases() {
  psql_as_postgres -Atqc "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres' ORDER BY 1"
}

has_table() {
  local db="$1" table="$2"
  local rel
  rel="$(psql_as_postgres -d "$db" -Atqc "SELECT to_regclass('public.${table}')")"
  [[ "$rel" == *"$table"* ]]
}

need_root
trap 'systemctl start odoo || true' EXIT
echo "Stop odoo supaya attachment aset tidak ditulis ulang di tengah jalan"
systemctl stop odoo

while IFS= read -r db; do
  [[ -z "$db" ]] && continue
  if ! has_table "$db" ir_attachment; then
    continue
  fi
  echo "Hapus compiled assets di database ${db}"
  psql_as_postgres -d "$db" -v ON_ERROR_STOP=1 -c "
    DELETE FROM ir_attachment
     WHERE url LIKE '/web/assets/%'
        OR name LIKE 'web.assets_%'
        OR name LIKE 'web.dark_mode_assets_%';
  "
done < <(odoo_databases)

echo "Start odoo"
systemctl start odoo
sleep 3
systemctl --no-pager --full status odoo | sed -n '1,14p'
echo
echo "Cek HTTP login"
curl -sS -o /dev/null -w "GET /web/login -> HTTP %{http_code}\n" --max-time 20 "http://127.0.0.1:8069/web/login" || true
echo
echo "Selesai. Di browser: Ctrl+Shift+R (hard refresh) atau jendela Incognito."
echo "Kalau masih blank, buka: /web/login?debug=1"
