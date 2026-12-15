#!/usr/bin/env bash
# Uji integrasi PostgreSQL (tanpa root, tidak menyentuh cluster sistem):
# membuat cluster sementara milik user ini, lalu menguji dump dari snapshot, restore paralel,
# verifikasi jumlah baris / sidik jari, dan cek kelengkapan filestore.
# Dilewati (exit 0) bila initdb tidak tersedia.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

PGBIN="$(find /usr/lib/postgresql -maxdepth 2 -type d -name bin 2>/dev/null | sort -V | tail -1)"
if [[ -z "$PGBIN" || ! -x "${PGBIN}/initdb" ]]; then
  echo "  SKIP: initdb tidak ada — uji PostgreSQL dilewati"
  exit 0
fi
if [[ "${EUID}" -eq 0 ]]; then
  echo "  SKIP: jalankan sebagai user biasa (initdb menolak root)"
  exit 0
fi

MEM_MB="$(awk '/^MemAvailable:/ {printf "%d", $2 / 1024; exit}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ "$MEM_MB" =~ ^[0-9]+$ ]] && (( MEM_MB < 700 )) && [[ "${OTK_TEST_FORCE:-0}" != "1" ]]; then
  echo "  SKIP: RAM tersedia hanya ${MEM_MB} MB — uji PostgreSQL dilewati agar server tidak terbebani (OTK_TEST_FORCE=1 untuk memaksa)"
  exit 0
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/otk-pg.XXXXXX")"
# Folder socket harus pendek (batas path unix socket ~107 karakter)
SOCK="$(mktemp -d /tmp/otk-sock.XXXXXX)"
PORT=$(( 20000 + RANDOM % 20000 ))
cleanup() {
  "${PGBIN}/pg_ctl" -D "${T}/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$T" "$SOCK"
}
trap cleanup EXIT

"${PGBIN}/initdb" -D "${T}/data" -U postgres -A trust --locale=C.UTF-8 -E UTF8 >/dev/null
"${PGBIN}/pg_ctl" -D "${T}/data" -w -l "${T}/pg.log" \
  -o "-p ${PORT} -k ${SOCK} -c listen_addresses='' -c shared_buffers=16MB -c max_connections=20 -c fsync=off" \
  start >/dev/null || { tail -n 5 "${T}/pg.log"; exit 1; }

export PATH="${PGBIN}:${PATH}"
export OTK_PG_DIRECT=1 PGHOST="$SOCK" PGUSER=postgres
export ODOO_USER=otk_odoo TOOLKIT_CONF="${T}/none.conf"
export ODOO_CONF="${T}/odoo.conf"
printf '[options]\ndb_port = %s\n' "$PORT" > "$ODOO_CONF"

# shellcheck source=../lib/common.sh
source "${ROOT}/lib/common.sh"
# shellcheck source=../lib/packages.sh
source "${ROOT}/lib/packages.sh"
# shellcheck source=../lib/verify.sh
source "${ROOT}/lib/verify.sh"
# shellcheck source=../lib/bundle.sh
source "${ROOT}/lib/bundle.sh"
# shellcheck source=../lib/restore.sh
source "${ROOT}/lib/restore.sh"
load_config

echo "=== PostgreSQL $(pg_server_version) sementara (port ${PORT}) ==="
ensure_pg_role "$ODOO_USER" >/dev/null
MANIFEST_DB_ENCODING=UTF8 MANIFEST_DB_COLLATE=C.UTF-8 MANIFEST_DB_CTYPE=C.UTF-8 create_database src_db >/dev/null
psql_as_postgres -q -d src_db -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
SET ROLE otk_odoo;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;
CREATE TABLE res_company (id serial PRIMARY KEY, name text);
CREATE TABLE res_users (id serial PRIMARY KEY, login text, password text, active boolean DEFAULT true);
CREATE TABLE res_partner (id serial PRIMARY KEY, name text);
CREATE TABLE ir_module_module (id serial PRIMARY KEY, name text, state text, latest_version text);
CREATE TABLE ir_config_parameter (id serial PRIMARY KEY, key text, value text);
CREATE TABLE ir_attachment (id serial PRIMARY KEY, name text, store_fname text, file_size int, db_datas bytea, url text);
CREATE TABLE account_move_line (id serial PRIMARY KEY, debit numeric, credit numeric);
CREATE TABLE stock_quant (id serial PRIMARY KEY, quantity double precision);
CREATE TABLE "Tabel Aneh" (id int);
INSERT INTO res_company (name) VALUES ('PT Contoh');
INSERT INTO res_users (login, password) SELECT 'user' || g, md5(g::text) FROM generate_series(1, 50) g;
INSERT INTO res_partner (name) SELECT 'Mitra ' || g FROM generate_series(1, 2000) g;
INSERT INTO ir_module_module (name, state, latest_version) VALUES ('base', 'installed', '16.0.1.3'), ('sale', 'installed', '16.0.1.2'), ('crm', 'uninstalled', NULL);
INSERT INTO ir_config_parameter (key, value) VALUES ('web.base.url', 'http://lama:8069');
INSERT INTO ir_attachment (name, store_fname, file_size) VALUES ('a.pdf', 'aa/aa11', 4), ('b.png', 'bb/bb22', 4), ('hilang.pdf', 'cc/cc33', 9);
INSERT INTO ir_attachment (name, db_datas) VALUES ('di-db', 'x');
INSERT INTO account_move_line (debit, credit) SELECT g * 1.25, g * 0.75 FROM generate_series(1, 5000) g;
INSERT INTO stock_quant (quantity) SELECT g / 3.0 FROM generate_series(1, 1000) g;
SQL

FS="${T}/data_dir/filestore/src_db"
mkdir -p "${FS}/aa" "${FS}/bb"
printf 'data' > "${FS}/aa/aa11"
printf 'data' > "${FS}/bb/bb22"   # cc/cc33 sengaja tidak ada: sudah hilang di "sumber"

echo "=== Snapshot: data verifikasi konsisten walau ada tulis baru ==="
mkdir -p "${T}/snap"
if snapshot_open src_db "${T}/snap"; then ok "snapshot_open (${SNAP_ID})"; else bad "snapshot_open"; fi
psql_as_postgres -q -d src_db -c "INSERT INTO res_partner (name) VALUES ('setelah snapshot')" >/dev/null
IN_SNAP="$(verify_collect src_db "$SNAP_ID" | awk -F'\t' '$1 == "t:res_partner" {print $2}')"
LIVE="$(verify_collect src_db | awk -F'\t' '$1 == "t:res_partner" {print $2}')"
check "hitungan di dalam snapshot = 2000" test "$IN_SNAP" = 2000
check "hitungan live = 2001" test "$LIVE" = 2001
snapshot_close
check "snapshot_close membersihkan proses" test -z "$SNAP_PID"
stderr_alive() { [[ "$( { echo masih-hidup >&2; } 2>&1 )" == "masih-hidup" ]]; }
check "stderr tetap hidup setelah snapshot_close" stderr_alive

echo "=== Dump + data verifikasi dari satu snapshot ==="
ST="${T}/staging"
mkdir -p "$ST"
# Penulis paralel: Odoo "masih dipakai" selama dump berjalan
( while :; do psql -X -q -p "$PORT" -d src_db -c "INSERT INTO res_partner (name) VALUES ('tulis paralel')" >/dev/null 2>&1 || break; done ) &
WRITER=$!
sleep 0.3
bundle_dump_db src_db "$ST" "$FS" >/dev/null 2>&1 && ok "bundle_dump_db (dengan penulis paralel)" || bad "bundle_dump_db"
sleep 0.3
kill "$WRITER" 2>/dev/null || true
wait "$WRITER" 2>/dev/null || true
check "database.dump format custom" bash -c "head -c 5 '${ST}/database.dump' | grep -q PGDMP"
check "verify.tsv ada" test -s "${ST}/verify.tsv"
check "verify: tabel dengan nama aneh ikut" grep -q $'^t:Tabel Aneh\t0$' "${ST}/verify.tsv"
check "verify: sidik jari user" grep -q '^fp:user_login_password' "${ST}/verify.tsv"
check "verify: sidik jari jurnal" grep -q $'^fp:journal_item_debit_credit\t5000/' "${ST}/verify.tsv"
check "verify: tabel yang tidak ada dilewati" bash -c "! grep -q '^fp:sale_order_total' '${ST}/verify.tsv'"
check "filestore-missing mencatat file yang hilang di sumber" test "$(cat "${ST}/filestore-missing.txt")" = "cc/cc33"
check "folder kerja dump dibersihkan" bash -c "! ls -d '${ST}'/.dump.* 2>/dev/null | grep -q ."
has_trgm() { dump_extensions "${ST}/database.dump" | grep -q '^pg_trgm'; }
check "extension di dump terbaca" has_trgm

echo "=== Inventaris & manifest ==="
DATA_DIR="${T}/data_dir" source_inventory src_db
check "inventaris: filestore ketemu" test "$INV_FILESTORE" = "$FS"
check "inventaris: 2 file" test "$INV_FS_FILES" = 2
check "inventaris: 3 lampiran berbasis file" test "$INV_ATT_FILES" = 3
check "inventaris: collation" test "$INV_DB_COLLATE" = "C.UTF-8"
tables_measured() { (( INV_TABLE_BYTES > 0 && INV_TABLE_BYTES < INV_DB_BYTES )); }
check "inventaris: data tabel terukur terpisah dari indeks" tables_measured
dump_estimate_ok() { [[ "$(estimate_dump_bytes)" == "$(( INV_TABLE_BYTES / 4 ))" && "$(INV_TABLE_BYTES=0 estimate_dump_bytes)" == "$(( INV_DB_BYTES / 3 ))" ]]; }
check "perkiraan dump dari data tabel (cadangan: 1/3 database)" dump_estimate_ok
guard_ok() { (INV_ATT_FILES=3; INV_FILESTORE=x; INV_FS_FILES=2; FORCE=0; filestore_guard); }
guard_reject() { ! (INV_ATT_FILES=3; INV_FILESTORE=""; INV_FS_FILES=0; FORCE=0; filestore_guard); }
guard_forced() { (INV_ATT_FILES=3; INV_FILESTORE=""; INV_FS_FILES=0; FORCE=1; filestore_guard); }
check "filestore_guard lolos bila filestore ada" guard_ok
check "filestore_guard menolak filestore kosong" guard_reject
check "filestore_guard --force tetap lanjut" guard_forced
bundle_write_manifest "$ST" dir
check "manifest valid" python3 -I -c "
import json, sys
m = json.load(open(sys.argv[1]))
assert m['database'] == 'src_db' and m['layout'] == 'dir' and m['verify'] is True
assert m['db_collate'] == 'C.UTF-8' and m['filestore_files'] == 2 and m['pg_version']
" "${ST}/manifest.json"

echo "=== Collation sumber dipertahankan ==="
check "locale_available: C.UTF-8 selalu ada" locale_available C.UTF-8
no_such_locale() { ! locale_available xx_ZZ.UTF-8; }
check "locale_available: locale asing terdeteksi tidak ada" no_such_locale
if locale_available en_US.UTF-8; then
  # cluster uji dibuat dengan C.UTF-8 — seperti server tujuan yang bawaannya beda dari sumber
  MANIFEST_DB_ENCODING=UTF8 MANIFEST_DB_COLLATE=en_US.UTF-8 MANIFEST_DB_CTYPE=en_US.UTF-8 MANIFEST_DB_LOCPROVIDER=c \
    create_database loc_db >/dev/null 2>&1 || true
  check "database memakai collation sumber (en_US.UTF-8) walau bawaan cluster C.UTF-8" \
    test "$(psql_as_postgres -Atqc "SELECT datcollate || '/' || datctype FROM pg_database WHERE datname = 'loc_db'")" = "en_US.UTF-8/en_US.UTF-8"
fi
MANIFEST_DB_ENCODING=UTF8 MANIFEST_DB_COLLATE=xx_ZZ.UTF-8 MANIFEST_DB_CTYPE=xx_ZZ.UTF-8 create_database fallback_db >/dev/null 2>&1 || true
check "locale sumber tidak tersedia: database tetap dibuat (dengan peringatan)" db_exists fallback_db

echo "=== Restore paralel + verifikasi ==="
pgopts_ok() { [[ "$(restore_pgoptions 4)" =~ ^-c\ maintenance_work_mem=[0-9]+MB\ -c\ synchronous_commit=off$ ]]; }
check "opsi sesi pg_restore (maintenance_work_mem)" pgopts_ok
MANIFEST_DB_ENCODING=UTF8 MANIFEST_DB_COLLATE=C.UTF-8 MANIFEST_DB_CTYPE=C.UTF-8 create_database dst_db >/dev/null
RESTORE_JOBS=2 restore_dump dst_db "${ST}/database.dump" "${T}/restore.err" >/dev/null && ok "restore_dump -j2" || bad "restore_dump -j2"
check "log error restore kosong" test ! -s "${T}/restore.err"
check "pemilik tabel = user Odoo" test "$(psql_as_postgres -d dst_db -Atqc "SELECT tableowner FROM pg_tables WHERE tablename = 'res_users'")" = otk_odoo
verify_collect dst_db > "${T}/dst.tsv"
verify_compare "${ST}/verify.tsv" "${T}/dst.tsv" >/dev/null 2>&1 && ok "verify_compare: identik" || bad "verify_compare: identik"
SNAP_ROWS="$(awk -F'\t' '$1 == "t:res_partner" {print $2}' "${ST}/verify.tsv")"
NOW_ROWS="$(psql_as_postgres -d src_db -Atqc 'SELECT count(*) FROM res_partner')"
check "dump = titik waktu snapshot, bukan keadaan akhir (${SNAP_ROWS} < ${NOW_ROWS})" test "$SNAP_ROWS" -lt "$NOW_ROWS"
check "isi dump persis sama dengan snapshot" test "$(psql_as_postgres -d dst_db -Atqc 'SELECT count(*) FROM res_partner')" = "$SNAP_ROWS"

FSD="${T}/dst_filestore"
mkdir -p "$FSD"
cp -r "${FS}/." "$FSD/"
verify_filestore_missing dst_db "$FSD" > "${T}/dst-missing.txt"
verify_filestore_compare "${ST}/filestore-missing.txt" "${T}/dst-missing.txt" >/dev/null 2>&1 && ok "filestore lengkap (yang hilang di sumber ditoleransi)" || bad "filestore lengkap"
rm -f "${FSD}/bb/bb22"
verify_filestore_missing dst_db "$FSD" > "${T}/dst-missing.txt"
if verify_filestore_compare "${ST}/filestore-missing.txt" "${T}/dst-missing.txt" >/dev/null 2>&1; then
  bad "file hilang di tujuan terdeteksi"
else
  ok "file hilang di tujuan terdeteksi"
fi

echo "=== Modul Studio/impor bukan 'modul hilang' ==="
mkdir -p "${T}/addons_kosong"
MISS_PLAIN="$(missing_modules dst_db "${T}/addons_kosong" | paste -sd' ')"
check "tanpa kolom imported: query tetap jalan" test "$MISS_PLAIN" = "base sale"
psql_as_postgres -q -d dst_db -c "ALTER TABLE ir_module_module ADD COLUMN imported boolean; INSERT INTO ir_module_module (name, state, imported) VALUES ('studio_customization', 'installed', NULL), ('modul_impor', 'installed', true), ('modul_hilang', 'installed', false)" >/dev/null
check "modul Studio & impor tidak dilaporkan hilang" test "$(missing_modules dst_db "${T}/addons_kosong" | paste -sd' ')" = "base modul_hilang sale"
check "modul Studio & impor terdaftar sebagai tersimpan di database" test "$(imported_modules dst_db | paste -sd' ')" = "modul_impor studio_customization"
psql_as_postgres -q -d dst_db -c "DELETE FROM ir_module_module WHERE name IN ('studio_customization', 'modul_impor', 'modul_hilang'); ALTER TABLE ir_module_module DROP COLUMN imported" >/dev/null

echo "=== Verifikasi menangkap data yang berbeda ==="
psql_as_postgres -q -d dst_db -c "UPDATE res_users SET password = 'diubah' WHERE id = 7" >/dev/null
verify_collect dst_db > "${T}/dst2.tsv"
if verify_compare "${ST}/verify.tsv" "${T}/dst2.tsv" >/dev/null 2>&1; then bad "password berubah terdeteksi"; else ok "password berubah terdeteksi"; fi
psql_as_postgres -q -d dst_db -c "UPDATE res_users SET password = md5('7') WHERE id = 7; DELETE FROM account_move_line WHERE id = 99" >/dev/null
verify_collect dst_db > "${T}/dst3.tsv"
if verify_compare "${ST}/verify.tsv" "${T}/dst3.tsv" >/dev/null 2>&1; then bad "baris hilang terdeteksi"; else ok "baris hilang terdeteksi"; fi
: > "${T}/empty.tsv"
empty_rejected() { ! verify_compare "${T}/empty.tsv" "${T}/dst.tsv"; }
check "verify_compare menolak data sumber kosong" empty_rejected

echo
echo "Hasil PostgreSQL: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]]
