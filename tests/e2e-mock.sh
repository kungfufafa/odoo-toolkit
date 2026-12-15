#!/usr/bin/env bash
# Uji end-to-end TIRUAN untuk `migrate` + `restore` (tanpa root, tanpa server kedua):
#   - dua cluster PostgreSQL sementara milik user ini: "sumber" dan "tujuan"
#   - ssh/sudo/runuser/systemctl/chown/curl/odoo diganti stub; "server tujuan" = folder lain
#     di mesin yang sama dengan environment berbeda
# Yang TIDAK tercakup (butuh root sungguhan): apt/dpkg (setup), hardening, systemd.
# Dilewati (exit 0) bila initdb tidak tersedia atau dijalankan sebagai root.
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
  echo "  SKIP: initdb tidak ada — uji e2e tiruan dilewati"
  exit 0
fi
if [[ "${EUID}" -eq 0 ]]; then
  echo "  SKIP: jalankan sebagai user biasa (initdb menolak root)"
  exit 0
fi
for tool in rsync zstd dpkg-query; do
  command -v "$tool" >/dev/null 2>&1 || { echo "  SKIP: ${tool} tidak ada"; exit 0; }
done
if ! dpkg-query -W -f='${Status}' odoo 2>/dev/null | grep -q 'ok installed'; then
  echo "  SKIP: paket odoo tidak terpasang — uji e2e tiruan dijalankan di server yang punya Odoo"
  exit 0
fi

MEM_MB="$(awk '/^MemAvailable:/ {printf "%d", $2 / 1024; exit}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ "$MEM_MB" =~ ^[0-9]+$ ]] && (( MEM_MB < 700 )) && [[ "${OTK_TEST_FORCE:-0}" != "1" ]]; then
  echo "  SKIP: RAM tersedia hanya ${MEM_MB} MB — uji PostgreSQL dilewati agar server tidak terbebani (OTK_TEST_FORCE=1 untuk memaksa)"
  exit 0
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/otk-e2e.XXXXXX")"
SOCK="$(mktemp -d /tmp/otk-sock.XXXXXX)"   # path socket harus pendek
PORT_SRC=$(( 20000 + RANDOM % 10000 ))
PORT_DST=$(( PORT_SRC + 1 ))
cleanup() {
  "${PGBIN}/pg_ctl" -D "${T}/pg-src" -m immediate stop >/dev/null 2>&1 || true
  "${PGBIN}/pg_ctl" -D "${T}/pg-dst" -m immediate stop >/dev/null 2>&1 || true
  if [[ -n "${OTK_TEST_KEEP:-}" ]]; then
    rm -rf "$SOCK"
    echo "  (OTK_TEST_KEEP: folder uji disimpan di ${T})"
  else
    rm -rf "$T" "$SOCK"
  fi
}
trap cleanup EXIT

start_pg() {
  local name="$1" port="$2"
  "${PGBIN}/initdb" -D "${T}/${name}" -U postgres -A trust --locale=C.UTF-8 -E UTF8 >/dev/null
  "${PGBIN}/pg_ctl" -D "${T}/${name}" -w -l "${T}/${name}.log" \
    -o "-p ${port} -k ${SOCK} -c listen_addresses='' -c shared_buffers=16MB -c max_connections=30 -c fsync=off" \
    start >/dev/null || { tail -n 5 "${T}/${name}.log"; exit 1; }
}
start_pg pg-src "$PORT_SRC"
start_pg pg-dst "$PORT_DST"

# ---------------------------------------------------------------- stub perintah sistem
STUB="${T}/stub"
REMOTE="${T}/remote"
mkdir -p "$STUB" "${REMOTE}/home" "${REMOTE}/etc" "${REMOTE}/data" "${REMOTE}/log" "${REMOTE}/tmp"
CALLS="${T}/calls.log"
: > "$CALLS"
export OTK_MOCK_REMOTE="$REMOTE" OTK_MOCK_CALLS="$CALLS" OTK_MOCK_PORT_DST="$PORT_DST"

cat > "${STUB}/ssh" <<'EOF'
#!/usr/bin/env bash
# ssh tiruan: jalankan perintah "remote" di mesin ini dengan environment server tujuan
op=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o|-p|-i|-l|-S|-F|-E|-c|-m|-b|-e|-J) shift 2 ;;
    -O) op="$2"; shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift || true          # host
[[ -n "$op" || $# -eq 0 ]] && exit 0
R="$OTK_MOCK_REMOTE"
export HOME="${R}/home" ODOO_CONF="${R}/etc/odoo.conf" TOOLKIT_CONF="${R}/etc/toolkit.conf"
export WHITELIST_FILE="${R}/etc/egress-whitelist.conf" INSTALL_DIR="${R}/opt/odoo-toolkit"
export DATA_DIR="${R}/data" RESTORE_LOG_DIR="${R}/log" OUTPUT_DIR="${R}/backups" TMPDIR="${R}/tmp"
export PGPORT="$OTK_MOCK_PORT_DST" APPLY_HARDENING=0 OTK_MOCK_SIDE=remote
unset DB
if [[ -n "${OTK_MOCK_CORRUPT:-}" && "$*" == *--yes*restore* ]]; then
  # simulasi data rusak di perjalanan: verifikasi di tujuan harus menolak
  sed -i -E $'s/^t:res_partner\t.*/t:res_partner\t1/' "${HOME}/odoo-toolkit-migrate/bundle/verify.tsv"
fi
cd "$HOME"
exec bash -c "$*"
EOF
cat > "${STUB}/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-S) shift ;;
    -p) shift 2 ;;
    *) break ;;
  esac
done
exec "$@"
EOF
cat > "${STUB}/runuser" <<'EOF'
#!/usr/bin/env bash
# runuser -u USER -- perintah...
while [[ $# -gt 0 && "$1" != "--" ]]; do shift; done
shift || true
exec "$@"
EOF
cat > "${STUB}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "${OTK_MOCK_SIDE:-local} systemctl $*" >> "$OTK_MOCK_CALLS"
case "${1:-}" in
  is-active|is-enabled) exit 1 ;;
esac
exit 0
EOF
cat > "${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *http_code* ]] && printf '200'
exit 0
EOF
cat > "${STUB}/odoo" <<'EOF'
#!/usr/bin/env bash
echo "${OTK_MOCK_SIDE:-local} odoo $*" >> "$OTK_MOCK_CALLS"
exit 1
EOF
cat > "${STUB}/df" <<'EOF'
#!/usr/bin/env bash
# Sisi "remote" dengan OTK_MOCK_SMALLDISK: / hanya 100 MB kosong (atau sebanyak byte yang
# diberikan bila nilainya > 1), ada /data 900 GB
if [[ "${OTK_MOCK_SIDE:-}" == "remote" && -n "${OTK_MOCK_SMALLDISK:-}" ]]; then
  avail=100000000
  [[ "$OTK_MOCK_SMALLDISK" =~ ^[0-9]+$ && "$OTK_MOCK_SMALLDISK" -gt 1 ]] && avail="$OTK_MOCK_SMALLDISK"
  echo "Filesystem 1-blocks Used Available Capacity Mounted on"
  echo "/dev/mapper/vg-root 100000000000 99900000000 ${avail} 99% /"
  [[ "$*" == *-x* ]] && echo "/dev/sdb1 1000000000000 100000000000 900000000000 10% /data"
  exit 0
fi
exec /usr/bin/df "$@"
EOF
cat > "${STUB}/vgs" <<'EOF'
#!/usr/bin/env bash
[[ "${OTK_MOCK_SIDE:-}" == "remote" && -n "${OTK_MOCK_SMALLDISK:-}" ]] || exit 1
echo "  85899345920"
EOF
cat > "${STUB}/findmnt" <<'EOF'
#!/usr/bin/env bash
if [[ "${OTK_MOCK_SIDE:-}" == "remote" && -n "${OTK_MOCK_SMALLDISK:-}" ]]; then
  echo "/dev/mapper/vg-root"
  exit 0
fi
exec /usr/bin/findmnt "$@"
EOF
for name in chown apt-get; do printf '#!/usr/bin/env bash\nexit 0\n' > "${STUB}/${name}"; done
for name in apt-mark nft; do printf '#!/usr/bin/env bash\nexit 1\n' > "${STUB}/${name}"; done
chmod +x "${STUB}"/*

export PATH="${STUB}:${PGBIN}:${PATH}"
export OTK_PG_DIRECT=1 OTK_ALLOW_NONROOT=1 OTK_NO_TUI=1 PGHOST="$SOCK" PGUSER=postgres
export ODOO_CONF="${T}/src/odoo.conf" TOOLKIT_CONF="${T}/src/toolkit.conf" OUTPUT_DIR="${T}/src/backups"
unset DB SUDO_USER || true

# ---------------------------------------------------------------- server "sumber"
SRC_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
ADDONS="${T}/src/custom addons/erp"   # path dengan spasi
FS="${T}/src/data/filestore/mockdb"
CORE="$(bash -c "source '${ROOT}/lib/common.sh'; core_addons_path")"
mkdir -p "${ADDONS}/modul_x" "${ADDONS}/__pycache__" "${FS}/aa" "${FS}/bb" "${T}/src/backups"
echo "{'name': 'Modul X'}" > "${ADDONS}/modul_x/__manifest__.py"
echo "cache" > "${ADDONS}/__pycache__/x.pyc"
printf 'data' > "${FS}/aa/aa11"
printf 'data' > "${FS}/bb/bb22"
cat > "$ODOO_CONF" <<EOF
[options]
admin_passwd = rahasia-admin
db_host = False
db_port = ${PORT_SRC}
db_user = odoo
addons_path = ${CORE},${ADDONS},/folder/tidak/ada
data_dir = ${T}/src/data
dbfilter = ^mockdb\$
workers = 3
EOF
# Odoo di tujuan sudah "terpasang": odoo.conf bawaan dengan port cluster tujuan
printf '[options]\ndb_port = %s\n' "$PORT_DST" > "${REMOTE}/etc/odoo.conf"

psql -X -q -p "$PORT_SRC" -d postgres -c "CREATE ROLE odoo LOGIN CREATEDB" -c "CREATE DATABASE mockdb OWNER odoo TEMPLATE template0 ENCODING 'UTF8'" >/dev/null
psql -X -q -p "$PORT_SRC" -d mockdb -v ON_ERROR_STOP=1 -v ip="$SRC_IP" >/dev/null <<'SQL'
SET ROLE odoo;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;
CREATE TABLE res_company (id serial PRIMARY KEY, name text);
CREATE TABLE res_users (id serial PRIMARY KEY, login text, password text, active boolean DEFAULT true);
CREATE TABLE res_partner (id serial PRIMARY KEY, name text);
CREATE TABLE ir_module_module (id serial PRIMARY KEY, name text, state text, latest_version text);
CREATE TABLE ir_config_parameter (id serial PRIMARY KEY, key text, value text);
CREATE TABLE ir_attachment (id serial PRIMARY KEY, name text, store_fname text, file_size int, db_datas bytea, url text);
CREATE TABLE ir_cron (id serial PRIMARY KEY, name text, active boolean DEFAULT true);
CREATE TABLE ir_mail_server (id serial PRIMARY KEY, name text, active boolean DEFAULT true);
CREATE TABLE mail_message (id serial PRIMARY KEY, create_date timestamp DEFAULT now());
CREATE TABLE account_move_line (id serial PRIMARY KEY, debit numeric, credit numeric);
INSERT INTO res_company (name) VALUES ('PT Contoh');
INSERT INTO res_users (login, password) SELECT 'user' || g, md5(g::text) FROM generate_series(1, 20) g;
INSERT INTO res_partner (name) SELECT 'Mitra ' || g FROM generate_series(1, 3000) g;
INSERT INTO ir_module_module (name, state, latest_version) VALUES ('base', 'installed', '16.0.1.3'), ('web', 'installed', '16.0.1.0'), ('modul_x', 'installed', '16.0.1.0');
INSERT INTO ir_config_parameter (key, value) VALUES ('web.base.url', 'http://' || :'ip' || ':8069'), ('x.webhook', 'http://127.0.0.1:5679/hook'), ('x.lain', 'https://www.example.com'), ('iap.endpoint', 'http://127.0.0.1/odoo-server-disabled');
INSERT INTO ir_attachment (name, store_fname, file_size) VALUES ('a.pdf', 'aa/aa11', 4), ('b.png', 'bb/bb22', 4);
INSERT INTO ir_attachment (name, url) VALUES ('web.assets_backend.js', '/web/assets/1-abc/web.assets_backend.js');
INSERT INTO ir_cron (name) VALUES ('Kirim email'), ('Fetchmail');
INSERT INTO ir_mail_server (name) VALUES ('smtp');
INSERT INTO mail_message DEFAULT VALUES;
INSERT INTO account_move_line (debit, credit) SELECT g * 1.5, g * 0.5 FROM generate_series(1, 2000) g;
SQL

dst_sql() { psql -X -Atq -p "$PORT_DST" -d mockdb -c "$1" 2>/dev/null; }
src_sql() { psql -X -Atq -p "$PORT_SRC" -d mockdb -c "$1" 2>/dev/null; }
remote_conf() { bash -c "source '${ROOT}/lib/common.sh'; conf_get '$1' '${REMOTE}/etc/odoo.conf'"; }
migrate() { bash "${ROOT}/bin/odoo-toolkit" migrate mock@localhost --yes "$@"; }

# ---------------------------------------------------------------- 1. dry-run
echo "=== migrate --dry-run ==="
OUT="${T}/dry.log"
if migrate --dry-run > "$OUT" 2>&1; then ok "dry-run sukses"; else bad "dry-run sukses"; tail -n 20 "$OUT"; fi
check "dry-run: rencana tampil" grep -q 'Rencana migrasi' "$OUT"
check "dry-run: URL ber-IP sumber diganti ke host tujuan" grep -q "→  http://localhost:8069" "$OUT"
check "dry-run: tidak membuat apa pun di tujuan" test ! -e "${REMOTE}/home/odoo-toolkit-migrate"
check "dry-run: tidak membuat dump" bash -c "! ls '${T}/src/backups'/migrate-* 2>/dev/null | grep -q ."

echo "=== migrate --dry-run: disk tujuan kurang ==="
OUT="${T}/smalldisk.log"
if OTK_MOCK_SMALLDISK=1 migrate --dry-run > "$OUT" 2>&1; then bad "disk tujuan kurang ditolak"; else ok "disk tujuan kurang ditolak"; fi
check "pesan disk tujuan + rincian kebutuhan" bash -c "grep -q 'Disk server tujuan tidak cukup' '$OUT' && grep -q 'Rincian: database' '$OUT'"
check "petunjuk LVM belum dialokasikan + perintah lvextend" bash -c "grep -q '80.0 GB yang belum dialokasikan' '$OUT' && grep -q 'lvextend -r -l +100%FREE /dev/mapper/vg-root' '$OUT'"
check "mount lain yang lebih lega disebut" grep -q 'Mount lain di tujuan: /data punya' "$OUT"
check "disk kurang: tidak ada yang dibuat di tujuan" test ! -e "${REMOTE}/home/odoo-toolkit-migrate"
OUT="${T}/smalldisk-force.log"
if OTK_MOCK_SMALLDISK=1 migrate --dry-run --force > "$OUT" 2>&1; then ok "--force melewati cek disk (dry-run)"; else bad "--force melewati cek disk (dry-run)"; fi

# ---------------------------------------------------------------- 2. mode salin
echo "=== migrate (mode salin / uji coba) ==="
OUT="${T}/copy.log"
if migrate > "$OUT" 2>&1; then ok "migrate salin sukses"; else bad "migrate salin sukses"; tail -n 40 "$OUT"; fi
check "verifikasi data cocok" grep -q 'Verifikasi data COCOK' "$OUT"
check "filestore lengkap" grep -q 'Filestore lengkap' "$OUT"
check "pesan selesai" grep -q 'MIGRASI SELESAI' "$OUT"
check "perkiraan downtime ditampilkan" grep -q 'Perkiraan downtime bila --cutover' "$OUT"
check "parameter yang menunjuk localhost dilaporkan" grep -q 'x.webhook = http://127.0.0.1:5679/hook' "$OUT"
check "parameter lain tidak ikut dilaporkan" bash -c "! grep -q 'x.lain' '$OUT'"
check "endpoint buatan hardening tidak dilaporkan" bash -c "! grep -q 'iap.endpoint = ' '$OUT'"
check "jumlah partner sama" test "$(dst_sql 'SELECT count(*) FROM res_partner')" = 3000
check "hash password user sama" test "$(dst_sql "SELECT md5(string_agg(password, ',' ORDER BY id)) FROM res_users")" = "$(src_sql "SELECT md5(string_agg(password, ',' ORDER BY id)) FROM res_users")"
check "pemilik tabel = odoo" test "$(dst_sql "SELECT tableowner FROM pg_tables WHERE tablename = 'res_partner'")" = odoo
check "collation database sama dengan sumber" test "$(psql -X -Atq -p "$PORT_DST" -d postgres -c "SELECT datcollate FROM pg_database WHERE datname = 'mockdb'")" = "$(psql -X -Atq -p "$PORT_SRC" -d postgres -c "SELECT datcollate FROM pg_database WHERE datname = 'mockdb'")"
check "web.base.url diganti" test "$(dst_sql "SELECT value FROM ir_config_parameter WHERE key = 'web.base.url'")" = "http://localhost:8069"
check "salinan dinetralkan (cron mati)" test "$(dst_sql 'SELECT count(*) FROM ir_cron WHERE active')" = 0
check "salinan dinetralkan (mail server mati)" test "$(dst_sql 'SELECT count(*) FROM ir_mail_server WHERE active')" = 0
check "sumber tidak berubah (cron tetap aktif)" test "$(src_sql 'SELECT count(*) FROM ir_cron WHERE active')" = 2
check "assets lama dibuang di tujuan" test "$(dst_sql "SELECT count(*) FROM ir_attachment WHERE url LIKE '/web/assets/%'")" = 0
check "filestore terpasang" test -f "${REMOTE}/data/filestore/mockdb/aa/aa11" -a -f "${REMOTE}/data/filestore/mockdb/bb/bb22"
ADDONS_PATH="$(remote_conf addons_path)"
KEY_DIR="$(find "${REMOTE}/opt/odoo-toolkit/custom-addons" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)"
check "custom addons terpasang (modul ketemu)" test -f "${KEY_DIR}/modul_x/__manifest__.py"
check "__pycache__ tidak ikut" test ! -e "${KEY_DIR}/__pycache__"
check "addons_path: core lalu custom, folder hilang dibuang" test "$ADDONS_PATH" = "${CORE},${KEY_DIR}"
check "data_dir tujuan" test "$(remote_conf data_dir)" = "${REMOTE}/data"
check "db_port disesuaikan ke cluster tujuan" test "$(remote_conf db_port)" = "$PORT_DST"
check "konfigurasi sumber terbawa (workers, admin_passwd)" test "$(remote_conf workers)/$(remote_conf admin_passwd)" = "3/rahasia-admin"
check "dbfilter" test "$(remote_conf dbfilter)" = '^mockdb$'
check "file kiriman di tujuan dibersihkan" test ! -e "${REMOTE}/home/odoo-toolkit-migrate"
check "mode salin: Odoo sumber TIDAK dihentikan" bash -c "! grep -q '^local systemctl stop' '$CALLS'"
check "Odoo tujuan dinyalakan" grep -q '^remote systemctl restart odoo' "$CALLS"
check "egress tidak dipasang (sumber tidak memakai)" test "$(grep -c 'Egress block  : tidak dipasang' "$OUT")" = 1
DUMP="$(find "${T}/src/backups" -name database.dump | head -1)"
check "dump lokal tersimpan (izin folder 700)" test -s "$DUMP" -a "$(stat -c %a "$(dirname "$(dirname "$DUMP")")")" = 700

# ---------------------------------------------------------------- 2b. disk tujuan pas-pasan
# Regresi: restore di tujuan harus menghitung database lama yang akan ditimpa. Ruang kosong
# diset 1 GB + 5 MB: kurang untuk kebutuhan mentah (~1 GB + ukuran database), cukup setelah
# ukuran database lama (~8 MB) diperhitungkan.
echo "=== migrate ulang ke tujuan yang disknya pas-pasan (data lama ditimpa) ==="
OUT="${T}/tight.log"
if OTK_MOCK_SMALLDISK=$(( 1024 * 1024 * 1024 + 5 * 1024 * 1024 )) migrate > "$OUT" 2>&1; then ok "migrate ulang sukses walau disk pas-pasan"; else bad "migrate ulang sukses walau disk pas-pasan"; tail -n 25 "$OUT"; fi
check "restore menghitung data lama yang ditimpa" grep -q 'akan ditimpa: .* bebas lagi sebelum restore' "$OUT"
check "verifikasi tetap cocok" grep -q 'Verifikasi data COCOK' "$OUT"

# ---------------------------------------------------------------- 3. data berubah + cutover
echo "=== migrate --cutover (data sumber bertambah, DB tujuan ditimpa) ==="
src_sql "INSERT INTO res_partner (name) SELECT 'Baru ' || g FROM generate_series(1, 25) g" >/dev/null
printf 'baru' > "${FS}/aa/aa99"
src_sql "INSERT INTO ir_attachment (name, store_fname, file_size) VALUES ('c.pdf', 'aa/aa99', 4)" >/dev/null
rm -f "${FS}/bb/bb22"
src_sql "DELETE FROM ir_attachment WHERE store_fname = 'bb/bb22'" >/dev/null
: > "$CALLS"
OUT="${T}/cutover.log"
if migrate --cutover > "$OUT" 2>&1; then ok "migrate cutover sukses"; else bad "migrate cutover sukses"; tail -n 40 "$OUT"; fi
check "verifikasi data cocok" grep -q 'Verifikasi data COCOK' "$OUT"
check "transaksi baru ikut pindah" test "$(dst_sql 'SELECT count(*) FROM res_partner')" = 3025
check "attachment baru ikut" test -f "${REMOTE}/data/filestore/mockdb/aa/aa99"
check "file yang dihapus di sumber ikut terhapus (rsync --delete saat cutover)" test ! -e "${REMOTE}/data/filestore/mockdb/bb/bb22"
check "cutover: tidak dinetralkan" test "$(dst_sql 'SELECT count(*) FROM ir_cron WHERE active')" = 2
check "cutover: Odoo sumber dihentikan lalu dinonaktifkan" bash -c "grep -q '^local systemctl stop odoo' '$CALLS' && grep -q '^local systemctl disable odoo' '$CALLS'"
check "cutover: Odoo sumber tidak dinyalakan lagi" bash -c "! grep -q '^local systemctl start' '$CALLS'"
check "downtime dilaporkan" grep -q 'Downtime    :' "$OUT"

# ---------------------------------------------------------------- 4. verifikasi gagal → rollback
echo "=== migrate --cutover dengan data rusak (harus gagal & rollback) ==="
: > "$CALLS"
OUT="${T}/corrupt.log"
if OTK_MOCK_CORRUPT=1 migrate --cutover > "$OUT" 2>&1; then bad "migrate menolak data yang tidak cocok"; else ok "migrate menolak data yang tidak cocok"; fi
check "perbedaan ditampilkan" grep -q 't:res_partner' "$OUT"
[[ -n "${OTK_TEST_DEBUG:-}" ]] && sed -n '/Restore + verifikasi/,$p' "$OUT"
check "pesan gagal jelas" bash -c "grep -q 'TIDAK sama dengan sumber' '$OUT' && grep -q 'Proses di server tujuan gagal' '$OUT'"
check "rollback: Odoo sumber dinyalakan lagi" grep -q '^local systemctl start odoo' "$CALLS"
check "rollback: Odoo sumber tidak dinonaktifkan" bash -c "! grep -q '^local systemctl disable' '$CALLS'"
check "Odoo tujuan TIDAK dinyalakan dengan data salah" bash -c "! grep -q '^remote systemctl restart' '$CALLS'"

# ---------------------------------------------------------------- 4b. terminal terputus di tengah jalan
echo "=== migrate tetap jalan walau terminal terputus ==="
if command -v script >/dev/null 2>&1; then
  export OTK_LOG_DIR="${T}/src/log"
  TTY_OUT="${T}/hup.out"
  MLOG=""
  # jalankan di pseudo-terminal, lalu "putuskan" terminalnya saat migrasi sedang berjalan
  script -qfc "bash '${ROOT}/bin/odoo-toolkit' migrate mock@localhost --yes" /dev/null > "$TTY_OUT" 2>&1 &
  SCRIPT_PID=$!
  for _ in $(seq 1 300); do
    MLOG="$(ls "${OTK_LOG_DIR}"/migrate-mockdb-*.log 2>/dev/null | tail -n 1 || true)"
    if [[ -n "$MLOG" ]] && grep -q '=== 4/7' "$MLOG" 2>/dev/null; then break; fi
    sleep 0.1
  done
  # Tiru penutupan sesi sungguhan: terminal mati, lalu (seperti sudo mode pty) SIGTERM dikirim
  # ke process group perintah asal. Pekerja migrasi ada di process group lain dan harus selamat.
  PARENT_PID="$(pgrep -o -f 'commands/migrate.sh mock@localhost' || true)"
  PARENT_PGID="$(ps -o pgid= -p "${PARENT_PID:-0}" 2>/dev/null | tr -d ' ' || true)"
  kill -KILL "$SCRIPT_PID" 2>/dev/null || true
  wait "$SCRIPT_PID" 2>/dev/null || true
  if [[ "$PARENT_PGID" =~ ^[0-9]+$ ]]; then
    kill -TERM -- "-${PARENT_PGID}" 2>/dev/null || true
    sleep 0.5
    kill -KILL -- "-${PARENT_PGID}" 2>/dev/null || true
  fi
  CUT_AT="$(grep -c '' "$MLOG" 2>/dev/null || echo 0)"
  for _ in $(seq 1 300); do
    if grep -q 'MIGRASI SELESAI\|ERROR:' "$MLOG" 2>/dev/null; then break; fi
    sleep 0.2
  done
  check "log migrate dibuat" test -s "$MLOG"
  check "terminal diberi tahu lokasi log" grep -q 'Proses dilepas dari terminal' "$TTY_OUT"
  check "terminal menampilkan isi log selagi tersambung" grep -q '=== 2/7' "$TTY_OUT"
  check "proses induk (terminal) memang sudah mati" bash -c "! kill -0 '${PARENT_PID:-0}' 2>/dev/null"
  check "migrate selesai walau sesi terminal ditutup & grup prosesnya dimatikan" grep -q 'MIGRASI SELESAI' "$MLOG"
  check "proses masih menulis log setelah terminal putus" test "$(grep -c '' "$MLOG")" -gt "$CUT_AT"
  check "verifikasi tetap dijalankan" grep -q 'Verifikasi data COCOK' "$MLOG"
  unset OTK_LOG_DIR
else
  echo "  SKIP: perintah 'script' tidak ada"
fi

# ---------------------------------------------------------------- 5. export → restore bundle arsip
echo "=== export (.tar.zst) → restore di tujuan ==="
OUT="${T}/export.log"
if STOP_ODOO=0 bash "${ROOT}/bin/odoo-toolkit" export "${T}/src/exp" > "$OUT" 2>&1; then ok "export sukses"; else bad "export sukses"; tail -n 20 "$OUT"; fi
BUNDLE="$(find "${T}/src/exp" -maxdepth 1 -name 'odoo-toolkit-mockdb-*.tar.zst' | head -1)"
check "bundle dibuat" test -s "$BUNDLE"
check "folder staging dibersihkan" bash -c "! find '${T}/src/exp' -mindepth 1 -maxdepth 1 -type d | grep -q ."
check "bundle memuat verify.tsv & manifest" bash -c "zstd -dc '$BUNDLE' | tar -tf - | grep -c -E 'staging/(verify.tsv|manifest.json|database.dump|filestore.tar.zst|custom-addons.tar.zst)$' | grep -qx 5"
# restore dijalankan "di tujuan" lewat ssh tiruan; hapus dulu addons lama agar benar-benar teruji
rm -rf "${REMOTE}/opt/odoo-toolkit/custom-addons" "${REMOTE}/data/filestore/mockdb"
OUT="${T}/restore.log"
if ssh mock@localhost "\"\$INSTALL_DIR/bin/odoo-toolkit\" --yes restore '${BUNDLE}'" > "$OUT" 2>&1; then ok "restore bundle arsip sukses"; else bad "restore bundle arsip sukses"; tail -n 30 "$OUT"; fi
check "restore arsip: verifikasi cocok" grep -q 'Verifikasi data COCOK' "$OUT"
check "restore arsip: filestore lengkap" grep -q 'Filestore lengkap' "$OUT"
check "restore arsip: filestore terpasang" test -f "${REMOTE}/data/filestore/mockdb/aa/aa99"
KEY_DIR="$(find "${REMOTE}/opt/odoo-toolkit/custom-addons" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)"
check "restore arsip: modul custom ketemu di addons_path" bash -c "test -f '${KEY_DIR}/modul_x/__manifest__.py' && [[ \"\$(source '${ROOT}/lib/common.sh'; conf_get addons_path '${REMOTE}/etc/odoo.conf')\" == *'${KEY_DIR}' ]]"
check "restore arsip: tidak ada peringatan modul hilang" bash -c "! grep -q 'kodenya tidak ada di addons_path' '$OUT'"

echo
echo "Hasil e2e tiruan: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]]
