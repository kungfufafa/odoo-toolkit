#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

BUNDLE="${1:-}"
[[ -n "$BUNDLE" ]] || die "Usage: odoo-toolkit restore /path/to/odoo-toolkit-DB-TS.tar.zst"
need_root
[[ -f "$BUNDLE" ]] || die "Bundle tidak ditemukan: $BUNDLE"

WORKDIR="$(mktemp -d /tmp/odoo-toolkit.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

log "Ekstrak bundle..."
case "$BUNDLE" in
  *.tar.zst) zstd -dc "$BUNDLE" | tar -xf - -C "$WORKDIR" ;;
  *.tar.gz|*.tgz) tar -xzf "$BUNDLE" -C "$WORKDIR" ;;
  *) die "Format tidak didukung" ;;
esac

ROOT="$(find "$WORKDIR" -maxdepth 1 -type d \( -name 'odoo-toolkit-*' -o -name 'odoo-migrate-*' \) | head -1)"
[[ -n "$ROOT" ]] || die "Isi bundle tidak valid"
STAGING="${ROOT}/staging"
[[ -d "$STAGING" ]] || STAGING="$ROOT"
MANIFEST="${STAGING}/manifest.json"
[[ -f "$MANIFEST" ]] || die "manifest.json tidak ada"

eval "$(python3 - "$MANIFEST" <<'PY'
import json, shlex, sys
m = json.load(open(sys.argv[1]))
print(f"DB={shlex.quote(m.get('database',''))}")
print(f"BUNDLE_FORMAT={shlex.quote(m.get('format','odoo-toolkit-v1'))}")
print(f"MANIFEST_PKG={shlex.quote(m.get('odoo_package_version','?'))}")
print(f"MANIFEST_DATA_DIR={shlex.quote(m.get('data_dir',''))}")
print(f"MANIFEST_INSTALL_DIR={shlex.quote(m.get('install_dir','/opt/odoo-toolkit'))}")
print(f"CUSTOM_ADDONS_JSON={shlex.quote(json.dumps(m.get('custom_addons',[])))}")
PY
)"

INSTALL_DIR="${INSTALL_DIR:-$MANIFEST_INSTALL_DIR}"
DATA_DIR="${DATA_DIR:-$MANIFEST_DATA_DIR}"
DATA_DIR="${DATA_DIR:-$(conf_data_dir)}"
LAN_CIDR="$(resolve_lan_cidr)"

log "DB=${DB} | Odoo=${MANIFEST_PKG} | format=${BUNDLE_FORMAT}"
validate_db_name "$DB"

# Pasang toolkit dari bundle (bootstrap tanpa git clone)
if [[ -d "${STAGING}/toolkit" ]]; then
  install_toolkit_to "${INSTALL_DIR}"
  rsync -a "${STAGING}/toolkit/" "${INSTALL_DIR}/"
  TOOLKIT_ROOT="${INSTALL_DIR}"
  source "${TOOLKIT_ROOT}/lib/common.sh"
  load_config
elif [[ -d "${STAGING}/toolkit/migrate" ]]; then
  mkdir -p "${INSTALL_DIR}"
  rsync -a "${STAGING}/toolkit/migrate/" "${INSTALL_DIR}/migrate/" 2>/dev/null || true
  rsync -a "${STAGING}/toolkit/scripts/" "${INSTALL_DIR}/scripts/" 2>/dev/null || true
  rsync -a "${STAGING}/scripts/" "${INSTALL_DIR}/scripts/" 2>/dev/null || true
  TOOLKIT_ROOT="${INSTALL_DIR}"
fi

command -v psql >/dev/null || die "PostgreSQL belum terpasang. Jalankan: odoo-toolkit setup"
command -v odoo >/dev/null || die "Odoo belum terpasang (versi sumber: ${MANIFEST_PKG}). Jalankan: odoo-toolkit install-odoo"
check_odoo_version_compat "$MANIFEST_PKG"
ensure_odoo_user
odoo_service stop 2>/dev/null || true

DUMP="${STAGING}/database.dump"
[[ -f "$DUMP" ]] || die "database.dump tidak ada"

if db_exists "$DB"; then
  confirm "Database '${DB}' sudah ada dan akan DITIMPA. Lanjutkan?"
fi

log "Restore database ${DB}..."
su -s /bin/bash postgres -c "dropdb --if-exists '${DB}'" 2>/dev/null || true
su -s /bin/bash postgres -c "createdb -O '${ODOO_USER}' -T template0 -E UTF8 '${DB}'"
su -s /bin/bash postgres -c "pg_restore -d '${DB}' --no-owner --role='${ODOO_USER}' '${DUMP}'" || \
  log "pg_restore: beberapa warning normal"

FS_ARCHIVE=""
for f in "${STAGING}/filestore.tar.zst" "${STAGING}/filestore.tar.gz"; do
  [[ -f "$f" ]] && FS_ARCHIVE="$f" && break
done
mkdir -p "${DATA_DIR}/filestore"
if [[ -n "$FS_ARCHIVE" ]]; then
  log "Restore filestore..."
  rm -rf "${DATA_DIR}/filestore/${DB}"
  TMPFS="$(mktemp -d)"
  extract_archive_to "$FS_ARCHIVE" "$TMPFS"
  FS_SRC="$(find "$TMPFS" -mindepth 1 -maxdepth 1 -type d | head -1)"
  [[ -n "$FS_SRC" ]] && mv "$FS_SRC" "${DATA_DIR}/filestore/${DB}"
  rm -rf "$TMPFS"
fi

ADDONS_DEST="${INSTALL_DIR}/custom-addons"
ADDONS_PATHS=("$(core_addons_path)")
ADD_ARCHIVE=""
for f in "${STAGING}/custom-addons.tar.zst" "${STAGING}/custom-addons.tar.gz"; do
  [[ -f "$f" ]] && ADD_ARCHIVE="$f" && break
done
if [[ -n "$ADD_ARCHIVE" ]]; then
  rm -rf "$ADDONS_DEST"
  mkdir -p "$ADDONS_DEST"
  extract_archive_to "$ADD_ARCHIVE" "$ADDONS_DEST"
  while IFS= read -r p; do
    [[ -n "$p" && -d "$p" ]] && ADDONS_PATHS+=("$p")
  done < <(python3 - "$ADDONS_DEST" "$CUSTOM_ADDONS_JSON" <<'PY'
import json, os, sys
dest, meta_json = sys.argv[1], sys.argv[2]
meta = json.loads(meta_json) if meta_json else []
if meta:
    for name in sorted(os.listdir(dest)):
        path = os.path.join(dest, name)
        if os.path.isdir(path):
            print(path)
else:
    for root, _, files in os.walk(dest):
        if "__manifest__.py" in files:
            print(root)
            break
    else:
        for name in sorted(os.listdir(dest)):
            path = os.path.join(dest, name)
            if os.path.isdir(path):
                print(path)
PY
)
fi
ADDONS_CSV="$(IFS=,; echo "${ADDONS_PATHS[*]}")"

mkdir -p /etc/odoo
[[ -f "${STAGING}/config/odoo.conf" ]] && cp -a "${STAGING}/config/odoo.conf" "$ODOO_CONF" || \
  die "config/odoo.conf tidak ada"
[[ -f "${STAGING}/config/toolkit.conf" ]] && cp -a "${STAGING}/config/toolkit.conf" "${TOOLKIT_CONF}"
[[ -f "${STAGING}/config/migrate.conf" ]] && cp -a "${STAGING}/config/migrate.conf" /etc/odoo/migrate.conf
[[ -f "${STAGING}/config/egress-whitelist.conf" ]] && \
  cp -a "${STAGING}/config/egress-whitelist.conf" "${WHITELIST_FILE}"

python3 - "$ODOO_CONF" "$DB" "$DATA_DIR" "$ADDONS_CSV" <<'PY'
import re, sys
from pathlib import Path
path, db, data_dir, addons = sys.argv[1:5]
text = Path(path).read_text()
def set_key(key, val):
    global text
    pat = rf'^[ \t]*{re.escape(key)}[ \t]*=.*$'
    line = f'{key} = {val}'
    if re.search(pat, text, flags=re.M):
        text = re.sub(pat, line, text, count=1, flags=re.M)
    else:
        text += f'\n{line}\n'
set_key('dbfilter', f'^{db}$')
set_key('list_db', 'False')
set_key('data_dir', data_dir)
set_key('addons_path', addons)
Path(path).write_text(text)
PY

chown "${ODOO_USER}:${ODOO_USER}" "$ODOO_CONF"
chmod 640 "$ODOO_CONF"

[[ -n "${NEW_BASE_URL:-}" ]] && psql_as_postgres -d "$DB" -c \
  "UPDATE ir_config_parameter SET value='${NEW_BASE_URL}' WHERE key='web.base.url';"

psql_as_postgres -d "$DB" -c \
  "DELETE FROM ir_attachment WHERE url LIKE '/web/assets/%' OR name LIKE 'web.assets_%';" 2>/dev/null || true

mkdir -p /var/log/odoo
chown -R "${ODOO_USER}:${ODOO_USER}" /var/log/odoo "$DATA_DIR" "$ADDONS_DEST" 2>/dev/null || true

if [[ "$APPLY_HARDENING" == "1" ]]; then
  EGRESS_LAN_CIDR="$LAN_CIDR" DB="$DB" "${TOOLKIT_ROOT}/commands/harden.sh" "$DB"
fi

systemctl enable "${ODOO_SERVICE}" 2>/dev/null || true
odoo_service restart
if http_wait "http://127.0.0.1:8069/web/login?db=${DB}" 60; then
  log "Odoo HTTP OK"
else
  log "WARNING: Odoo belum merespons HTTP dalam 2 menit — cek: journalctl -u ${ODOO_SERVICE}"
fi

IP="$(hostname -I | awk '{print $1}')"
log "RESTORE SELESAI"
echo "  Login: http://${IP}:8069/web/login?db=${DB}"
echo "  Conf : ${ODOO_CONF}"
