#!/usr/bin/env bash
# Pindai jalur internet keluar Odoo (modul terpasang, cron, mail, iSeller, IAP).
# Jalankan sebagai root: /opt/odoo-cs/scripts/scan-odoo-outbound.sh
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

scan_db() {
  local db="$1"
  echo
  echo "========== DATABASE: ${db} =========="

  if ! has_table "$db" ir_module_module; then
    echo "(bukan database Odoo)"
    return
  fi

  echo
  echo "-- Modul terpasang yang biasa mengirim ke internet --"
  psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT name, state
  FROM ir_module_module
 WHERE state IN ('installed', 'to upgrade', 'to remove')
   AND name IN (
        'iap', 'sms', 'mail_mobile', 'partner_autocomplete',
        'web_unsplash', 'snailmail', 'snailmail_account',
        'currency_rate_live', 'account_online_synchronization',
        'website', 'web_editor', 'auth_oauth', 'google_calendar',
        'google_gmail', 'google_account', 'google_spreadsheet',
        'social', 'social_media', 'crm_iap_mine', 'website_crm_iap_reveal',
        'l10n_id_efaktur', 'l10n_id', 'payment', 'account_payment',
        'fal_iseller', 'digest', 'web_enterprise', 'mail'
   )
 ORDER BY name;
SQL

  echo
  echo "-- Cron aktif yang berpotensi keluar --"
  if has_table "$db" ir_cron; then
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT c.id,
       COALESCE(c.cron_name::text, s.name::text) AS name,
       c.active,
       c.interval_number,
       c.interval_type
  FROM ir_cron c
  JOIN ir_act_server s ON s.id = c.ir_actions_server_id
 WHERE c.active
   AND (
        COALESCE(c.cron_name::text, s.name::text) ILIKE '%publisher%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%iseller%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%fetchmail%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%mail%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%sms%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%currency%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%iap%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%google%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%unsplash%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%oauth%'
     OR COALESCE(c.cron_name::text, s.name::text) ILIKE '%digest%'
     OR COALESCE(s.code, '') ILIKE '%iseller%'
     OR COALESCE(s.code, '') ILIKE '%update_notification%'
     OR COALESCE(s.code, '') ILIKE '%fetch_mail%'
   )
 ORDER BY 2;
SQL
  fi

  if has_table "$db" ir_mail_server; then
    echo
    echo "-- SMTP keluar (ir.mail_server) --"
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT id, name, smtp_host, smtp_port, active
  FROM ir_mail_server
 ORDER BY sequence, id;
SQL
  fi

  if has_table "$db" fetchmail_server; then
    echo
    echo "-- IMAP/POP masuk (fetchmail.server, koneksi keluar ke mail host) --"
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT id, name, server, port, state, active
  FROM fetchmail_server
 ORDER BY id;
SQL
  fi

  if has_table "$db" iap_account; then
    echo
    echo "-- Akun IAP --"
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT id, service_name
  FROM iap_account
 ORDER BY service_name;
SQL
  fi

  if has_table "$db" instances_iseller; then
    echo
    echo "-- iSeller instance --"
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT id, shop_name, active
  FROM instances_iseller
 ORDER BY id;
SQL
  fi

  if has_table "$db" payment_provider; then
    echo
    echo "-- Payment provider (state != disabled) --"
    psql_as_postgres -d "$db" -P pager=off <<'SQL'
SELECT id, code, name, state
  FROM payment_provider
 WHERE state IS DISTINCT FROM 'disabled'
 ORDER BY code;
SQL
  fi
}

need_root
echo "Scan outbound Odoo"
echo "config: $ODOO_CONF"
echo "postgres: $(db_port || echo unix-socket)"
while IFS= read -r db; do
  [[ -z "$db" ]] && continue
  scan_db "$db"
done < <(odoo_databases)
echo
echo "Selesai."
