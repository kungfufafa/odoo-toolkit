#!/usr/bin/env bash
# Inventaris: apa saja yang akan ikut pindah dari server ini & apa yang perlu dibereskan dulu.
# Hanya membaca — tidak mengubah apa pun.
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

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'HELP'
Usage: odoo-toolkit inventory [--db NAMA]

Menampilkan semua yang dipindahkan `migrate` / `export` dari server ini (database, filestore,
custom addons, paket Odoo, wkhtmltopdf, konfigurasi) beserta ukuran dan hal yang perlu
diperhatikan. Hanya membaca; aman dijalankan kapan saja.
HELP
  exit 0
fi
[[ "${1:-}" == "--db" ]] && DB="${2:-}"
need_root

DB="${DB:-$(detect_primary_db 2>/dev/null || true)}"
[[ -n "$DB" ]] || die "Database tidak terdeteksi. Gunakan --db NAMA"
validate_db_name "$DB"
db_exists "$DB" || die "Database '${DB}' tidak ada di server ini"

source_inventory "$DB"
echo
log "=== Yang dipindahkan dari $(hostname) ($(host_ip)) ==="
print_inventory
echo "  Konfigurasi   : ${ODOO_CONF}$([[ -f "$TOOLKIT_CONF" ]] && echo ", ${TOOLKIT_CONF}")$([[ -f "$WHITELIST_FILE" ]] && echo ", ${WHITELIST_FILE}")"

DEB="$(find_odoo_deb "$INV_ODOO_VERSION" || true)"
MODIFIED="$(dpkg -V odoo 2>/dev/null | grep -v ' c /' | awk '{print $NF}' || true)"
if [[ -n "$DEB" && -z "$MODIFIED" ]]; then
  echo "  Paket Odoo    : ${DEB}"
else
  echo "  Paket Odoo    : di-repack dari paket terpasang (~$(human_bytes "$(( $(repack_space_needed odoo) / 4 ))") .deb)"
  [[ -z "$DEB" ]] && echo "                  file odoo_${INV_ODOO_VERSION}_all.deb tidak ada di server ini — tidak masalah"
  if [[ -n "$MODIFIED" ]]; then
    echo "                  $(wc -l <<<"$MODIFIED") file paket dimodifikasi di server ini (ikut dibawa apa adanya):"
    head -n 5 <<<"$MODIFIED" | sed 's/^/                    /'
  fi
fi

echo
log "=== Ukuran & sumber daya ==="
EST_DUMP="$(estimate_dump_bytes)"
OUT_FREE="$(free_bytes "$OUTPUT_DIR")"
echo "  Perkiraan dump          : ~$(human_bytes "$EST_DUMP") (ditulis ke ${OUTPUT_DIR}, tersedia $(human_bytes "${OUT_FREE:-0}"))"
echo "  Butuh disk di tujuan    : ~$(human_bytes $(( EST_DUMP + $(estimate_restore_bytes) + INV_FS_BYTES + 3 * 1024 * 1024 * 1024 ))) (database ~$(human_bytes "$(estimate_restore_bytes)") + dump + filestore + PostgreSQL/Odoo)"
echo "  RAM tersedia di sini    : $(mem_available_mb || echo '?') MB | CPU $(nproc 2>/dev/null || echo '?')"
OTHER_DBS="$(psql_as_postgres -Atqc "SELECT datname || ' (' || pg_size_pretty(pg_database_size(datname)) || ')' FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname NOT IN ('postgres', '${DB}') ORDER BY 1" 2>/dev/null | paste -sd, | sed 's/,/, /g' || true)"
[[ -n "$OTHER_DBS" ]] && echo "  Database lain (TIDAK dipindah): ${OTHER_DBS}"

echo
log "=== Perlu diperhatikan ==="
NOTES=0
note() { echo "  - $*"; NOTES=$((NOTES + 1)); }
ATT="${INV_ATT_FILES:-0}"
[[ "$ATT" =~ ^[0-9]+$ ]] || ATT=0
if (( ATT > 0 )) && [[ -z "$INV_FILESTORE" || "$INV_FS_FILES" == "0" ]]; then
  note "FILESTORE TIDAK DITEMUKAN padahal ada ${ATT} lampiran berbasis file — set DATA_DIR=/path/data_dir"
elif [[ -n "$INV_FILESTORE" ]]; then
  MISSING="$(verify_filestore_missing "$DB" "$INV_FILESTORE" 2>/dev/null | wc -l || echo 0)"
  (( MISSING > 0 )) && note "${MISSING} lampiran di database sudah tidak punya file di filestore server ini (akan sama di server baru)"
fi
MEM="$(mem_available_mb || echo 0)"
[[ "$MEM" =~ ^[0-9]+$ ]] && (( MEM < 300 )) && \
  note "RAM hampir habis (${MEM} MB tersedia) — pemakai terbesar: $(ps -eo rss,comm --sort=-rss 2>/dev/null | awk 'NR==2 {printf "%s (%d MB)", $2, $1/1024}')"
[[ "${OUT_FREE:-0}" =~ ^[0-9]+$ ]] && (( OUT_FREE < EST_DUMP + 1024 * 1024 * 1024 )) && \
  note "Ruang di ${OUTPUT_DIR} kemungkinan kurang untuk dump — kosongkan disk atau set OUTPUT_DIR ke disk lain"
case "$INV_WKHTML_PROVIDER" in
  "") note "wkhtmltopdf tidak terpasang — laporan PDF juga tidak akan jalan di server baru" ;;
  manual) note "wkhtmltopdf dipasang manual (bukan paket) — pasang manual juga di server baru" ;;
esac
ADDONS_EXTRA="${INV_DATA_DIR%/}/addons"
if [[ -d "$ADDONS_EXTRA" ]] && find "$ADDONS_EXTRA" -maxdepth 3 -name '__manifest__.py' -print -quit 2>/dev/null | grep -q .; then
  note "Ada modul di ${ADDONS_EXTRA} (hasil unduh Apps) — salin manual ke server baru bila dipakai"
fi
if grep -q '"kind": "missing"' <<<"$INV_ADDONS_JSON"; then
  note "addons_path memuat folder yang tidak ada (diabaikan): $(python3 -I -c 'import json,sys; print(", ".join(e["source_path"] for e in json.loads(sys.argv[1]) if e.get("kind") == "missing"))' "$INV_ADDONS_JSON")"
fi
[[ -n "${INV_OTHER_ROLES:-}" ]] && \
  note "Role PostgreSQL lain yang bisa login: ${INV_OTHER_ROLES} — TIDAK ikut dipindah (role ada di level server); buat ulang di server baru bila dipakai aplikasi lain"
[[ -n "${INV_DEFAULT_ACL:-}" ]] && \
  note "Database punya default privileges khusus: ${INV_DEFAULT_ACL} — tidak diterapkan ulang saat restore"
CONF_HOST="$(conf_get db_host || true)"
case "${CONF_HOST:-False}" in
  False|false|""|localhost|127.0.0.1) ;;
  *) note "db_host = ${CONF_HOST}: PostgreSQL bukan di server ini — migrate memindahkan database ke PostgreSQL lokal server baru" ;;
esac
[[ "$NOTES" == "0" ]] && echo "  (tidak ada — siap dipindah)"

echo
echo "Langkah berikutnya:"
echo "  sudo odoo-toolkit migrate USER@IP-SERVER-BARU --dry-run   # cek tujuan & rencana"
echo "  sudo odoo-toolkit migrate USER@IP-SERVER-BARU             # uji coba (server ini tetap jalan)"
echo "  sudo odoo-toolkit migrate USER@IP-SERVER-BARU --cutover   # pindah final"
