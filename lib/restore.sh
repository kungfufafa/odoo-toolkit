#!/usr/bin/env bash
# Helper restore: pre-check & laporan pasca-restore. Di-source oleh commands/import.sh.
# Butuh lib/common.sh sudah di-source.

ODOO_ZIP_PY="${TOOLKIT_ROOT}/lib/odoo_zip.py"

odoo_zip() {
  (cd / && python3 -I "$ODOO_ZIP_PY" "$@")
}

pg_data_dir() {
  psql_as_postgres -Atqc "SHOW data_directory" 2>/dev/null || echo /var/lib/postgresql
}

pg_server_version() {
  psql_as_postgres -Atqc "SHOW server_version" 2>/dev/null | awk '{print $1}'
}

ensure_pg_role() {
  local role="$1"
  if ! psql_as_postgres -Atqc "SELECT 1 FROM pg_roles WHERE rolname='${role}'" | grep -q 1; then
    log "Membuat role PostgreSQL '${role}'"
    psql_as_postgres -qc "CREATE ROLE \"${role}\" LOGIN CREATEDB"
  fi
}

# Jalankan psql sebagai ODOO_USER (peer auth) supaya semua objek dimiliki user Odoo
psql_as_odoo() {
  (cd / && runuser -u "${ODOO_USER}" -- psql -X -p "$(db_port)" "$@")
}

# Extension non-trusted harus dibuat superuser sebelum dump dijalankan sebagai user Odoo.
# Input: baris "nama<TAB>schema"
precreate_extensions() {
  local db="$1" ext schema trusted avail
  while IFS=$'\t' read -r ext schema; do
    [[ -n "$ext" ]] || continue
    avail="$(psql_as_postgres -Atqc "SELECT count(*) FROM pg_available_extensions WHERE name='${ext}'" 2>/dev/null || echo 0)"
    if [[ "$avail" == "0" ]]; then
      warn "Extension '${ext}' tidak tersedia di PostgreSQL server ini — pasang paketnya bila dibutuhkan"
      continue
    fi
    trusted="$(psql_as_postgres -Atqc "SELECT bool_or(trusted) FROM pg_available_extension_versions WHERE name='${ext}'" 2>/dev/null || echo f)"
    if [[ "$trusted" == "t" ]]; then
      continue  # owner database boleh membuatnya sendiri
    fi
    log "Extension '${ext}' butuh superuser — dibuat lebih dulu"
    if [[ "$schema" != "public" ]]; then
      psql_as_postgres -d "$db" -qc "CREATE SCHEMA IF NOT EXISTS \"${schema}\" AUTHORIZATION \"${ODOO_USER}\""
    fi
    psql_as_postgres -d "$db" -qc "CREATE EXTENSION IF NOT EXISTS \"${ext}\" WITH SCHEMA \"${schema}\""
  done
}

# Ringkas log error restore: abaikan pesan yang wajar, tampilkan yang penting
summarize_restore_errors() {
  local errlog="$1" total important
  [[ -s "$errlog" ]] || { log "Restore SQL bersih (tanpa error)"; return 0; }
  total="$(grep -c 'ERROR' "$errlog" || true)"
  important="$(grep 'ERROR' "$errlog" | grep -v -E \
    'already exists|must be owner of (extension|schema)|role "[^"]+" does not exist|permission denied to (set role|change owner)|must be member of role' || true)"
  if [[ -z "$important" ]]; then
    log "Restore SQL: ${total} pesan error wajar diabaikan (objek sudah ada / owner) — log: ${errlog}"
    return 0
  fi
  local -a lines=()
  mapfile -t lines < <(head -n 5 <<<"$important" | cut -c1-120)
  warn_box "Restore SQL: $(wc -l <<<"$important") error yang perlu dicek (total ${total})" \
    "${lines[@]}" \
    "Log lengkap: ${errlog}"
}

# Nama database usulan dari nama file backup
suggest_db_name() {
  local base
  base="$(basename "$1")"
  base="${base%.*}"
  base="$(tr '[:upper:]' '[:lower:]' <<<"$base" | sed -E 's/[^a-z0-9_]+/_/g; s/^_+//; s/_+$//')"
  [[ "$base" =~ ^[a-z0-9] ]] || base="odoo_${base}"
  echo "${base:0:50}"
}

# Modul terinstal di DB yang kodenya tidak ditemukan di addons_path
# Modul yang diimpor lewat antarmuka (Odoo Studio: studio_customization, Import Module)
# tersimpan di database dan memang tidak punya kode di disk — juga di server sumber.
# to_jsonb dipakai karena kolom "imported" hanya ada bila base_import_module terpasang.
_MODULE_IN_DB="(coalesce((to_jsonb(m)->>'imported')::boolean, false) OR m.name = 'studio_customization')"

imported_modules() {
  local db="$1"
  psql_as_postgres -d "$db" -Atqc \
    "SELECT m.name FROM ir_module_module m WHERE m.state IN ('installed','to upgrade','to install') AND ${_MODULE_IN_DB} ORDER BY m.name" 2>/dev/null || true
}

missing_modules() {
  local db="$1" addons="$2"
  psql_as_postgres -d "$db" -Atqc \
    "SELECT m.name FROM ir_module_module m WHERE m.state IN ('installed','to upgrade','to install') AND NOT ${_MODULE_IN_DB} ORDER BY m.name" 2>/dev/null | \
  python3 -I -c '
import os, sys
paths = [p.strip() for p in sys.argv[1].split(",") if p.strip()]
for name in sys.stdin.read().split():
    if not any(os.path.isfile(os.path.join(p, name, "__manifest__.py")) for p in paths):
        print(name)
' "$addons"
}

sql_scalar() {
  local db="$1" q="$2"
  psql_as_postgres -d "$db" -Atqc "$q" 2>/dev/null || true
}

table_exists() {
  [[ "$(sql_scalar "$1" "SELECT to_regclass('public.$2') IS NOT NULL")" == "t" ]]
}

# Laporan akhir: identitas DB, modul hilang, filestore, login
post_restore_report() {
  local db="$1" addons="$2" filestore="$3" old_url="${4:-}"
  local companies n_comp last_act admin missing n_missing att files

  echo
  log "=== Ringkasan database '${db}' ==="
  companies="$(sql_scalar "$db" "SELECT name FROM res_company ORDER BY id LIMIT 5")"
  n_comp="$(sql_scalar "$db" "SELECT count(*) FROM res_company")"
  echo "  Perusahaan (${n_comp:-?}):"
  sed 's/^/    - /' <<<"${companies:-?}"
  (( ${n_comp:-0} > 5 )) && echo "    ... dan $(( n_comp - 5 )) lainnya"
  [[ -n "$old_url" ]] && echo "  URL sumber : ${old_url}"
  if table_exists "$db" mail_message; then
    last_act="$(sql_scalar "$db" "SELECT to_char(max(create_date),'YYYY-MM-DD HH24:MI') FROM mail_message")"
    echo "  Aktivitas terakhir: ${last_act:-?}"
  fi
  admin="$(sql_scalar "$db" "SELECT login FROM res_users WHERE id=2")"
  echo "  Login admin: ${admin:-?}"
  echo "  → Pastikan ini database yang dimaksud (cek nama perusahaan di atas)."

  local in_db
  in_db="$(imported_modules "$db" | paste -sd' ')"
  [[ -n "$in_db" ]] && log "Modul Studio/impor (tersimpan di database, tanpa kode di disk — normal): ${in_db}"
  missing="$(missing_modules "$db" "$addons")"
  if [[ -n "$missing" ]]; then
    n_missing="$(wc -l <<<"$missing")"
    local -a lines=()
    mapfile -t lines < <(head -n 15 <<<"$missing" | paste -sd' ' | fold -s -w 90)
    (( n_missing > 15 )) && lines+=("... dan $(( n_missing - 15 )) lainnya")
    warn_box "${n_missing} modul terinstal tetapi kodenya tidak ada di addons_path" \
      "${lines[@]}" \
      "Fitur/menu modul ini tidak jalan dan beberapa tampilan bisa error." \
      "Salin kode addons custom ke ${INSTALL_DIR}/custom-addons, tambahkan ke" \
      "addons_path di ${ODOO_CONF}, lalu restart Odoo."
    printf '%s\n' "$missing" > "${RESTORE_LOG_DIR}/missing-modules-${db}.txt"
    log "Daftar lengkap: ${RESTORE_LOG_DIR}/missing-modules-${db}.txt"
  else
    log "Semua modul terinstal tersedia di addons_path"
  fi

  att="$(sql_scalar "$db" "SELECT count(*) FROM ir_attachment WHERE store_fname IS NOT NULL")"
  files="$(find "$filestore" -type f 2>/dev/null | wc -l)"
  if (( ${att:-0} > 0 && files == 0 )); then
    warn_box "Filestore kosong" \
      "${att} lampiran di database merujuk ke file, tetapi ${filestore} kosong." \
      "Gambar produk, PDF, logo, dan attachment tidak akan tampil." \
      "Minta backup yang menyertakan filestore lalu salin ke ${filestore}"
  elif (( ${att:-0} > 0 && files * 10 < att * 9 )); then
    warn "Filestore tidak lengkap: ${files} file untuk ${att} lampiran"
  else
    log "Filestore: ${files} file (${att:-0} lampiran)"
  fi
}

# ---------------------------------------------------------------- restore dump (bundle)
# Jumlah job paralel pg_restore: RESTORE_JOBS, atau jumlah CPU (maks 8)
restore_jobs() {
  local n="${RESTORE_JOBS:-}"
  if [[ ! "$n" =~ ^[0-9]+$ ]] || (( n < 1 )); then
    n="$(nproc 2>/dev/null || echo 2)"
    (( n > 8 )) && n=8
  fi
  echo "$n"
}

_locale_norm() {
  tr '[:upper:]' '[:lower:]' | sed 's/utf-8/utf8/'
}

locale_available() {
  local want="$1"
  case "$want" in
    ""|C|POSIX|C.UTF-8|C.utf8) return 0 ;;
  esac
  locale -a 2>/dev/null | _locale_norm | grep -qxF "$(printf '%s' "$want" | _locale_norm)"
}

# Pastikan locale OS tersedia (dibuat bila belum ada) supaya database bisa memakai collation
# yang sama dengan sumber — urutan sort & perbandingan teks jadi identik.
ensure_locale() {
  local loc="$1" esc i
  locale_available "$loc" && return 0
  [[ "${EUID}" -eq 0 ]] || return 1
  command -v locale-gen >/dev/null 2>&1 || return 1
  log "Locale '${loc}' belum ada di server ini — membuatnya (locale-gen)"
  esc="${loc//./\\.}"
  if [[ -f /etc/locale.gen ]] && grep -qE "^#? *${esc}( |\$)" /etc/locale.gen; then
    sed -i -E "s/^# *(${esc}( |\$))/\\1/" /etc/locale.gen
    locale-gen >/dev/null 2>&1 || true
  else
    locale-gen "$loc" >/dev/null 2>&1 || true
  fi
  locale_available "$loc" || return 1
  # Postmaster yang sudah jalan belum mengenal locale baru
  systemctl restart postgresql >/dev/null 2>&1 || true
  for ((i = 0; i < 30; i++)); do
    psql_as_postgres -Atqc 'SELECT 1' >/dev/null 2>&1 && break
    sleep 1
  done
  return 0
}

# create_database DB
# Encoding/collation disamakan dengan sumber (MANIFEST_DB_*); bila locale sumber tidak bisa
# disediakan, pakai bawaan cluster dan beri peringatan jelas.
create_database() {
  local db="$1" enc="${MANIFEST_DB_ENCODING:-}" collate="${MANIFEST_DB_COLLATE:-}" ctype="${MANIFEST_DB_CTYPE:-}"
  local major err
  local -a args=(createdb -p "$(db_port)" -O "$ODOO_USER" -T template0 -E "${enc:-UTF8}")
  local -a loc=()
  if [[ -n "$collate" && -n "$ctype" ]] && ensure_locale "$collate" && ensure_locale "$ctype"; then
    loc=("--lc-collate=${collate}" "--lc-ctype=${ctype}")
    major="$(pg_server_version)"
    major="${major%%.*}"
    if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 15 )); then
      if [[ "${MANIFEST_DB_LOCPROVIDER:-c}" == "i" && -n "${MANIFEST_DB_ICULOCALE:-}" ]]; then
        loc+=("--locale-provider=icu" "--icu-locale=${MANIFEST_DB_ICULOCALE}")
      elif [[ "${MANIFEST_DB_LOCPROVIDER:-c}" == "c" ]]; then
        loc+=("--locale-provider=libc")
      fi
    fi
  fi
  if ((${#loc[@]})); then
    if err="$(as_postgres "${args[@]}" "${loc[@]}" "$db" 2>&1)"; then
      log "Database '${db}' dibuat dengan locale sumber (${collate})"
      return 0
    fi
    warn "createdb dengan locale sumber gagal: $(tail -n 1 <<<"$err")"
  fi
  if [[ -n "$collate" ]]; then
    warn_box "Locale database sumber (${collate}) tidak tersedia di server ini" \
      "Database dibuat dengan locale bawaan cluster. Data tetap utuh, tetapi urutan" \
      "sort teks (nama, kode) bisa sedikit berbeda dari server lama."
  fi
  as_postgres "${args[@]}" "$db"
}

# Extension di dalam dump (format custom): baris "nama<TAB>schema"
dump_extensions() {
  local dump="$1"
  as_postgres pg_restore --section=pre-data -f - "$dump" 2>/dev/null | \
    sed -nE 's/^CREATE EXTENSION (IF NOT EXISTS )?"?([A-Za-z0-9_-]+)"? WITH SCHEMA "?([A-Za-z0-9_]+)"?;.*/\2\t\3/p'
}

# Opsi sesi untuk pg_restore. Pembuatan indeks adalah bagian terlama restore dan jauh lebih
# cepat dengan maintenance_work_mem besar (bawaan PostgreSQL hanya 64 MB): seperempat RAM
# dibagi rata antar job, maksimum 1 GB per job. synchronous_commit=off aman di sini karena
# restore yang terputus memang diulang dari awal.
restore_pgoptions() {
  local jobs="${1:-1}" mem_kb mwm
  mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
  [[ "$mem_kb" =~ ^[0-9]+$ ]] || mem_kb=0
  (( jobs >= 1 )) || jobs=1
  mwm=$(( mem_kb / 1024 / (jobs * 4) ))
  (( mwm < 64 )) && mwm=64
  (( mwm > 1024 )) && mwm=1024
  echo "-c maintenance_work_mem=${mwm}MB -c synchronous_commit=off"
}

# restore_dump DB DUMP ERRLOG — pg_restore paralel; mengembalikan kode keluar pg_restore
restore_dump() {
  local db="$1" dump="$2" errlog="$3" jobs opts rc=0
  jobs="$(restore_jobs)"
  opts="$(restore_pgoptions "$jobs")"
  log "pg_restore: ${jobs} job paralel (atur dengan RESTORE_JOBS)${opts:+, ${opts//-c /}}"
  as_postgres env "PGOPTIONS=${opts}" pg_restore -p "$(db_port)" -d "$db" --no-owner --role="$ODOO_USER" \
    -j "$jobs" "$dump" 2>"$errlog" || rc=$?
  return "$rc"
}
