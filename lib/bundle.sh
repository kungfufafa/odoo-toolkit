#!/usr/bin/env bash
# Inventaris server sumber + isi bundle (manifest, config, dump database).
# Dipakai export, migrate, dan inventory supaya ketiganya melihat hal yang sama.
# Butuh lib/common.sh, lib/packages.sh, lib/verify.sh sudah di-source.

_inv_sql() {
  psql_as_postgres -d "$1" -Atqc "$2" 2>/dev/null || true
}

# Uraikan addons_path menjadi JSON berurutan: core / custom (dengan key folder tujuan) / missing.
# Urutan dipertahankan — menentukan modul mana yang menang bila namanya sama.
addons_path_json() {
  python3 -I - "$(conf_get addons_path || true)" "$(core_addons_path)" <<'PY'
import json, os, re, sys
raw, core = sys.argv[1], os.path.realpath(sys.argv[2])
out, seen = [], set()
for p in [x.strip() for x in raw.split(",") if x.strip()]:
    if os.path.realpath(p) == core:
        out.append({"source_path": p, "kind": "core"})
        continue
    if not os.path.isdir(p):
        out.append({"source_path": p, "kind": "missing"})
        continue
    p = p.rstrip("/") or "/"
    base = re.sub(r"[^a-zA-Z0-9._-]", "_", p.strip("/").replace("/", "_")) or "custom"
    key, i = base, 2
    while key in seen:
        key, i = f"{base}_{i}", i + 1
    seen.add(key)
    try:
        modules = sum(1 for d in os.listdir(p) if os.path.isfile(os.path.join(p, d, "__manifest__.py")))
    except OSError:
        modules = -1
    out.append({"source_path": p, "kind": "custom", "key": key, "modules": modules})
print(json.dumps(out))
PY
}

# Baris "key<TAB>source_path<TAB>jumlah_modul" untuk tiap custom addons path
addons_custom_tsv() {
  python3 -I -c '
import json, sys
for e in json.loads(sys.argv[1] or "[]"):
    if e.get("kind") == "custom":
        print("%s\t%s\t%s" % (e["key"], e["source_path"], e.get("modules", "?")))
' "${1:-[]}"
}

egress_is_active() {
  systemctl is-active --quiet odoo-egress-block.service 2>/dev/null && return 0
  command -v nft >/dev/null 2>&1 && nft list table inet odoo_egress >/dev/null 2>&1
}

# source_inventory DB — isi variabel INV_* (semua di-export untuk penulis manifest)
source_inventory() {
  local db="$1" row
  INV_DB="$db"
  INV_DB_BYTES="$(db_size "$db")"
  [[ "$INV_DB_BYTES" =~ ^[0-9]+$ ]] || INV_DB_BYTES=0
  # Data tabel (heap + TOAST) tanpa indeks — indeks tidak ikut ke dump, dibangun ulang saat restore
  INV_TABLE_BYTES="$(_inv_sql "$db" "SELECT coalesce(sum(pg_table_size(c.oid)), 0)::bigint FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')")"
  [[ "$INV_TABLE_BYTES" =~ ^[0-9]+$ ]] || INV_TABLE_BYTES=0
  INV_PG_VERSION="$(psql_as_postgres -Atqc "SHOW server_version" 2>/dev/null | awk '{print $1}')"
  INV_PG_MAJOR="${INV_PG_VERSION%%.*}"
  row="$(psql_as_postgres -At -F '|' -qc "SELECT pg_encoding_to_char(d.encoding), d.datcollate, d.datctype, coalesce(to_jsonb(d)->>'datlocprovider', 'c'), coalesce(to_jsonb(d)->>'daticulocale', to_jsonb(d)->>'datlocale', '') FROM pg_database d WHERE d.datname = '${db}'" 2>/dev/null || true)"
  IFS='|' read -r INV_DB_ENCODING INV_DB_COLLATE INV_DB_CTYPE INV_DB_LOCPROVIDER INV_DB_ICULOCALE <<<"$row"
  INV_ODOO_VERSION="$(odoo_pkg_version)"
  INV_ODOO_HOLD=0
  pkg_on_hold odoo && INV_ODOO_HOLD=1
  INV_FILESTORE="$(detect_filestore "$db" || true)"
  INV_FS_FILES=0
  INV_FS_BYTES=0
  if [[ -n "$INV_FILESTORE" ]]; then
    INV_DATA_DIR="$(dirname "$(dirname "$INV_FILESTORE")")"
    INV_FS_FILES="$(find "$INV_FILESTORE" -type f 2>/dev/null | wc -l)"
    INV_FS_BYTES="$(dir_size_bytes "$INV_FILESTORE")"
    [[ "$INV_FS_BYTES" =~ ^[0-9]+$ ]] || INV_FS_BYTES=0
  else
    INV_DATA_DIR="$(conf_data_dir)"
  fi
  INV_ATT_FILES="$(_inv_sql "$db" "SELECT count(*) FROM ir_attachment WHERE store_fname IS NOT NULL")"
  INV_ATT_DB="$(_inv_sql "$db" "SELECT count(*) FROM ir_attachment WHERE db_datas IS NOT NULL")"
  INV_USERS="$(_inv_sql "$db" "SELECT count(*) FROM res_users WHERE active")"
  INV_MODULES="$(_inv_sql "$db" "SELECT count(*) FROM ir_module_module WHERE state = 'installed'")"
  INV_COMPANIES="$(_inv_sql "$db" "SELECT string_agg(name, ', ' ORDER BY id) FROM (SELECT id, name FROM res_company ORDER BY id LIMIT 5) c")"
  INV_BASE_URL="$(_inv_sql "$db" "SELECT value FROM ir_config_parameter WHERE key = 'web.base.url'")"
  INV_ADDONS_JSON="$(addons_path_json 2>/dev/null || echo '[]')"
  # Role ada di level server PostgreSQL, bukan di dalam database — tidak ikut pg_dump
  INV_OTHER_ROLES="$(psql_as_postgres -Atqc "SELECT string_agg(rolname, ', ' ORDER BY rolname) FROM pg_roles WHERE rolcanlogin AND rolname NOT IN ('postgres', '${ODOO_USER}') AND rolname !~ '^pg_'" 2>/dev/null || true)"
  INV_DEFAULT_ACL="$(_inv_sql "$db" "SELECT string_agg(pg_get_userbyid(defaclrole) || ' → ' || defaclacl::text, '; ') FROM pg_default_acl")"
  INV_WKHTML_PROVIDER="$(wkhtmltopdf_provider || true)"
  INV_WKHTML_VERSION="$(wkhtmltopdf_version || true)"
  INV_EGRESS_ACTIVE=0
  egress_is_active && INV_EGRESS_ACTIVE=1
  INV_LAN_CIDR="$(detect_lan_cidr 2>/dev/null || true)"
  INV_PYTHON="$(python3 -c 'import platform; print(platform.python_version())' 2>/dev/null || true)"
  INV_OS="$(. /etc/os-release 2>/dev/null && echo "${ID:-?} ${VERSION_ID:-?}")"
  INV_HOST_IPS="$(hostname -I 2>/dev/null | xargs || true)"
  INV_DUMP_COMPRESS="$(dump_compress_method)"
  export INV_TABLE_BYTES INV_OTHER_ROLES INV_DEFAULT_ACL
  export INV_DB INV_DB_BYTES INV_PG_VERSION INV_PG_MAJOR INV_DB_ENCODING INV_DB_COLLATE INV_DB_CTYPE \
    INV_DB_LOCPROVIDER INV_DB_ICULOCALE INV_ODOO_VERSION INV_ODOO_HOLD INV_FILESTORE INV_FS_FILES \
    INV_FS_BYTES INV_DATA_DIR INV_ATT_FILES INV_ATT_DB INV_USERS INV_MODULES INV_COMPANIES INV_BASE_URL \
    INV_ADDONS_JSON INV_WKHTML_PROVIDER INV_WKHTML_VERSION INV_EGRESS_ACTIVE INV_LAN_CIDR INV_PYTHON \
    INV_OS INV_HOST_IPS INV_DUMP_COMPRESS
}

# Perkiraan ukuran dump terkompresi: 25% dari data tabel (indeks tidak ikut dump; pada database
# Odoo nyata dump zstd teramati ~10% dari data tabel, jadi ini masih longgar). Bila ukuran data
# tabel tidak terbaca, pakai sepertiga ukuran database di disk.
estimate_dump_bytes() {
  if (( ${INV_TABLE_BYTES:-0} > 0 )); then
    echo $(( INV_TABLE_BYTES / 4 ))
  else
    echo $(( ${INV_DB_BYTES:-0} / 3 ))
  fi
}

# Ruang untuk database hasil restore: ukuran di sumber + 10% (file sementara pembuatan indeks).
# Hasil restore biasanya lebih kecil dari sumber karena tanpa bloat.
estimate_restore_bytes() {
  echo $(( ${INV_DB_BYTES:-0} * 11 / 10 ))
}

# Berhenti bila database punya lampiran berbasis file tetapi filestore-nya tidak ketemu/kosong.
# Tanpa ini, export "berhasil" tetapi semua attachment hilang di server baru.
filestore_guard() {
  local att="${INV_ATT_FILES:-0}"
  [[ "$att" =~ ^[0-9]+$ ]] || att=0
  (( att > 0 )) || return 0
  if [[ -n "${INV_FILESTORE:-}" ]] && (( ${INV_FS_FILES:-0} > 0 )); then
    return 0
  fi
  warn_box "Filestore tidak ditemukan / kosong" \
    "Database '${INV_DB}' punya ${att} lampiran yang disimpan sebagai file," \
    "tetapi folder filestore-nya ${INV_FILESTORE:+kosong: ${INV_FILESTORE}}${INV_FILESTORE:-tidak ada di $(conf_data_dir)/filestore/${INV_DB}}." \
    "Tanpa filestore, semua attachment (PDF, gambar, logo) hilang di server baru." \
    "Set lokasi yang benar:  DATA_DIR=/path/data_dir odoo-toolkit ..."
  [[ "$FORCE" == "1" ]] && { warn "--force: lanjut TANPA filestore"; return 0; }
  die "Filestore wajib ada (atau --force untuk lanjut tanpa attachment)"
}

# bundle_copy_config STAGING
bundle_copy_config() {
  local staging="$1"
  mkdir -p "${staging}/config"
  [[ -f "$ODOO_CONF" ]] && cp -a "$ODOO_CONF" "${staging}/config/odoo.conf"
  [[ -f "${TOOLKIT_CONF}" ]] && cp -a "${TOOLKIT_CONF}" "${staging}/config/toolkit.conf"
  [[ -f /etc/odoo/migrate.conf ]] && cp -a /etc/odoo/migrate.conf "${staging}/config/migrate.conf"
  [[ -f "${WHITELIST_FILE}" ]] && cp -a "${WHITELIST_FILE}" "${staging}/config/egress-whitelist.conf"
  return 0
}

# File asli (.bak) sebelum patch hardening. Kode yang sudah di-patch ikut lewat paket Odoo;
# cadangan aslinya dibawa terpisah supaya `harden` di server baru tetap bisa di-revert.
OTK_PATCH_BACKUPS=(
  "/usr/lib/python3/dist-packages/odoo/addons/mail/models/update.py.pre-offline.bak"
  "/usr/lib/python3/dist-packages/odoo/addons/web_enterprise/static/src/webclient/home_menu/enterprise_subscription_service.js.pre-archive.bak"
)

# bundle_copy_patches STAGING
bundle_copy_patches() {
  local staging="$1" p
  mkdir -p "${staging}/patches"
  for p in "${OTK_PATCH_BACKUPS[@]}"; do
    [[ -f "$p" ]] && cp -a "$p" "${staging}/patches/$(basename "$p")"
  done
  return 0
}

# restore_patch_backups STAGING — taruh .bak di lokasi aslinya bila belum ada di server ini
restore_patch_backups() {
  local staging="$1" p src
  [[ -d "${staging}/patches" ]] || return 0
  for p in "${OTK_PATCH_BACKUPS[@]}"; do
    src="${staging}/patches/$(basename "$p")"
    [[ -f "$src" && ! -e "$p" && -d "$(dirname "$p")" ]] || continue
    cp "$src" "$p" && chmod 0644 "$p"
  done
  return 0
}

# bundle_write_manifest STAGING LAYOUT
# LAYOUT: archive (filestore/addons berupa .tar.zst) | dir (folder apa adanya, hasil rsync)
bundle_write_manifest() {
  local staging="$1" layout="${2:-archive}"
  BUNDLE_LAYOUT="$layout" BUNDLE_FORMAT="$BUNDLE_FORMAT" EXPORT_TOOLKIT_VERSION="$(toolkit_version)" \
  EXPORT_INSTALL_DIR="$INSTALL_DIR" EXPORT_ODOO_CONF="$ODOO_CONF" EXPORT_DBFILTER="$(conf_get dbfilter || true)" \
  python3 -I - "$staging" <<'PY'
import datetime, json, os, socket, sys
staging = sys.argv[1]
env = os.environ.get

def num(name):
    try:
        return int(env(name, "0") or 0)
    except ValueError:
        return 0

addons = json.loads(env("INV_ADDONS_JSON", "[]") or "[]")
packages = sorted(f for f in os.listdir(os.path.join(staging, "packages"))
                  if f.endswith(".deb")) if os.path.isdir(os.path.join(staging, "packages")) else []
has_fs = any(os.path.exists(os.path.join(staging, n))
             for n in ("filestore", "filestore.tar.zst", "filestore.tar.gz")) or bool(env("INV_FILESTORE"))
manifest = {
    "format": env("BUNDLE_FORMAT", "odoo-toolkit-v1"),
    "layout": env("BUNDLE_LAYOUT", "archive"),
    "toolkit_version": env("EXPORT_TOOLKIT_VERSION", "0.0.0"),
    "created_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "hostname": socket.gethostname(),
    "host_ips": (env("INV_HOST_IPS", "") or "").split(),
    "os": env("INV_OS", ""),
    "python_version": env("INV_PYTHON", ""),
    "database": env("INV_DB", ""),
    "database_bytes": num("INV_DB_BYTES"),
    "odoo_package_version": env("INV_ODOO_VERSION", "unknown"),
    "odoo_package_hold": env("INV_ODOO_HOLD") == "1",
    "pg_version": env("INV_PG_VERSION", ""),
    "db_encoding": env("INV_DB_ENCODING", ""),
    "db_collate": env("INV_DB_COLLATE", ""),
    "db_ctype": env("INV_DB_CTYPE", ""),
    "db_locale_provider": env("INV_DB_LOCPROVIDER", ""),
    "db_icu_locale": env("INV_DB_ICULOCALE", ""),
    "dump_compress": env("INV_DUMP_COMPRESS", "gzip"),
    "filestore_included": has_fs,
    "filestore_files": num("INV_FS_FILES"),
    "filestore_bytes": num("INV_FS_BYTES"),
    "attachments_in_filestore": num("INV_ATT_FILES"),
    "data_dir": env("INV_DATA_DIR", ""),
    "dbfilter": env("EXPORT_DBFILTER", ""),
    "base_url": env("INV_BASE_URL", ""),
    "install_dir": env("EXPORT_INSTALL_DIR", "/opt/odoo-toolkit"),
    "odoo_conf": env("EXPORT_ODOO_CONF", "/etc/odoo/odoo.conf"),
    "addons_path": addons,
    "custom_addons": [{"key": a["key"], "source_path": a["source_path"]}
                      for a in addons if a.get("kind") == "custom"],
    "packages": packages,
    "wkhtmltopdf": {"provider": env("INV_WKHTML_PROVIDER", ""), "version": env("INV_WKHTML_VERSION", "")},
    "egress": {"active": env("INV_EGRESS_ACTIVE") == "1", "lan_cidr": env("INV_LAN_CIDR", "")},
    "verify": os.path.isfile(os.path.join(staging, "verify.tsv")),
}
with open(os.path.join(staging, "manifest.json"), "w") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")
PY
}

# bundle_dump_db DB STAGING [FOLDER_FILESTORE]
# Menulis STAGING/database.dump (format custom → bisa pg_restore paralel) dan, kecuali VERIFY=0,
# STAGING/verify.tsv + filestore-missing.txt dari SNAPSHOT YANG SAMA dengan dump. Odoo tidak
# perlu dimatikan: dump dan angka verifikasi konsisten ke satu titik waktu.
bundle_dump_db() {
  local db="$1" staging="$2" filestore="${3:-}"
  local tmp snap="" vpid="" prog="" rc=0 t0=$SECONDS
  tmp="$(mktemp -d "${staging}/.dump.XXXXXX")"
  if [[ "${VERIFY:-1}" != "0" ]]; then
    if snapshot_open "$db" "$tmp"; then
      snap="$SNAP_ID"
    else
      warn "Snapshot database tidak bisa dibuka — lanjut tanpa data verifikasi"
    fi
  fi
  if [[ -n "$snap" ]]; then
    ( verify_collect "$db" "$snap" > "${tmp}/verify.tsv" 2> "${tmp}/verify.err" ) &
    vpid=$!
  fi
  log "pg_dump ${db} ($(human_bytes "$(db_size "$db")") di disk, kompresi $(dump_compress_method))..."
  progress_watch "${staging}/database.dump" "database.dump" 60 &
  prog=$!
  pg_dump_as_postgres "$db" "${staging}/database.dump" "$snap" || rc=$?
  kill "$prog" 2>/dev/null || true
  wait "$prog" 2>/dev/null || true
  if [[ "$rc" -ne 0 ]]; then
    if [[ -n "$vpid" ]]; then
      kill "$vpid" 2>/dev/null || true
      wait "$vpid" 2>/dev/null || true
    fi
    snapshot_close
    rm -rf "$tmp"
    warn "pg_dump gagal (kode ${rc})"
    return "$rc"
  fi
  log "pg_dump selesai: $(human_bytes "$(stat -c %s "${staging}/database.dump")") dalam $(fmt_duration $(( SECONDS - t0 )))"
  if [[ -n "$vpid" ]]; then
    log "Menghitung data verifikasi sumber (jumlah baris tiap tabel + sidik jari)..."
    if wait "$vpid" && [[ -s "${tmp}/verify.tsv" ]]; then
      mv "${tmp}/verify.tsv" "${staging}/verify.tsv"
      log "Data verifikasi: $(grep -c '^t:' "${staging}/verify.tsv") tabel"
      if [[ -n "$filestore" && -d "$filestore" ]]; then
        verify_filestore_missing "$db" "$filestore" "$snap" > "${staging}/filestore-missing.txt" 2>/dev/null || \
          rm -f "${staging}/filestore-missing.txt"
      fi
    else
      warn "Hitung-verifikasi sumber gagal — lanjut tanpa data verifikasi: $(tail -n 2 "${tmp}/verify.err" 2>/dev/null | tr '\n' ' ')"
    fi
  fi
  snapshot_close
  rm -rf "$tmp"
  return 0
}

# Cetak inventaris (dipakai `inventory` dan rencana `migrate`)
print_inventory() {
  local key path mods
  echo "  Database      : ${INV_DB} — $(human_bytes "${INV_DB_BYTES:-0}") | PostgreSQL ${INV_PG_VERSION:-?} | ${INV_DB_ENCODING:-?} ${INV_DB_COLLATE:-?}"
  if (( ${INV_TABLE_BYTES:-0} > 0 && ${INV_DB_BYTES:-0} > INV_TABLE_BYTES )); then
    echo "                  data tabel $(human_bytes "$INV_TABLE_BYTES") + indeks ~$(human_bytes $(( INV_DB_BYTES - INV_TABLE_BYTES )))"
  fi
  echo "  Isi           : ${INV_MODULES:-?} modul terinstal, ${INV_USERS:-?} user aktif — ${INV_COMPANIES:-?}"
  echo "  Odoo          : ${INV_ODOO_VERSION}$([[ "${INV_ODOO_HOLD}" == 1 ]] && echo ' (hold)') | Python ${INV_PYTHON:-?} | ${INV_OS:-?}"
  if [[ -n "${INV_FILESTORE}" ]]; then
    echo "  Filestore     : ${INV_FILESTORE} — ${INV_FS_FILES} file, $(human_bytes "${INV_FS_BYTES:-0}") (${INV_ATT_FILES:-?} lampiran di DB)"
  else
    echo "  Filestore     : TIDAK DITEMUKAN (${INV_ATT_FILES:-?} lampiran di DB)"
  fi
  if [[ "${INV_ATT_DB:-0}" =~ ^[0-9]+$ ]] && (( INV_ATT_DB > 0 )); then
    echo "                  + ${INV_ATT_DB} lampiran tersimpan di dalam database (ikut dump)"
  fi
  local any=0
  while IFS=$'\t' read -r key path mods; do
    [[ -n "$key" ]] || continue
    echo "  Custom addons : ${path} (${mods} modul)"
    any=1
  done < <(addons_custom_tsv "${INV_ADDONS_JSON:-[]}")
  [[ "$any" == 1 ]] || echo "  Custom addons : (tidak ada)"
  echo "  wkhtmltopdf   : ${INV_WKHTML_VERSION:-tidak terpasang}${INV_WKHTML_PROVIDER:+ [${INV_WKHTML_PROVIDER}]}"
  echo "  Egress block  : $([[ "${INV_EGRESS_ACTIVE}" == 1 ]] && echo "aktif (LAN ${INV_LAN_CIDR:-?})" || echo 'tidak aktif')"
  echo "  web.base.url  : ${INV_BASE_URL:-?}"
}
