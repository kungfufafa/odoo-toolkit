#!/usr/bin/env bash
# Backup bundle siap pindah server: database + filestore + custom addons + config (+ paket Odoo)
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
# shellcheck source=../lib/packages.sh
source "${TOOLKIT_ROOT}/lib/packages.sh"
# shellcheck source=../lib/verify.sh
source "${TOOLKIT_ROOT}/lib/verify.sh"
# shellcheck source=../lib/bundle.sh
source "${TOOLKIT_ROOT}/lib/bundle.sh"
load_config

usage() {
  cat <<'EOF'
Usage: odoo-toolkit export [FOLDER_OUTPUT] [opsi]

Membuat satu file bundle (.tar.zst) berisi database, filestore, custom addons, konfigurasi,
toolkit, dan data verifikasi (jumlah baris tiap tabel) untuk di-restore di server lain.

Opsi:
  --with-packages  sertakan paket Odoo (.deb, di-repack dari yang terpasang bila file aslinya
                   tidak ada) + wkhtmltopdf, sehingga server tujuan tidak perlu file .deb terpisah
  --no-verify      jangan hitung data verifikasi (lebih cepat untuk database sangat besar)
Env: DB, STOP_ODOO=0 (jangan hentikan Odoo; dump tetap konsisten), KEEP_STOPPED=1,
     ZSTD_LEVEL (default 3), DUMP_COMPRESS, OUTPUT_DIR
EOF
}

WITH_PACKAGES="${WITH_PACKAGES:-0}"
OUT_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-packages) WITH_PACKAGES=1; shift ;;
    --no-verify) VERIFY=0; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "Opsi tidak dikenal: $1 (lihat: odoo-toolkit export --help)" ;;
    *) [[ -z "$OUT_ARG" ]] && OUT_ARG="$1"; shift ;;
  esac
done
OUTPUT_DIR="${OUT_ARG:-$OUTPUT_DIR}"

DB="${DB:-$(detect_primary_db || true)}"
[[ -n "$DB" ]] || die "Database tidak terdeteksi. Set DB=... atau odoo-toolkit init-config"
validate_db_name "$DB"
need_root
db_exists "$DB" || die "Database '${DB}' tidak ada di server ini"

memory_guard 300
source_inventory "$DB"
filestore_guard

TS="$(date '+%Y%m%d-%H%M%S')"
BUNDLE_DIR="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}"
STAGING="${BUNDLE_DIR}/staging"

# Estimasi ruang: dump terkompresi diperkirakan dari data tabel (indeks tidak ikut dump),
# filestore hampir tidak bisa dikompres. Isi staging lalu dibungkus jadi satu file → 2x.
EST_PKG=0
[[ "$WITH_PACKAGES" == "1" ]] && EST_PKG=$(( $(repack_space_needed odoo) + 300 * 1024 * 1024 ))
EST_CONTENT=$(( $(estimate_dump_bytes) + INV_FS_BYTES ))
EST_TOTAL=$(( EST_CONTENT * 2 + EST_PKG + 200 * 1024 * 1024 ))
ensure_space "$OUTPUT_DIR" "$EST_TOTAL" "bundle export"

log "Export database ${DB}:"
print_inventory
log "Perkiraan ukuran bundle: ~$(human_bytes "$EST_CONTENT")"

mkdir -p "$STAGING"
chmod 700 "$BUNDLE_DIR"

if [[ "$STOP_ODOO" == "1" ]]; then
  odoo_service stop || true
  RESTART_AFTER=1
else
  RESTART_AFTER=0
fi
EXPORT_DONE=0
export_cleanup() {
  local rc=$?
  snapshot_close || true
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

bundle_dump_db "$DB" "$STAGING" "$INV_FILESTORE" || die "Dump database gagal"

if [[ -n "$INV_FILESTORE" ]]; then
  log "Filestore: ${INV_FS_FILES} file, $(human_bytes "$INV_FS_BYTES")..."
  compress_path "$INV_FILESTORE" "${STAGING}/filestore.tar.zst" >/dev/null
fi

HAS_ADDONS=0
while IFS=$'\t' read -r key path mods; do
  [[ -n "$key" ]] || continue
  log "  addon: ${path} (${mods} modul)"
  mkdir -p "${STAGING}/custom-addons/${key}"
  rsync -a --exclude='__pycache__/' --exclude='*.pyc' "${path}/" "${STAGING}/custom-addons/${key}/"
  HAS_ADDONS=1
done < <(addons_custom_tsv "$INV_ADDONS_JSON")
if [[ "$HAS_ADDONS" == "1" ]]; then
  compress_path "${STAGING}/custom-addons" "${STAGING}/custom-addons.tar.zst" >/dev/null
  rm -rf "${STAGING}/custom-addons"
fi

bundle_copy_config "$STAGING"

log "Bundling toolkit..."
mkdir -p "${STAGING}/toolkit"
rsync -a --exclude='.git' --exclude='staging' "${TOOLKIT_ROOT}/" "${STAGING}/toolkit/"

bundle_copy_patches "$STAGING"

if [[ "$WITH_PACKAGES" == "1" ]]; then
  prepare_packages "${STAGING}/packages" 1 1
fi

bundle_write_manifest "$STAGING" archive

mkdir -p "$OUTPUT_DIR"
# Isi bundle sudah terkompresi (dump, filestore) — pembungkus cukup level 1 supaya cepat
log "Membungkus bundle..."
FINAL="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}.tar.zst"
if command -v zstd >/dev/null 2>&1; then
  tar -C "$(dirname "$BUNDLE_DIR")" -cf - "$(basename "$BUNDLE_DIR")" | zstd -q -T0 -1 -o "$FINAL"
else
  FINAL="${OUTPUT_DIR}/odoo-toolkit-${DB}-${TS}.tar.gz"
  tar -C "$(dirname "$BUNDLE_DIR")" -cf - "$(basename "$BUNDLE_DIR")" | gzip -1 > "$FINAL"
fi
chmod 600 "$FINAL"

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
