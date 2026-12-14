#!/usr/bin/env bash
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

OUTPUT_DIR="${1:-$OUTPUT_DIR}"
DB="${DB:-$(detect_primary_db || true)}"
[[ -n "$DB" ]] || die "Database tidak terdeteksi. Set DB=... atau odoo-toolkit init-config"
validate_db_name "$DB"
need_root

TS="$(date '+%Y%m%d-%H%M%S')"
BUNDLE_DIR="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}"
STAGING="${BUNDLE_DIR}/staging"
mkdir -p "$STAGING"

FILESTORE="$(detect_filestore "$DB" || true)"
mapfile -t ADDON_PATHS < <(detect_custom_addons || true)

# Estimasi ukuran & cek disk
EST_DB="$(db_size "$DB")"
EST_FS=0
[[ -n "$FILESTORE" ]] && EST_FS="$(dir_size_bytes "$FILESTORE")"
EST_TOTAL=$(( (EST_DB + EST_FS) / 2 + 100*1024*1024 ))  # kompresi ~50% + buffer
require_space "$OUTPUT_DIR" "$EST_TOTAL"

log "Export: ${DB} | filestore: ${FILESTORE:-tidak ada} | addons: ${#ADDON_PATHS[@]}"
log "Estimasi ukuran bundle: ~$((EST_TOTAL/1024/1024))MB"

if [[ "$STOP_ODOO" == "1" ]]; then
  odoo_service stop || true
  RESTART_AFTER=1
else
  RESTART_AFTER=0
fi
EXPORT_DONE=0
export_cleanup() {
  local rc=$?
  if [[ "$EXPORT_DONE" != "1" ]]; then
    rm -rf "$BUNDLE_DIR"
    if [[ "$RESTART_AFTER" == "1" && "${KEEP_STOPPED:-0}" != "1" ]]; then
      warn "Export gagal — menyalakan lagi Odoo"
      odoo_service start || true
    fi
  fi
  exit "$rc"
}
trap export_cleanup EXIT

pg_dump_as_postgres "$DB" "${STAGING}/database.dump"

if [[ -n "$FILESTORE" ]]; then
  log "Filestore $(du -sh "$FILESTORE" | awk '{print $1}')..."
  compress_path "$FILESTORE" "${STAGING}/filestore.tar.zst" >/dev/null
fi

ADDONS_META="[]"
if ((${#ADDON_PATHS[@]})); then
  mkdir -p "${STAGING}/custom-addons"
  PATHS_FILE="$(mktemp)"
  printf '%s\n' "${ADDON_PATHS[@]}" > "$PATHS_FILE"
  ADDONS_META="$(python3 - "$PATHS_FILE" "${STAGING}/custom-addons" <<'PY'
import json, re, shutil, sys
from pathlib import Path
paths = [l.strip() for l in Path(sys.argv[1]).read_text().splitlines() if l.strip()]
dest_root = Path(sys.argv[2])
entries = []
for p in paths:
    key = re.sub(r"[^a-zA-Z0-9._-]", "_", p.strip("/").replace("/", "_")) or "custom"
    src, dest = Path(p), dest_root / key
    if src.is_dir():
        shutil.copytree(src, dest, dirs_exist_ok=True)
        entries.append({"key": key, "source_path": p})
print(json.dumps(entries))
PY
)"
  rm -f "$PATHS_FILE"
  for ap in "${ADDON_PATHS[@]}"; do log "  addon: ${ap}"; done
  compress_path "${STAGING}/custom-addons" "${STAGING}/custom-addons.tar.zst" >/dev/null
  rm -rf "${STAGING}/custom-addons"
fi

mkdir -p "${STAGING}/config"
[[ -f "$ODOO_CONF" ]] && cp -a "$ODOO_CONF" "${STAGING}/config/odoo.conf"
[[ -f "${TOOLKIT_CONF}" ]] && cp -a "${TOOLKIT_CONF}" "${STAGING}/config/toolkit.conf"
[[ -f /etc/odoo/migrate.conf ]] && cp -a /etc/odoo/migrate.conf "${STAGING}/config/migrate.conf"
[[ -f "${WHITELIST_FILE}" ]] && cp -a "${WHITELIST_FILE}" "${STAGING}/config/egress-whitelist.conf"

log "Bundling toolkit..."
mkdir -p "${STAGING}/toolkit"
rsync -a --exclude='.git' --exclude='staging' "${TOOLKIT_ROOT}/" "${STAGING}/toolkit/"

PATCHES=(
  "/usr/lib/python3/dist-packages/odoo/addons/mail/models/update.py.pre-offline.bak"
  "/usr/lib/python3/dist-packages/odoo/addons/web_enterprise/static/src/webclient/home_menu/enterprise_subscription_service.js.pre-archive.bak"
)
mkdir -p "${STAGING}/patches"
for p in "${PATCHES[@]}"; do
  [[ -f "$p" ]] && cp -a "$p" "${STAGING}/patches/$(basename "$p")"
done

export BUNDLE_FORMAT EXPORT_DB="$DB" EXPORT_DATA_DIR="$(conf_data_dir)"
export EXPORT_INSTALL_DIR="$INSTALL_DIR" EXPORT_ODOO_CONF="$ODOO_CONF"
export EXPORT_HAS_FILESTORE="$([[ -n "$FILESTORE" ]] && echo 1 || echo 0)"
export EXPORT_DBFILTER="$(conf_get dbfilter || true)"
export EXPORT_TOOLKIT_VERSION="$(toolkit_version)"

python3 - "${STAGING}/manifest.json" "$ADDONS_META" <<'PY'
import json, datetime, os, socket, subprocess, sys
manifest_path, addons_json = sys.argv[1], sys.argv[2]
def pkg_version():
    try:
        return subprocess.check_output(["dpkg-query", "-W", "-f=${Version}", "odoo"], text=True).strip()
    except Exception:
        return "unknown"
manifest = {
    "format": os.environ["BUNDLE_FORMAT"],
    "toolkit_version": os.environ.get("EXPORT_TOOLKIT_VERSION", "1.0.0"),
    "created_at": datetime.datetime.utcnow().isoformat() + "Z",
    "hostname": socket.gethostname(),
    "database": os.environ["EXPORT_DB"],
    "odoo_package_version": pkg_version(),
    "filestore_included": os.environ.get("EXPORT_HAS_FILESTORE") == "1",
    "data_dir": os.environ["EXPORT_DATA_DIR"],
    "dbfilter": os.environ.get("EXPORT_DBFILTER", ""),
    "install_dir": os.environ["EXPORT_INSTALL_DIR"],
    "odoo_conf": os.environ["EXPORT_ODOO_CONF"],
    "custom_addons": json.loads(addons_json),
}
with open(manifest_path, "w") as f:
    json.dump(manifest, f, indent=2)
PY

mkdir -p "$OUTPUT_DIR"
FINAL="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}.tar.zst"
if command -v zstd >/dev/null 2>&1; then
  tar -C "$(dirname "$BUNDLE_DIR")" -cf - "$(basename "$BUNDLE_DIR")" | zstd -T0 -19 -o "$FINAL"
else
  FINAL="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}.tar.gz"
  tar -C "$(dirname "$BUNDLE_DIR")" -czf "$FINAL" "$(basename "$BUNDLE_DIR")"
fi

# Verifikasi bundle
if command -v zstd >/dev/null 2>&1; then
  zstd -t "$FINAL" >/dev/null 2>&1 || die "Bundle korup: ${FINAL}"
else
  gzip -t "$FINAL" 2>/dev/null || die "Bundle korup: ${FINAL}"
fi

rm -rf "$BUNDLE_DIR"
EXPORT_DONE=1

if [[ "${KEEP_STOPPED:-0}" == "1" ]]; then
  log "Odoo dibiarkan mati (KEEP_STOPPED=1)"
elif [[ "$RESTART_AFTER" == "1" ]]; then
  odoo_service start || true
fi

log "SELESAI: ${FINAL}"
du -sh "$FINAL"
echo
echo "Restore di server lain:"
echo "  scp ${FINAL} root@TUJUAN:/var/backups/"
echo "  ssh root@TUJUAN 'odoo-toolkit restore /var/backups/$(basename "$FINAL")'"
