#!/usr/bin/env bash
# Matikan phone-home Odoo ke services.openerp.com/publisher-warranty/
# Jalankan sebagai root:  ./disable-publisher-warranty.sh apply|revert|status
set -euo pipefail

UPDATE_PY="/usr/lib/python3/dist-packages/odoo/addons/mail/models/update.py"
BACKUP_PY="${UPDATE_PY}.pre-offline.bak"
MARKER="OFFLINE_PUBLISHER_WARRANTY"
ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
PG_PORT="${PG_PORT:-5432}"
DISABLED_URL="http://127.0.0.1/publisher-warranty-disabled"

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Jalankan sebagai root (sudo su dulu), contoh: $0 apply" >&2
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

set_conf_key() {
  local key="$1" value="$2"
  if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$ODOO_CONF"; then
    sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|" "$ODOO_CONF"
  else
    printf '\n%s = %s\n' "$key" "$value" >>"$ODOO_CONF"
  fi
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

db_has_odoo_cron() {
  local db="$1"
  local rel
  rel="$(psql_as_postgres -d "$db" -Atqc "SELECT to_regclass('public.ir_model_data')")"
  [[ "$rel" == *ir_model_data* ]]
}

set_publisher_cron() {
  local enabled="$1" db port
  port="$(db_port)"
  echo "Cron Publisher Warranty -> active=${enabled} (PostgreSQL ${port:-unix-socket})"
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    if ! db_has_odoo_cron "$db"; then
      echo "  - ${db}: dilewati (bukan database Odoo)"
      continue
    fi
    echo "  - database ${db}"
    psql_as_postgres -d "$db" -v ON_ERROR_STOP=1 -c "UPDATE ir_cron SET active = ${enabled} WHERE id IN (SELECT res_id FROM ir_model_data WHERE module = 'mail' AND name = 'ir_cron_module_update_notification')"
  done < <(odoo_databases)
}

write_offline_update_py() {
  cat >"$UPDATE_PY" <<'PY'
# -*- coding: utf-8 -*-
# Part of Odoo. See LICENSE file for full copyright and licensing details.
# OFFLINE_PUBLISHER_WARRANTY: do not contact services.openerp.com

import datetime
import logging

import requests
import werkzeug.urls

from ast import literal_eval

from odoo import api, release, SUPERUSER_ID
from odoo.exceptions import UserError
from odoo.models import AbstractModel
from odoo.tools.translate import _
from odoo.tools import config, misc, ustr

_logger = logging.getLogger(__name__)


class PublisherWarrantyContract(AbstractModel):
    _name = "publisher_warranty.contract"
    _description = 'Publisher Warranty Contract'

    @api.model
    def _get_message(self):
        Users = self.env['res.users']
        IrParamSudo = self.env['ir.config_parameter'].sudo()

        dbuuid = IrParamSudo.get_param('database.uuid')
        db_create_date = IrParamSudo.get_param('database.create_date')
        limit_date = datetime.datetime.now()
        limit_date = limit_date - datetime.timedelta(15)
        limit_date_str = limit_date.strftime(misc.DEFAULT_SERVER_DATETIME_FORMAT)
        nbr_users = Users.search_count([('active', '=', True)])
        nbr_active_users = Users.search_count([("login_date", ">=", limit_date_str), ('active', '=', True)])
        nbr_share_users = 0
        nbr_active_share_users = 0
        if "share" in Users._fields:
            nbr_share_users = Users.search_count([("share", "=", True), ('active', '=', True)])
            nbr_active_share_users = Users.search_count([("share", "=", True), ("login_date", ">=", limit_date_str), ('active', '=', True)])
        user = self.env.user
        domain = [('application', '=', True), ('state', 'in', ['installed', 'to upgrade', 'to remove'])]
        apps = self.env['ir.module.module'].sudo().search_read(domain, ['name'])

        enterprise_code = IrParamSudo.get_param('database.enterprise_code')

        web_base_url = IrParamSudo.get_param('web.base.url')
        msg = {
            "dbuuid": dbuuid,
            "nbr_users": nbr_users,
            "nbr_active_users": nbr_active_users,
            "nbr_share_users": nbr_share_users,
            "nbr_active_share_users": nbr_active_share_users,
            "dbname": self._cr.dbname,
            "db_create_date": db_create_date,
            "version": release.version,
            "language": user.lang,
            "web_base_url": web_base_url,
            "apps": [app['name'] for app in apps],
            "enterprise_code": enterprise_code,
        }
        if user.partner_id.company_id:
            company_id = user.partner_id.company_id
            msg.update(company_id.read(["name", "email", "phone"])[0])
        return msg

    @api.model
    def _get_sys_logs(self):
        """Offline: do not POST to publisher_warranty_url."""
        return {}

    def update_notification(self, cron_mode=True):
        """Offline: skip publisher warranty server, keep local contract data as-is."""
        return True
PY
  chmod 0644 "$UPDATE_PY"
  rm -f "$(dirname "$UPDATE_PY")"/__pycache__/update*.pyc \
        "$(dirname "$UPDATE_PY")"/__pycache__/update*.pyo
}

disable_crons() { set_publisher_cron false; }
enable_crons() { set_publisher_cron true; }

restart_odoo() {
  if systemctl list-unit-files odoo.service >/dev/null 2>&1; then
    echo "Restart odoo.service"
    systemctl restart odoo
    systemctl --no-pager --full status odoo | sed -n '1,12p'
  else
    echo "Peringatan: odoo.service tidak ditemukan; restart manual." >&2
  fi
}

apply_offline() {
  need_root
  [[ -f "$UPDATE_PY" ]] || { echo "Tidak ketemu $UPDATE_PY" >&2; exit 1; }
  [[ -f "$ODOO_CONF" ]] || { echo "Tidak ketemu $ODOO_CONF" >&2; exit 1; }

  if [[ ! -f "$BACKUP_PY" ]]; then
    cp -a "$UPDATE_PY" "$BACKUP_PY"
    echo "Backup: $BACKUP_PY"
  else
    echo "Backup sudah ada: $BACKUP_PY"
  fi

  write_offline_update_py
  echo "Patch offline: $UPDATE_PY"

  if ! grep -qE "^[[:space:]]*publisher_warranty_url[[:space:]]*=" "$ODOO_CONF"; then
    printf '\npublisher_warranty_url = %s\n' "$DISABLED_URL" >>"$ODOO_CONF"
  else
    set_conf_key publisher_warranty_url "$DISABLED_URL"
  fi
  echo "odoo.conf publisher_warranty_url -> $DISABLED_URL"

  disable_crons
  restart_odoo
  echo
  echo "Selesai. Odoo tidak lagi menghubungi services.openerp.com/publisher-warranty/"
  status_offline
}

revert_offline() {
  need_root
  [[ -f "$BACKUP_PY" ]] || { echo "Backup tidak ada: $BACKUP_PY" >&2; exit 1; }
  cp -a "$BACKUP_PY" "$UPDATE_PY"
  rm -f "$(dirname "$UPDATE_PY")"/__pycache__/update*.pyc \
        "$(dirname "$UPDATE_PY")"/__pycache__/update*.pyo
  echo "File asli dikembalikan: $UPDATE_PY"

  if grep -qE "^[[:space:]]*publisher_warranty_url[[:space:]]*=" "$ODOO_CONF"; then
    sed -i -E "/^[[:space:]]*publisher_warranty_url[[:space:]]*=/d" "$ODOO_CONF"
    echo "Baris publisher_warranty_url dihapus dari odoo.conf (kembali ke default Odoo)"
  fi

  enable_crons
  restart_odoo
  echo "Phone-home Publisher Warranty diaktifkan kembali."
  status_offline
}

status_offline() {
  echo "---- update.py ----"
  if [[ -f "$UPDATE_PY" ]] && grep -q "$MARKER" "$UPDATE_PY"; then
    echo "offline patch: AKTIF"
  else
    echo "offline patch: tidak aktif"
  fi
  if [[ -f "$BACKUP_PY" ]]; then
    echo "backup: $BACKUP_PY"
  else
    echo "backup: (belum ada)"
  fi
  echo "---- odoo.conf ----"
  if [[ -f "$ODOO_CONF" ]]; then
    grep -E "^[[:space:]]*publisher_warranty_url[[:space:]]*=" "$ODOO_CONF" || echo "publisher_warranty_url: (default paket)"
  fi
  echo "---- cron ----"
  local db
  if [[ "${EUID}" -eq 0 ]]; then
    while IFS= read -r db; do
      [[ -z "$db" ]] && continue
      if ! db_has_odoo_cron "$db"; then
        continue
      fi
      psql_as_postgres -d "$db" -Atqc "
        SELECT '${db}: ' || COALESCE(bool_or(active)::text, 'missing')
          FROM ir_cron
         WHERE id IN (
               SELECT res_id FROM ir_model_data
                WHERE module = 'mail'
                  AND name = 'ir_cron_module_update_notification'
         )
      " 2>/dev/null || echo "${db}: (tidak bisa dibaca)"
    done < <(odoo_databases)
  else
    echo "(status cron butuh root)"
  fi
}

case "${1:-}" in
  apply) apply_offline ;;
  revert) revert_offline ;;
  status) status_offline ;;
  *)
    echo "Usage: $0 apply|revert|status" >&2
    echo "  apply   matikan phone-home publisher-warranty (offline)" >&2
    echo "  revert  kembalikan perilaku asli Odoo" >&2
    echo "  status  cek apakah patch sudah aktif" >&2
    exit 1
    ;;
esac
