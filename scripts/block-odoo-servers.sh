#!/usr/bin/env bash
# Blokir kontak ke server Odoo S.A. (*.odoo.com / openerp.com / odoofin / odoocdn API).
# iSeller dan internet lain tidak disentuh.
# Jalankan sebagai root: ./block-odoo-servers.sh apply|status
# Tidak me-restart Odoo.
set -euo pipefail

ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
PG_PORT="${PG_PORT:-5432}"
SINK="http://127.0.0.1/odoo-server-disabled"

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Jalankan sebagai root: $0 apply" >&2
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

set_param() {
  local db="$1" key="$2" value="$3"
  psql_as_postgres -d "$db" -v ON_ERROR_STOP=1 -c "
    INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
    SELECT '${key}', '${value}', 1, 1, (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc')
     WHERE NOT EXISTS (SELECT 1 FROM ir_config_parameter WHERE key = '${key}');
    UPDATE ir_config_parameter
       SET value = '${value}', write_uid = 1, write_date = (now() AT TIME ZONE 'utc')
     WHERE key = '${key}';
  " >/dev/null
}

disable_odoo_crons() {
  local db="$1"
  psql_as_postgres -d "$db" -v ON_ERROR_STOP=1 <<'SQL'
UPDATE ir_cron
   SET active = false
 WHERE id IN (
       SELECT res_id FROM ir_model_data
        WHERE (module, name) IN (
              ('mail', 'ir_cron_module_update_notification'),
              ('sms', 'ir_cron_sms_scheduler_action'),
              ('snailmail', 'snailmail_print'),
              ('currency_rate_live', 'ir_cron_currency_update'),
              ('crm_iap_enrich', 'ir_cron_lead_enrichment'),
              ('account_online_synchronization', 'online_sync_cron')
        )
 );
SQL
}

show_status() {
  local db="$1"
  echo
  echo "========== ${db} =========="
  echo "-- endpoint Odoo --"
  psql_as_postgres -d "$db" -P pager=off -c "
    SELECT key, value FROM ir_config_parameter
     WHERE key IN (
       'iap.endpoint','sms.endpoint','snailmail.endpoint','reveal.endpoint',
       'enrich.endpoint','iap.partner_autocomplete.endpoint',
       'currency_rate_live.iap_proxy_url','odoo_ocn.endpoint',
       'web_editor.media_library_endpoint'
     )
     ORDER BY key;
  "
  echo "-- cron ke server Odoo (active) --"
  psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT c.id, COALESCE(c.cron_name::text, s.name::text) AS name, c.active
  FROM ir_cron c
  JOIN ir_act_server s ON s.id = c.ir_actions_server_id
 WHERE c.id IN (
       SELECT res_id FROM ir_model_data
        WHERE (module, name) IN (
              ('mail', 'ir_cron_module_update_notification'),
              ('sms', 'ir_cron_sms_scheduler_action'),
              ('snailmail', 'snailmail_print'),
              ('currency_rate_live', 'ir_cron_currency_update'),
              ('crm_iap_enrich', 'ir_cron_lead_enrichment'),
              ('account_online_synchronization', 'online_sync_cron')
        )
 )
 ORDER BY 1;
SQL
}

apply_all() {
  need_root
  local db
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    if ! has_table "$db" ir_config_parameter; then
      continue
    fi
    echo "Database ${db}: arahkan endpoint Odoo ke localhost + matikan cron IAP"
    set_param "$db" iap.endpoint "$SINK"
    set_param "$db" sms.endpoint "$SINK"
    set_param "$db" snailmail.endpoint "$SINK"
    set_param "$db" reveal.endpoint "$SINK"
    set_param "$db" enrich.endpoint "$SINK"
    set_param "$db" iap.partner_autocomplete.endpoint "$SINK"
    set_param "$db" currency_rate_live.iap_proxy_url "$SINK"
    set_param "$db" odoo_ocn.endpoint "$SINK"
    set_param "$db" web_editor.media_library_endpoint "$SINK"
    if has_table "$db" ir_cron; then
      disable_odoo_crons "$db"
    fi
    show_status "$db"
  done < <(odoo_databases)

  if [[ -f "$ODOO_CONF" ]]; then
    if grep -qE "^[[:space:]]*apps_server[[:space:]]*=" "$ODOO_CONF"; then
      sed -i -E "s|^[[:space:]]*apps_server[[:space:]]*=.*|apps_server = ${SINK}|" "$ODOO_CONF"
    else
      printf '\napps_server = %s\n' "$SINK" >>"$ODOO_CONF"
    fi
    echo
    echo "odoo.conf apps_server -> $SINK (berlaku setelah restart Odoo; tidak di-restart sekarang)"
  fi
  echo
  echo "Selesai. iSeller tidak diubah. Odoo tidak perlu restart untuk endpoint IAP."
}

status_all() {
  need_root
  local db
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    has_table "$db" ir_config_parameter || continue
    show_status "$db"
  done < <(odoo_databases)
  echo
  echo "-- odoo.conf --"
  grep -E "^[[:space:]]*(publisher_warranty_url|apps_server)[[:space:]]*=" "$ODOO_CONF" || true
}

case "${1:-}" in
  apply) apply_all ;;
  status) status_all ;;
  *)
    echo "Usage: $0 apply|status" >&2
    exit 1
    ;;
esac
