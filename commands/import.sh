#!/usr/bin/env bash
# Restore: bundle odoo-toolkit (.tar.zst/.tar.gz) atau backup .zip Odoo (Database Manager / odoo.com / Odoo.sh)
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_ENV_DB="${DB:-}"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
# shellcheck source=../lib/restore.sh
source "${TOOLKIT_ROOT}/lib/restore.sh"
load_config

usage() {
  cat <<'EOF'
Usage: odoo-toolkit restore BACKUP [--db NAMA] [--neutralize]

BACKUP:
  odoo-toolkit-DB-TS.tar.zst / .tar.gz   bundle hasil `odoo-toolkit export`
  backup.zip                             backup Odoo (Database Manager, odoo.com, Odoo.sh)
                                         berisi dump.sql + filestore/ (+ manifest.json)

Opsi:
  --db NAMA       nama database tujuan (wajib untuk .zip tanpa manifest bila non-interaktif)
  --neutralize    netralkan DB (matikan email keluar, cron, integrasi) — untuk server uji
Env: NEW_BASE_URL, NEUTRALIZE=1, APPLY_HARDENING=0, EGRESS_MODE
EOF
}

BUNDLE=""
DB_ARG=""
NEUTRALIZE="${NEUTRALIZE:-0}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB_ARG="${2:-}"; shift 2 ;;
    --db=*) DB_ARG="${1#--db=}"; shift ;;
    --neutralize) NEUTRALIZE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) [[ -z "$BUNDLE" ]] && BUNDLE="$1"; shift ;;
  esac
done

[[ -n "$BUNDLE" ]] || { usage; exit 1; }
need_root
[[ -f "$BUNDLE" ]] || die "File backup tidak ditemukan: $BUNDLE"
BUNDLE="$(readlink -f "$BUNDLE")"

case "$BUNDLE" in
  *.tar.zst|*.tar.gz|*.tgz) SRC_KIND=bundle ;;
  *.zip) SRC_KIND=zip ;;
  *) die "Format tidak didukung: $(basename "$BUNDLE") (didukung: .tar.zst, .tar.gz, .zip backup Odoo)" ;;
esac

command -v psql >/dev/null || die "PostgreSQL belum terpasang. Jalankan: odoo-toolkit setup"
command -v odoo >/dev/null || die "Odoo belum terpasang. Jalankan: ODOO_DEB=/path/odoo.deb odoo-toolkit setup"

TS="$(date +%Y%m%d-%H%M%S)"
RESTORE_LOG_DIR="/var/log/odoo-toolkit"
mkdir -p "$RESTORE_LOG_DIR"
WORKDIR="$(mktemp -d "${TMPDIR:-/var/tmp}/odoo-toolkit.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

STAGING=""
DUMP=""            # custom-format dump (pg_restore)
ZIP_SQL=""         # member SQL di dalam zip (psql stream)
CUSTOM_ADDONS_JSON="[]"
MANIFEST_PKG=""
MANIFEST_DATA_DIR=""
MANIFEST_INSTALL_DIR=""
DB=""
DB_NEED=0          # perkiraan ukuran database (byte)
FS_FILES=-1

if [[ "$SRC_KIND" == "bundle" ]]; then
  ensure_space "$WORKDIR" "$(( $(stat -c %s "$BUNDLE") * 3 ))" "ekstrak bundle"
  log "Ekstrak bundle..."
  case "$BUNDLE" in
    *.tar.zst) zstd -dc "$BUNDLE" | tar -xf - -C "$WORKDIR" ;;
    *) tar -xzf "$BUNDLE" -C "$WORKDIR" ;;
  esac
  ROOT="$(find "$WORKDIR" -maxdepth 1 -type d \( -name 'odoo-toolkit-*' -o -name 'odoo-migrate-*' \) | head -1)"
  [[ -n "$ROOT" ]] || die "Isi bundle tidak valid (bukan hasil odoo-toolkit export). Backup .zip Odoo? Gunakan file .zip-nya langsung."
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
  [[ -n "$DB_ARG" ]] && DB="$DB_ARG"
  DUMP="${STAGING}/database.dump"
  [[ -f "$DUMP" ]] || die "database.dump tidak ada"
  DB_NEED=$(( $(stat -c %s "$DUMP") * 4 ))
  log "Bundle: DB=${DB} | Odoo=${MANIFEST_PKG} | format=${BUNDLE_FORMAT}"
else
  INFO="$(odoo_zip info "$BUNDLE")" || die "Gagal membaca zip: $BUNDLE"
  eval "$(python3 -I - "$INFO" <<'PY'
import json, shlex, sys
m = json.loads(sys.argv[1])
for k in ("dump_member", "dump_kind", "dump_size", "filestore_files", "filestore_size",
          "db_name", "odoo_version", "pg_version", "dumped_from"):
    print(f"Z_{k.upper()}={shlex.quote(str(m.get(k, '')))}")
print(f"Z_MANIFEST={1 if m.get('manifest') else 0}")
PY
)"
  [[ -n "$Z_DUMP_MEMBER" ]] || die "Zip tidak berisi dump.sql — bukan backup Odoo yang valid"
  FS_FILES="$Z_FILESTORE_FILES"
  MANIFEST_PKG="${Z_ODOO_VERSION}"

  echo
  log "=== Backup Odoo (.zip) ==="
  echo "  File      : $(basename "$BUNDLE") ($(human_bytes "$(stat -c %s "$BUNDLE")"))"
  echo "  Dump      : ${Z_DUMP_MEMBER} $(human_bytes "$Z_DUMP_SIZE")${Z_DUMPED_FROM:+ (PostgreSQL ${Z_DUMPED_FROM})}"
  echo "  Filestore : ${Z_FILESTORE_FILES} file ($(human_bytes "$Z_FILESTORE_SIZE"))"
  echo "  Manifest  : $([[ "$Z_MANIFEST" == 1 ]] && echo "ada — DB ${Z_DB_NAME:-?}, Odoo ${Z_ODOO_VERSION:-?}" || echo 'tidak ada')"
  echo
  if [[ "$Z_FILESTORE_FILES" == "0" ]]; then
    warn_box "Filestore di backup KOSONG" \
      "Database tetap bisa di-restore, tetapi lampiran (gambar, PDF, logo)" \
      "tidak akan ada. Backup odoo.com/Odoo.sh 'tanpa filestore' memang begini." \
      "Jika butuh lampiran, unduh ulang backup DENGAN filestore."
  fi

  # Nama database: --db > env DB > manifest > konfigurasi > tanya > nama file
  DB="${DB_ARG:-${_ENV_DB:-${Z_DB_NAME:-}}}"
  if [[ -z "$DB" ]]; then
    SUGGEST="$(conf_get_db 2>/dev/null || suggest_db_name "$BUNDLE")"
    if [[ -t 0 && "$ASSUME_YES" != "1" ]]; then
      read -r -p "Nama database tujuan [${SUGGEST}]: " DB
      DB="${DB:-$SUGGEST}"
    else
      DB="$SUGGEST"
      log "Nama database tidak diberikan — pakai '${DB}' (ubah dengan --db NAMA)"
    fi
  fi

  if [[ "$Z_DUMP_KIND" == "sql" ]]; then
    ZIP_SQL="$Z_DUMP_MEMBER"
    DB_NEED=$(( Z_DUMP_SIZE + Z_FILESTORE_SIZE ))
  else
    DB_NEED=$(( Z_DUMP_SIZE * 5 + Z_FILESTORE_SIZE ))
  fi

  if [[ -n "$Z_DUMPED_FROM" ]]; then
    LOCAL_PG="$(pg_server_version)"
    if [[ -n "$LOCAL_PG" && "${Z_DUMPED_FROM%%.*}" -gt "${LOCAL_PG%%.*}" ]]; then
      warn "Dump dari PostgreSQL ${Z_DUMPED_FROM} lebih baru dari server ini (${LOCAL_PG}) — restore bisa gagal"
    fi
  fi
fi

validate_db_name "$DB"
INSTALL_DIR="${INSTALL_DIR:-${MANIFEST_INSTALL_DIR:-/opt/odoo-toolkit}}"
DATA_DIR="${DATA_DIR:-$MANIFEST_DATA_DIR}"
DATA_DIR="${DATA_DIR:-$(conf_data_dir)}"
LAN_CIDR="$(resolve_lan_cidr)"
ERRLOG="${RESTORE_LOG_DIR}/restore-${DB}-${TS}.err"

# Versi Odoo
if [[ -n "$MANIFEST_PKG" && "$MANIFEST_PKG" != "?" ]]; then
  check_odoo_version_compat "$MANIFEST_PKG"
else
  log "Versi Odoo sumber tidak tercatat di backup — terpasang: $(odoo_pkg_version). Pastikan versi major sama."
fi

# Ruang disk untuk database (+ filestore)
ensure_space "$(pg_data_dir)" "$(( DB_NEED + 1073741824 ))" "database '${DB}'"

# Pasang toolkit dari bundle (bootstrap tanpa git clone)
if [[ -n "$STAGING" && -d "${STAGING}/toolkit" ]]; then
  install_toolkit_to "${INSTALL_DIR}"
  rsync -a "${STAGING}/toolkit/" "${INSTALL_DIR}/"
  TOOLKIT_ROOT="${INSTALL_DIR}"
  load_config
fi

ensure_odoo_user
ensure_odoo_python_deps
ensure_pg_role "$ODOO_USER"

if db_exists "$DB"; then
  confirm "Database '${DB}' sudah ada ($(human_bytes "$(db_size "$DB")")) dan akan DITIMPA. Lanjutkan?"
fi
odoo_service stop 2>/dev/null || true

log "Restore database ${DB}..."
psql_as_postgres -qc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='${DB}' AND pid<>pg_backend_pid()" >/dev/null 2>&1 || true
su -s /bin/bash postgres -c "dropdb --if-exists '${DB}'" 2>/dev/null || true
su -s /bin/bash postgres -c "createdb -O '${ODOO_USER}' -T template0 -E UTF8 '${DB}'"

if [[ -n "$ZIP_SQL" ]]; then
  odoo_zip extensions "$BUNDLE" | precreate_extensions "$DB"
  log "Mengalirkan ${ZIP_SQL} langsung dari zip (tanpa ekstrak ke disk)..."
  set +e
  odoo_zip stream "$BUNDLE" "$ZIP_SQL" | \
    psql_as_odoo -q -d "$DB" -v ON_ERROR_STOP=0 >/dev/null 2>"$ERRLOG"
  rc=("${PIPESTATUS[@]}")
  set -e
  [[ "${rc[0]}" == "0" ]] || die "Gagal membaca dump dari zip (kode ${rc[0]})"
  [[ "${rc[1]}" == "0" ]] || warn "psql keluar dengan kode ${rc[1]}"
else
  if [[ "$SRC_KIND" == "zip" ]]; then
    log "Ekstrak ${Z_DUMP_MEMBER} dari zip..."
    ensure_space "$WORKDIR" "$Z_DUMP_SIZE" "ekstrak dump"
    (cd "$WORKDIR" && python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract(sys.argv[2], sys.argv[3])' \
      "$BUNDLE" "$Z_DUMP_MEMBER" "$WORKDIR")
    DUMP="${WORKDIR}/${Z_DUMP_MEMBER}"
  fi
  chmod 644 "$DUMP"
  chmod 755 "$WORKDIR" "$(dirname "$DUMP")"
  su -s /bin/bash postgres -c "pg_restore -d '${DB}' --no-owner --role='${ODOO_USER}' '${DUMP}'" 2>"$ERRLOG" || true
fi
summarize_restore_errors "$ERRLOG"

log "ANALYZE statistik tabel (mempercepat query pertama)..."
su -s /bin/bash postgres -c "vacuumdb -p $(db_port) -Z -j $(nproc) -d '${DB}'" >/dev/null 2>&1 || \
  warn "vacuumdb gagal — lanjut"

# Filestore
FS_DEST="${DATA_DIR}/filestore/${DB}"
mkdir -p "${DATA_DIR}/filestore"
if [[ "$SRC_KIND" == "bundle" ]]; then
  FS_ARCHIVE=""
  for f in "${STAGING}/filestore.tar.zst" "${STAGING}/filestore.tar.gz"; do
    [[ -f "$f" ]] && FS_ARCHIVE="$f" && break
  done
  if [[ -n "$FS_ARCHIVE" ]]; then
    log "Restore filestore..."
    rm -rf "$FS_DEST"
    TMPFS="$(mktemp -d)"
    extract_archive_to "$FS_ARCHIVE" "$TMPFS"
    FS_SRC="$(find "$TMPFS" -mindepth 1 -maxdepth 1 -type d | head -1)"
    [[ -n "$FS_SRC" ]] && mv "$FS_SRC" "$FS_DEST"
    rm -rf "$TMPFS"
  fi
elif (( FS_FILES > 0 )); then
  log "Restore filestore (${FS_FILES} file)..."
  rm -rf "$FS_DEST"
  odoo_zip extract-filestore "$BUNDLE" "$FS_DEST" >/dev/null
fi
mkdir -p "$FS_DEST"

# Custom addons (hanya bundle)
ADDONS_DEST="${INSTALL_DIR}/custom-addons"
ADDONS_PATHS=("$(core_addons_path)")
ADD_ARCHIVE=""
if [[ -n "$STAGING" ]]; then
  for f in "${STAGING}/custom-addons.tar.zst" "${STAGING}/custom-addons.tar.gz"; do
    [[ -f "$f" ]] && ADD_ARCHIVE="$f" && break
  done
fi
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

# Konfigurasi Odoo
mkdir -p /etc/odoo
if [[ -n "$STAGING" && -f "${STAGING}/config/odoo.conf" ]]; then
  cp -a "${STAGING}/config/odoo.conf" "$ODOO_CONF"
  [[ -f "${STAGING}/config/toolkit.conf" ]] && cp -a "${STAGING}/config/toolkit.conf" "${TOOLKIT_CONF}"
  [[ -f "${STAGING}/config/migrate.conf" ]] && cp -a "${STAGING}/config/migrate.conf" /etc/odoo/migrate.conf
  [[ -f "${STAGING}/config/egress-whitelist.conf" ]] && \
    cp -a "${STAGING}/config/egress-whitelist.conf" "${WHITELIST_FILE}"
  ADDONS_CSV="$(IFS=,; echo "${ADDONS_PATHS[*]}")"
elif [[ -f "$ODOO_CONF" ]]; then
  cp -a "$ODOO_CONF" "${ODOO_CONF}.bak-${TS}"
  log "Pakai ${ODOO_CONF} yang ada (backup: ${ODOO_CONF}.bak-${TS})"
  ADDONS_CSV="$(conf_get addons_path || true)"
  [[ -n "$ADDONS_CSV" ]] || ADDONS_CSV="$(IFS=,; echo "${ADDONS_PATHS[*]}")"
else
  die "${ODOO_CONF} tidak ada. Jalankan dulu: ODOO_DEB=/path/odoo.deb odoo-toolkit setup"
fi

conf_set dbfilter "^${DB}\$"
conf_set list_db False
conf_set data_dir "$DATA_DIR"
conf_set addons_path "$ADDONS_CSV"
chown "${ODOO_USER}:${ODOO_USER}" "$ODOO_CONF"
chmod 640 "$ODOO_CONF"
[[ -f "$TOOLKIT_CONF" ]] && sed -i -E "s/^DB=.*/DB=${DB}/" "$TOOLKIT_CONF"

# URL dasar
OLD_URL="$(sql_scalar "$DB" "SELECT value FROM ir_config_parameter WHERE key='web.base.url'")"
if [[ -z "${NEW_BASE_URL:-}" && "$OLD_URL" =~ \.odoo\.com|\.odoo\.sh|\.dev\.odoo\.com ]]; then
  NEW_BASE_URL="http://$(host_ip):8069"
  log "web.base.url sumber (${OLD_URL}) milik odoo.com — diganti ke ${NEW_BASE_URL}"
fi
[[ -n "${NEW_BASE_URL:-}" ]] && psql_as_postgres -d "$DB" -qc \
  "UPDATE ir_config_parameter SET value='${NEW_BASE_URL}' WHERE key='web.base.url';"

psql_as_postgres -d "$DB" -qc \
  "DELETE FROM ir_attachment WHERE url LIKE '/web/assets/%' OR name LIKE 'web.assets_%';" 2>/dev/null || true

mkdir -p /var/log/odoo
chown -R "${ODOO_USER}:${ODOO_USER}" /var/log/odoo "$DATA_DIR" 2>/dev/null || true
[[ -d "$ADDONS_DEST" ]] && chown -R "${ODOO_USER}:${ODOO_USER}" "$ADDONS_DEST"

if [[ "$NEUTRALIZE" == "1" ]]; then
  log "Netralkan database (email keluar, cron, integrasi dimatikan)..."
  (cd / && runuser -u "${ODOO_USER}" -- odoo neutralize -c "$ODOO_CONF" -d "$DB" >/dev/null 2>&1) && \
    log "Database dinetralkan" || warn "odoo neutralize gagal — cek manual"
fi

if [[ "$APPLY_HARDENING" == "1" ]]; then
  EGRESS_LAN_CIDR="$LAN_CIDR" DB="$DB" "${TOOLKIT_ROOT}/commands/harden.sh" "$DB"
fi

systemctl enable "${ODOO_SERVICE}" 2>/dev/null || true
odoo_service restart || true
if http_wait "http://127.0.0.1:8069/web/login?db=${DB}" 60; then
  log "Odoo HTTP OK"
else
  odoo_service_diagnose || warn "Odoo belum merespons HTTP dalam 2 menit — cek: journalctl -u ${ODOO_SERVICE}"
fi

post_restore_report "$DB" "$(conf_get addons_path || true)" "$FS_DEST" "$OLD_URL"

if [[ "$NEUTRALIZE" != "1" && "$SRC_KIND" == "zip" ]]; then
  warn_box "Database masih AKTIF seperti produksi (email keluar & cron jalan)" \
    "Jika ini server uji / salinan, netralkan agar tidak mengirim email ke pelanggan:" \
    "  sudo runuser -u ${ODOO_USER} -- odoo neutralize -c ${ODOO_CONF} -d ${DB}" \
    "  sudo systemctl restart ${ODOO_SERVICE}"
fi

echo
log "RESTORE SELESAI"
echo "  Login: http://$(host_ip):8069/web/login"
echo "  DB   : ${DB}"
echo "  Conf : ${ODOO_CONF}"
echo "  Log  : ${ERRLOG}"
