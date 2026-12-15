#!/usr/bin/env bash
# Restore: bundle odoo-toolkit (.tar.zst/.tar.gz atau folder bundle hasil `migrate`) atau
# backup .zip Odoo (Database Manager / odoo.com / Odoo.sh)
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_ENV_DB="${DB:-}"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
# shellcheck source=../lib/packages.sh
source "${TOOLKIT_ROOT}/lib/packages.sh"
# shellcheck source=../lib/verify.sh
source "${TOOLKIT_ROOT}/lib/verify.sh"
# shellcheck source=../lib/bundle.sh
source "${TOOLKIT_ROOT}/lib/bundle.sh"
# shellcheck source=../lib/restore.sh
source "${TOOLKIT_ROOT}/lib/restore.sh"
load_config

usage() {
  cat <<'EOF'
Usage: odoo-toolkit restore BACKUP [--db NAMA] [--neutralize]

BACKUP:
  odoo-toolkit-DB-TS.tar.zst / .tar.gz   bundle hasil `odoo-toolkit export`
  folder bundle                          folder berisi manifest.json (dipakai `migrate`)
  backup.zip                             backup Odoo (Database Manager, odoo.com, Odoo.sh)
                                         berisi dump.sql + filestore/ (+ manifest.json)

Opsi:
  --db NAMA       nama database tujuan (wajib untuk .zip tanpa manifest bila non-interaktif)
  --neutralize    netralkan DB (matikan email keluar, cron, integrasi) — untuk server uji

Bundle toolkit diverifikasi otomatis setelah restore: jumlah baris SETIAP tabel, sidik jari
data (user+password, jurnal, stok), dan kelengkapan filestore harus identik dengan sumber.
Bila berbeda, restore berhenti sebelum Odoo dinyalakan (--force untuk tetap lanjut).

Env: NEW_BASE_URL, NEUTRALIZE=1, APPLY_HARDENING=0, EGRESS_MODE, RESTORE_JOBS, VERIFY=0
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
[[ -e "$BUNDLE" ]] || die "File backup tidak ditemukan: $BUNDLE"
BUNDLE="$(readlink -f "$BUNDLE")"

if [[ -d "$BUNDLE" ]]; then
  [[ -f "${BUNDLE}/manifest.json" ]] || die "Folder ${BUNDLE} bukan bundle odoo-toolkit (manifest.json tidak ada)"
  SRC_KIND=dir
else
  case "$BUNDLE" in
    *.tar.zst|*.tar.gz|*.tgz) SRC_KIND=bundle ;;
    *.zip) SRC_KIND=zip ;;
    *) die "Format tidak didukung: $(basename "$BUNDLE") (didukung: .tar.zst, .tar.gz, folder bundle, .zip backup Odoo)" ;;
  esac
fi

TS="$(date +%Y%m%d-%H%M%S)"
RESTORE_LOG_DIR="${RESTORE_LOG_DIR:-/var/log/odoo-toolkit}"
mkdir -p "$RESTORE_LOG_DIR"
WORKDIR="$(mktemp -d "${TMPDIR:-/var/tmp}/odoo-toolkit.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

STAGING=""
DUMP=""            # custom-format dump (pg_restore)
ZIP_SQL=""         # member SQL di dalam zip (psql stream)
CUSTOM_ADDONS_JSON="[]"
ADDONS_ORDER_JSON="[]"
MANIFEST_PKG=""
MANIFEST_DATA_DIR=""
MANIFEST_INSTALL_DIR=""
MANIFEST_PG=""
MANIFEST_DB_ENCODING=""
MANIFEST_DB_COLLATE=""
MANIFEST_DB_CTYPE=""
MANIFEST_DB_LOCPROVIDER=""
MANIFEST_DB_ICULOCALE=""
MANIFEST_HOLD=0
MANIFEST_WKHTML=""
MANIFEST_EGRESS_LAN=""
MANIFEST_DB_BYTES=0
DB=""
DB_NEED=0          # perkiraan ukuran database (byte)
FS_FILES=-1

if [[ "$SRC_KIND" == "bundle" || "$SRC_KIND" == "dir" ]]; then
  if [[ "$SRC_KIND" == "bundle" ]]; then
    ensure_space "$WORKDIR" "$(( $(stat -c %s "$BUNDLE") * 3 / 2 ))" "ekstrak bundle"
    log "Ekstrak bundle..."
    case "$BUNDLE" in
      *.tar.zst) zstd -dc "$BUNDLE" | tar -xf - -C "$WORKDIR" ;;
      *) tar -xzf "$BUNDLE" -C "$WORKDIR" ;;
    esac
    ROOT="$(find "$WORKDIR" -maxdepth 1 -type d \( -name 'odoo-toolkit-*' -o -name 'odoo-migrate-*' \) | head -1)"
    [[ -n "$ROOT" ]] || die "Isi bundle tidak valid (bukan hasil odoo-toolkit export). Backup .zip Odoo? Gunakan file .zip-nya langsung."
    STAGING="${ROOT}/staging"
    [[ -d "$STAGING" ]] || STAGING="$ROOT"
  else
    STAGING="$BUNDLE"
  fi
  MANIFEST="${STAGING}/manifest.json"
  [[ -f "$MANIFEST" ]] || die "manifest.json tidak ada"

  eval "$(python3 -I - "$MANIFEST" <<'PY'
import json, shlex, sys
m = json.load(open(sys.argv[1]))
q = shlex.quote
print(f"DB={q(m.get('database',''))}")
print(f"BUNDLE_FORMAT={q(m.get('format','odoo-toolkit-v1'))}")
print(f"MANIFEST_PKG={q(m.get('odoo_package_version','?'))}")
print(f"MANIFEST_DATA_DIR={q(m.get('data_dir',''))}")
print(f"MANIFEST_INSTALL_DIR={q(m.get('install_dir','/opt/odoo-toolkit'))}")
print(f"CUSTOM_ADDONS_JSON={q(json.dumps(m.get('custom_addons',[])))}")
print(f"ADDONS_ORDER_JSON={q(json.dumps(m.get('addons_path',[])))}")
print(f"MANIFEST_PG={q(str(m.get('pg_version','')))}")
print(f"MANIFEST_DB_ENCODING={q(m.get('db_encoding',''))}")
print(f"MANIFEST_DB_COLLATE={q(m.get('db_collate',''))}")
print(f"MANIFEST_DB_CTYPE={q(m.get('db_ctype',''))}")
print(f"MANIFEST_DB_LOCPROVIDER={q(m.get('db_locale_provider',''))}")
print(f"MANIFEST_DB_ICULOCALE={q(m.get('db_icu_locale',''))}")
print(f"MANIFEST_HOLD={1 if m.get('odoo_package_hold') else 0}")
print(f"MANIFEST_WKHTML={q((m.get('wkhtmltopdf') or {}).get('provider',''))}")
print(f"MANIFEST_EGRESS_LAN={q((m.get('egress') or {}).get('lan_cidr',''))}")
print(f"MANIFEST_DB_BYTES={int(m.get('database_bytes') or 0)}")
PY
)"
  [[ -n "$DB_ARG" ]] && DB="$DB_ARG"
  DUMP="${STAGING}/database.dump"
  [[ -f "$DUMP" ]] || die "database.dump tidak ada"
  # Ukuran database di sumber (+10%) bila tercatat; bundle lama: perkiraan dari ukuran dump
  if (( ${MANIFEST_DB_BYTES:-0} > 0 )); then
    DB_NEED=$(( MANIFEST_DB_BYTES * 11 / 10 ))
  else
    DB_NEED=$(( $(stat -c %s "$DUMP") * 4 ))
  fi
  log "Bundle: DB=${DB} | Odoo=${MANIFEST_PKG} | PostgreSQL=${MANIFEST_PG:-?} | format=${BUNDLE_FORMAT}"

  # Server kosong: pasang PostgreSQL + Odoo dari paket yang dibawa bundle
  if ! command -v psql >/dev/null 2>&1 || ! command -v odoo >/dev/null 2>&1; then
    BUNDLED_DEB="$(find "${STAGING}/packages" -maxdepth 1 -type f -name 'odoo_*.deb' 2>/dev/null | head -1 || true)"
    if [[ -n "$BUNDLED_DEB" ]]; then
      log "Odoo/PostgreSQL belum terpasang — memasang dari paket di dalam bundle"
      bash "${TOOLKIT_ROOT}/commands/install-odoo.sh" "$BUNDLED_DEB"
    fi
  fi
fi

command -v psql >/dev/null || die "PostgreSQL belum terpasang. Jalankan: odoo-toolkit setup"
command -v odoo >/dev/null || die "Odoo belum terpasang. Jalankan: ODOO_DEB=/path/odoo.deb odoo-toolkit setup"

if [[ "$SRC_KIND" == "zip" ]]; then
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
# LAN server sumber tetap diizinkan firewall egress (integrasi ke layanan di jaringan lama)
EXTRA_CIDR="$(python3 -I - "$LAN_CIDR" "${EGRESS_EXTRA_CIDR:-$MANIFEST_EGRESS_LAN}" <<'PY'
import ipaddress, sys
lan, extra = sys.argv[1], sys.argv[2]
try:
    net = ipaddress.ip_network(extra.strip(), strict=False)
except ValueError:
    sys.exit(0)
# jaringan yang sudah selalu diizinkan aturan egress + LAN server ini
known = [ipaddress.ip_network(x) for x in ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
for part in lan.split(","):
    try:
        known.append(ipaddress.ip_network(part.strip(), strict=False))
    except ValueError:
        pass
if not any(k.version == net.version and net.subnet_of(k) for k in known):
    print(net)
PY
)"
if [[ -n "$EXTRA_CIDR" ]]; then
  log "Egress: LAN server sumber (${EXTRA_CIDR}) tetap diizinkan seperti di server lama"
  LAN_CIDR="${LAN_CIDR}, ${EXTRA_CIDR}"
fi
ERRLOG="${RESTORE_LOG_DIR}/restore-${DB}-${TS}.err"

# Versi Odoo
if [[ -n "$MANIFEST_PKG" && "$MANIFEST_PKG" != "?" ]]; then
  check_odoo_version_compat "$MANIFEST_PKG"
else
  log "Versi Odoo sumber tidak tercatat di backup — terpasang: $(odoo_pkg_version). Pastikan versi major sama."
fi

# Versi PostgreSQL: dump format custom tidak bisa dibaca pg_restore yang lebih lama
if [[ -n "$DUMP" && -n "$MANIFEST_PG" ]]; then
  LOCAL_PG="$(pg_server_version)"
  if [[ "${LOCAL_PG%%.*}" =~ ^[0-9]+$ && "${MANIFEST_PG%%.*}" =~ ^[0-9]+$ ]] && \
     (( ${LOCAL_PG%%.*} < ${MANIFEST_PG%%.*} )); then
    die "PostgreSQL server ini (${LOCAL_PG}) lebih lama dari sumber (${MANIFEST_PG}) — dump tidak bisa di-restore. Pasang PostgreSQL ${MANIFEST_PG%%.*} atau lebih baru (Ubuntu 24.04 / apt.postgresql.org)."
  fi
fi

# Ruang disk untuk database (+ filestore). Database lama bernama sama akan di-drop dan filestore
# lamanya dibuang sebelum restore, jadi ruang keduanya dihitung sebagai tersedia.
PG_DIR="$(pg_data_dir)"
RECLAIM=0
if db_exists "$DB"; then
  OLD_DB_BYTES="$(db_size "$DB")"
  [[ "$OLD_DB_BYTES" =~ ^[0-9]+$ ]] && RECLAIM=$(( RECLAIM + OLD_DB_BYTES ))
fi
OLD_FS="${DATA_DIR}/filestore/${DB}"
if [[ -d "$OLD_FS" && "$SRC_KIND" != "zip" ]] && same_filesystem "$OLD_FS" "$PG_DIR"; then
  OLD_FS_BYTES="$(dir_size_bytes "$OLD_FS")"
  [[ "$OLD_FS_BYTES" =~ ^[0-9]+$ ]] && RECLAIM=$(( RECLAIM + OLD_FS_BYTES ))
fi
SPACE_NEED=$(( DB_NEED + 1073741824 - RECLAIM ))
if (( RECLAIM > 0 )); then
  log "Data lama '${DB}' di server ini akan ditimpa: $(human_bytes "$RECLAIM") bebas lagi sebelum restore"
fi
if (( SPACE_NEED > 0 )); then
  ensure_space "$PG_DIR" "$SPACE_NEED" "database '${DB}'"
else
  log "Ruang disk OK: data lama yang ditimpa lebih besar dari kebutuhan restore"
fi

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

# wkhtmltopdf seperti di sumber (tanpa ini laporan PDF tidak bisa dicetak)
if [[ -n "$MANIFEST_WKHTML" ]]; then
  WKHTMLTOPDF_APT="$([[ "$MANIFEST_WKHTML" == "wkhtmltopdf" ]] && echo 1 || echo 0)" \
    install_wkhtmltopdf "${STAGING}/packages" || true
fi

if db_exists "$DB"; then
  confirm "Database '${DB}' sudah ada ($(human_bytes "$(db_size "$DB")")) dan akan DITIMPA. Lanjutkan?"
fi
odoo_service stop 2>/dev/null || true

# Filestore dipasang lebih dulu: filestore lama di server ini (bila ada) dibuang sebelum restore
# database, sehingga ruangnya terpakai untuk restore.
FS_DEST="${DATA_DIR}/filestore/${DB}"
mkdir -p "${DATA_DIR}/filestore"
if [[ "$SRC_KIND" == "zip" ]]; then
  if (( FS_FILES > 0 )); then
    log "Restore filestore (${FS_FILES} file)..."
    rm -rf "$FS_DEST"
    odoo_zip extract-filestore "$BUNDLE" "$FS_DEST" >/dev/null
  fi
elif [[ -d "${STAGING}/filestore" ]]; then
  log "Pasang filestore ke ${FS_DEST}..."
  if [[ "${BUNDLE_CONSUME:-0}" == "1" ]]; then
    rm -rf "$FS_DEST"
    mv "${STAGING}/filestore" "$FS_DEST"
  else
    mkdir -p "$FS_DEST"
    rsync -a --delete "${STAGING}/filestore/" "${FS_DEST}/"
  fi
else
  FS_ARCHIVE=""
  for f in "${STAGING}/filestore.tar.zst" "${STAGING}/filestore.tar.gz"; do
    [[ -f "$f" ]] && FS_ARCHIVE="$f" && break
  done
  if [[ -n "$FS_ARCHIVE" ]]; then
    log "Restore filestore..."
    rm -rf "$FS_DEST"
    TMPFS="$(mktemp -d "${DATA_DIR}/filestore/.restore.XXXXXX")"
    extract_archive_to "$FS_ARCHIVE" "$TMPFS"
    FS_SRC="$(find "$TMPFS" -mindepth 1 -maxdepth 1 -type d | head -1)"
    [[ -n "$FS_SRC" ]] && mv "$FS_SRC" "$FS_DEST"
    rm -rf "$TMPFS"
  fi
fi
mkdir -p "$FS_DEST"


T_RESTORE=$SECONDS
RESTORE_PORT="$(db_port)"
log "Restore database ${DB}..."
psql_as_postgres -qc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='${DB}' AND pid<>pg_backend_pid()" >/dev/null 2>&1 || true
as_postgres dropdb -p "$RESTORE_PORT" --if-exists "$DB" 2>/dev/null || true
create_database "$DB"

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
  chmod 755 "$WORKDIR"
  chmod 644 "$DUMP" 2>/dev/null || true
  chmod 755 "$(dirname "$DUMP")" 2>/dev/null || true
  if ! as_postgres test -r "$DUMP"; then
    # Dump di folder yang tidak bisa dibaca user postgres (mis. home SSH user): tautkan ke WORKDIR
    ln "$DUMP" "${WORKDIR}/database.dump" 2>/dev/null || cp --reflink=auto "$DUMP" "${WORKDIR}/database.dump"
    DUMP="${WORKDIR}/database.dump"
    chmod 644 "$DUMP"
  fi
  dump_extensions "$DUMP" | precreate_extensions "$DB"
  RESTORE_RC=0
  restore_dump "$DB" "$DUMP" "$ERRLOG" || RESTORE_RC=$?
  [[ "$RESTORE_RC" == "0" ]] || warn "pg_restore keluar dengan kode ${RESTORE_RC} — lihat ringkasan error di bawah"
fi
summarize_restore_errors "$ERRLOG"
log "Restore database selesai dalam $(fmt_duration $(( SECONDS - T_RESTORE )))"

log "ANALYZE statistik tabel (mempercepat query pertama)..."
as_postgres vacuumdb -p "$RESTORE_PORT" -Z -j "$(restore_jobs)" -d "$DB" >/dev/null 2>&1 || \
  warn "vacuumdb gagal — lanjut"

# Verifikasi isi database terhadap data sumber — SEBELUM ada yang diubah & sebelum Odoo start
VERIFY_STATE="tidak ada data verifikasi di backup"
if [[ -n "$STAGING" && -f "${STAGING}/verify.tsv" && "${VERIFY:-1}" != "0" ]]; then
  log "Verifikasi: menghitung jumlah baris tiap tabel hasil restore..."
  VERIFY_OUT="${RESTORE_LOG_DIR}/verify-${DB}-${TS}.tsv"
  if verify_collect "$DB" > "$VERIFY_OUT" 2>>"$ERRLOG" && verify_compare "${STAGING}/verify.tsv" "$VERIFY_OUT"; then
    VERIFY_STATE="COCOK (jumlah baris tiap tabel + sidik jari identik dengan sumber)"
  else
    cp -a "${STAGING}/verify.tsv" "${RESTORE_LOG_DIR}/verify-${DB}-${TS}.source.tsv" 2>/dev/null || true
    VERIFY_STATE="GAGAL — lihat ${VERIFY_OUT}"
    if [[ "$FORCE" == "1" ]]; then
      warn "--force: lanjut walau verifikasi data gagal"
    else
      die "Isi database hasil restore TIDAK sama dengan sumber. Odoo tidak dinyalakan. Log: ${ERRLOG} | hasil: ${VERIFY_OUT} (--force untuk tetap lanjut)"
    fi
  fi
fi

# Kelengkapan filestore dicek terhadap database hasil restore
FS_STATE=""
if [[ -n "$STAGING" && -f "${STAGING}/filestore-missing.txt" && "${VERIFY:-1}" != "0" ]]; then
  FS_MISSING="${RESTORE_LOG_DIR}/filestore-missing-${DB}-${TS}.txt"
  if verify_filestore_missing "$DB" "$FS_DEST" > "$FS_MISSING" 2>>"$ERRLOG" && \
     verify_filestore_compare "${STAGING}/filestore-missing.txt" "$FS_MISSING"; then
    FS_STATE="LENGKAP"
  else
    FS_STATE="TIDAK LENGKAP — daftar: ${FS_MISSING}"
    if [[ "$FORCE" == "1" ]]; then
      warn "--force: lanjut walau filestore tidak lengkap"
    else
      die "Filestore hasil restore tidak lengkap (attachment hilang). Odoo tidak dinyalakan. Daftar: ${FS_MISSING} (--force untuk tetap lanjut)"
    fi
  fi
fi

# Custom addons (hanya bundle): ${INSTALL_DIR}/custom-addons/<key>/<modul>
ADDONS_DEST="${INSTALL_DIR}/custom-addons"
ADDONS_SRC=""
if [[ -n "$STAGING" ]]; then
  if [[ -d "${STAGING}/custom-addons" ]]; then
    ADDONS_SRC="${STAGING}/custom-addons"
  else
    for f in "${STAGING}/custom-addons.tar.zst" "${STAGING}/custom-addons.tar.gz"; do
      [[ -f "$f" ]] || continue
      extract_archive_to "$f" "${WORKDIR}/addons"
      # arsip berisi folder pembungkus "custom-addons/<key>/..."
      ADDONS_SRC="${WORKDIR}/addons/custom-addons"
      [[ -d "$ADDONS_SRC" ]] || ADDONS_SRC="${WORKDIR}/addons"
      break
    done
  fi
fi
if [[ -n "$ADDONS_SRC" ]]; then
  log "Pasang custom addons ke ${ADDONS_DEST}..."
  mkdir -p "$ADDONS_DEST"
  rsync -a --delete "${ADDONS_SRC}/" "${ADDONS_DEST}/"
fi
# addons_path: urutan sama seperti sumber (core / custom), path custom diarahkan ke lokasi baru
ADDONS_FROM_BUNDLE="$(python3 -I - "$ADDONS_DEST" "$(core_addons_path)" "$CUSTOM_ADDONS_JSON" "$ADDONS_ORDER_JSON" <<'PY'
import json, os, sys
dest, core = sys.argv[1], sys.argv[2]
meta = json.loads(sys.argv[3] or "[]")
order = json.loads(sys.argv[4] or "[]")
paths = []
if order:
    for e in order:
        if e.get("kind") == "core":
            paths.append(core)
        elif e.get("kind") == "custom":
            p = os.path.join(dest, e.get("key", ""))
            if e.get("key") and os.path.isdir(p):
                paths.append(p)
else:
    paths.append(core)
    for e in meta:
        p = os.path.join(dest, e.get("key", ""))
        if e.get("key") and os.path.isdir(p):
            paths.append(p)
    if not meta and os.path.isdir(dest):
        for name in sorted(os.listdir(dest)):
            p = os.path.join(dest, name)
            if os.path.isdir(p) and any(
                    os.path.isfile(os.path.join(p, d, "__manifest__.py")) for d in os.listdir(p)):
                paths.append(p)
print(",".join(dict.fromkeys(paths)))
PY
)"

# Konfigurasi Odoo
mkdir -p "$(dirname "$ODOO_CONF")"
if [[ -n "$STAGING" && -f "${STAGING}/config/odoo.conf" ]]; then
  [[ -f "$ODOO_CONF" ]] && cp -a "$ODOO_CONF" "${ODOO_CONF}.bak-${TS}"
  cp -a "${STAGING}/config/odoo.conf" "$ODOO_CONF"
  [[ -f "${STAGING}/config/toolkit.conf" ]] && cp -a "${STAGING}/config/toolkit.conf" "${TOOLKIT_CONF}"
  [[ -f "${STAGING}/config/migrate.conf" ]] && cp -a "${STAGING}/config/migrate.conf" /etc/odoo/migrate.conf
  [[ -f "${STAGING}/config/egress-whitelist.conf" ]] && \
    cp -a "${STAGING}/config/egress-whitelist.conf" "${WHITELIST_FILE}"
  ADDONS_CSV="${ADDONS_FROM_BUNDLE:-$(core_addons_path)}"
  # Konfigurasi sumber memakai port PostgreSQL lain? Pakai port cluster tempat restore tadi.
  CONF_HOST="$(conf_get db_host || true)"
  case "${CONF_HOST:-False}" in
    False|false|""|localhost|127.0.0.1)
      if [[ "$(db_port)" != "$RESTORE_PORT" ]]; then
        log "db_port di konfigurasi sumber ($(db_port)) ≠ port PostgreSQL server ini (${RESTORE_PORT}) — disesuaikan"
        conf_set db_port "$RESTORE_PORT"
      fi
      ;;
    *) warn "db_host = ${CONF_HOST} (bukan lokal) dipertahankan dari konfigurasi sumber — pastikan benar untuk server ini" ;;
  esac
  # Koneksi TCP dengan password: samakan password role dengan konfigurasi sumber
  CONF_DBPW="$(conf_get db_password || true)"
  if [[ -n "$CONF_DBPW" && "$CONF_DBPW" != "False" && "$CONF_DBPW" != *'$otk$'* ]]; then
    printf 'ALTER ROLE "%s" PASSWORD $otk$%s$otk$;\n' "$ODOO_USER" "$CONF_DBPW" | \
      psql_as_postgres -q >/dev/null 2>&1 || warn "Gagal menyetel password role ${ODOO_USER}"
  fi
elif [[ -f "$ODOO_CONF" ]]; then
  cp -a "$ODOO_CONF" "${ODOO_CONF}.bak-${TS}"
  log "Pakai ${ODOO_CONF} yang ada (backup: ${ODOO_CONF}.bak-${TS})"
  ADDONS_CSV="$(conf_get addons_path || true)"
  [[ -n "$ADDONS_CSV" ]] || ADDONS_CSV="${ADDONS_FROM_BUNDLE:-$(core_addons_path)}"
else
  die "${ODOO_CONF} tidak ada. Jalankan dulu: ODOO_DEB=/path/odoo.deb odoo-toolkit setup"
fi

conf_set dbfilter "^${DB}\$"
conf_set list_db False
conf_set data_dir "$DATA_DIR"
conf_set addons_path "$ADDONS_CSV"

# Path di konfigurasi sumber yang foldernya belum ada di server ini
for key in logfile pidfile; do
  val="$(conf_get "$key" || true)"
  if [[ "$val" == /* && ! -d "$(dirname "$val")" ]]; then
    log "Membuat folder untuk ${key}: $(dirname "$val")"
    mkdir -p "$(dirname "$val")"
    chown "${ODOO_USER}:${ODOO_USER}" "$(dirname "$val")" 2>/dev/null || true
  fi
done
for key in geoip_database geoip_city_db geoip_country_db; do
  val="$(conf_get "$key" || true)"
  [[ "$val" == /* && ! -e "$val" ]] && warn "${key} = ${val} tidak ada di server ini — salin manual bila dipakai"
done
chown "${ODOO_USER}:${ODOO_USER}" "$ODOO_CONF"
chmod 640 "$ODOO_CONF"
[[ -f "$TOOLKIT_CONF" ]] && sed -i -E "s/^DB=.*/DB=${DB}/" "$TOOLKIT_CONF"

# Paket odoo di-hold di sumber (cegah apt mengganti kode yang sudah di-patch) → sama di sini
if [[ "$MANIFEST_HOLD" == "1" ]]; then
  apt-mark hold odoo >/dev/null 2>&1 && log "Paket odoo di-hold (sama seperti sumber)" || true
fi

# URL dasar
OLD_URL="$(sql_scalar "$DB" "SELECT value FROM ir_config_parameter WHERE key='web.base.url'")"
if [[ -z "${NEW_BASE_URL:-}" && "$OLD_URL" =~ \.odoo\.com|\.odoo\.sh|\.dev\.odoo\.com ]]; then
  NEW_BASE_URL="http://$(host_ip):8069"
  log "web.base.url sumber (${OLD_URL}) milik odoo.com — diganti ke ${NEW_BASE_URL}"
fi
[[ -n "${NEW_BASE_URL:-}" ]] && psql_as_postgres -d "$DB" -qc \
  "UPDATE ir_config_parameter SET value='${NEW_BASE_URL}' WHERE key='web.base.url';"

log "Membersihkan compiled assets lama (bisa beberapa menit pada database besar)..."
psql_as_postgres -d "$DB" -qc \
  "DELETE FROM ir_attachment WHERE url LIKE '/web/assets/%' OR name LIKE 'web.assets_%';" 2>/dev/null || true

mkdir -p /var/log/odoo
chown -R "${ODOO_USER}:${ODOO_USER}" /var/log/odoo "$DATA_DIR" 2>/dev/null || true
# Folder antara home user Odoo dan data_dir (mis. ~/.local, ~/.local/share) ikut jadi milik user Odoo
ODOO_HOME="$(getent passwd "${ODOO_USER}" 2>/dev/null | cut -d: -f6 || true)"
if [[ -n "$ODOO_HOME" && "$DATA_DIR" == "${ODOO_HOME%/}"/* ]]; then
  d="$(dirname "$DATA_DIR")"
  while [[ "$d" == "${ODOO_HOME%/}"/* ]]; do
    chown "${ODOO_USER}:${ODOO_USER}" "$d" 2>/dev/null || true
    d="$(dirname "$d")"
  done
fi
[[ -d "$ADDONS_DEST" ]] && chown -R "${ODOO_USER}:${ODOO_USER}" "$ADDONS_DEST"

if [[ "$NEUTRALIZE" == "1" ]]; then
  log "Netralkan database (email keluar, cron, integrasi dimatikan)..."
  if (cd / && runuser -u "${ODOO_USER}" -- odoo neutralize -c "$ODOO_CONF" -d "$DB" >/dev/null 2>&1); then
    log "Database dinetralkan"
  else
    # Jangan biarkan salinan tetap aktif: matikan minimal cron, mail server & fetchmail
    warn "odoo neutralize gagal — mematikan cron, mail server & fetchmail lewat SQL"
    for q in "UPDATE ir_cron SET active = false" "UPDATE ir_mail_server SET active = false" \
             "UPDATE fetchmail_server SET active = false"; do
      psql_as_postgres -d "$DB" -qc "$q" >/dev/null 2>&1 || true
    done
  fi
fi

if [[ "$APPLY_HARDENING" == "1" ]]; then
  [[ -n "$STAGING" ]] && restore_patch_backups "$STAGING"
  if ! EGRESS_LAN_CIDR="$LAN_CIDR" DB="$DB" "${TOOLKIT_ROOT}/commands/harden.sh" "$DB"; then
    # Jangan biarkan Odoo jalan dengan hardening setengah jadi (mis. tanpa firewall egress)
    odoo_service stop 2>/dev/null || true
    warn_box "Hardening GAGAL — Odoo di server ini dihentikan" \
      "Database SUDAH ter-restore (verifikasi: ${VERIFY_STATE})." \
      "Yang gagal adalah langkah hardening di atas, bukan data." \
      "Setelah diperbaiki: sudo odoo-toolkit harden ${DB} && sudo systemctl start ${ODOO_SERVICE}"
    die "Hardening gagal — data sudah ter-restore, Odoo dihentikan sampai hardening beres"
  fi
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
echo "  Login     : http://$(host_ip):8069/web/login"
echo "  DB        : ${DB}"
echo "  Verifikasi: ${VERIFY_STATE}${FS_STATE:+ | filestore ${FS_STATE}}"
echo "  Conf      : ${ODOO_CONF}"
echo "  Log       : ${ERRLOG}"
