#!/usr/bin/env bash
# Buat database Odoo baru
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config
need_root

DB=""
MODULES="${INIT_MODULES:-base}"
ADMIN_PASS="${ADMIN_PASSWORD:-}"
NO_DEMO="${WITHOUT_DEMO:-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB="$2"; shift 2 ;;
    --modules) MODULES="$2"; shift 2 ;;
    --password) ADMIN_PASS="$2"; shift 2 ;;
    --demo) NO_DEMO=0; shift ;;
    *) DB="$1"; shift ;;
  esac
done

[[ -n "$DB" ]] || die "Usage: odoo-toolkit init-db --db NAMA [--modules base,sale] [--password PASS]"
validate_db_name "$DB"

if [[ -z "$ADMIN_PASS" ]]; then
  ADMIN_PASS="$(openssl rand -base64 12 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16)"
  GENERATED_PASS=1
else
  GENERATED_PASS=0
fi

command -v odoo >/dev/null || die "Odoo belum terpasang. Jalankan: odoo-toolkit setup ODOO_DEB=..."
ensure_odoo_user
[[ -f "$ODOO_CONF" ]] || die "Config tidak ada: ${ODOO_CONF}"

if db_exists "$DB"; then
  confirm "Database '${DB}' sudah ada dan akan DITIMPA. Lanjutkan?"
fi

log "Buat database: ${DB}"
odoo_service stop 2>/dev/null || true
su -s /bin/bash postgres -c "dropdb --if-exists '${DB}'" 2>/dev/null || true
su -s /bin/bash postgres -c "createdb -O '${ODOO_USER}' -T template0 -E UTF8 '${DB}'"

conf_set dbfilter "^${DB}$"
conf_set list_db "False"
conf_set data_dir "$(conf_data_dir)"
chown "${ODOO_USER}:${ODOO_USER}" "$ODOO_CONF"

DEMO_FLAG="--without-demo=all"
[[ "$NO_DEMO" == "0" ]] && DEMO_FLAG=""

log "Init modul: ${MODULES} (bisa beberapa menit)..."
sudo -u "${ODOO_USER}" odoo -c "$ODOO_CONF" -d "$DB" -i "$MODULES" $DEMO_FLAG --stop-after-init

# Set password admin via ORM (bukan SQL mentah)
sudo -u "${ODOO_USER}" odoo shell -c "$ODOO_CONF" -d "$DB" --no-http <<PY 2>/dev/null || true
admin = env['res.users'].search([('login', '=', 'admin')], limit=1)
if admin:
    admin.password = '${ADMIN_PASS}'
    env.cr.commit()
    print('Password admin di-set')
PY

odoo_service start
IP="$(hostname -I | awk '{print $1}')"
log "Database ${DB} siap"
echo "  Login: http://${IP}:8069/web/login?db=${DB}"
if [[ "$GENERATED_PASS" == "1" ]]; then
  echo "  User : admin / ${ADMIN_PASS}"
  echo "  (simpan password ini — tidak ditampilkan lagi)"
else
  echo "  User : admin / (password yang Anda set)"
fi
