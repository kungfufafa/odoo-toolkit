#!/usr/bin/env bash
# Pindahkan Odoo dari server ini ke server lain lewat SSH (satu perintah).
#   export bundle -> kirim (rsync) -> install toolkit + setup + restore di tujuan -> verifikasi
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_ENV_DB="${DB:-}"
# shellcheck source=../lib/common.sh
source "${TOOLKIT_ROOT}/lib/common.sh"
load_config

usage() {
  cat <<'EOF'
Usage: odoo-toolkit migrate USER@HOST [opsi]

Pindahkan Odoo (database, filestore, custom addons, config) dari server ini ke
server tujuan lewat SSH. Server tujuan cukup Ubuntu 22.04/24.04 fresh dengan
akses SSH + sudo; PostgreSQL & Odoo dipasang otomatis.

Opsi:
  -p, --port PORT     port SSH (default 22)
  -i, --identity KEY  file private key SSH
  --db NAMA           database yang dipindah (default: terdeteksi otomatis)
  --deb PATH          file .deb Odoo untuk server tujuan (default: dicari otomatis)
  --base-url URL      web.base.url di server baru (default: http://HOST:8069)
  --cutover           hentikan Odoo di server ini sebelum export, lalu nonaktifkan
                      setelah server baru terverifikasi (tidak ada transaksi hilang).
                      Jika migrasi gagal, Odoo di server ini dinyalakan lagi.
  --neutralize        netralkan DB di server baru (email/cron mati) — untuk uji coba
  --keep-remote-files jangan hapus bundle & .deb di server tujuan setelah selesai
  --dry-run           hanya cek & tampilkan rencana, tanpa mengubah apa pun
  -y, --yes           jangan tanya konfirmasi (DB tujuan yang sudah ada akan ditimpa)

Contoh:
  sudo odoo-toolkit migrate root@10.0.0.20
  sudo odoo-toolkit migrate ubuntu@odoo-baru.example.com -i ~/.ssh/id_ed25519 --cutover \
       --base-url https://erp.example.com
EOF
}

TARGET=""
SSH_PORT=""
SSH_KEY=""
DB_ARG=""
DEB_ARG=""
BASE_URL=""
CUTOVER=0
NEUTRALIZE="${NEUTRALIZE:-0}"
KEEP_REMOTE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--port) SSH_PORT="${2:-}"; shift 2 ;;
    -i|--identity) SSH_KEY="${2:-}"; shift 2 ;;
    --db) DB_ARG="${2:-}"; shift 2 ;;
    --deb) DEB_ARG="${2:-}"; shift 2 ;;
    --base-url) BASE_URL="${2:-}"; shift 2 ;;
    --cutover) CUTOVER=1; shift ;;
    --neutralize) NEUTRALIZE=1; shift ;;
    --keep-remote-files) KEEP_REMOTE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "Opsi tidak dikenal: $1 (lihat: odoo-toolkit migrate --help)" ;;
    *) [[ -z "$TARGET" ]] && TARGET="$1" || die "Argumen berlebih: $1"; shift ;;
  esac
done

[[ -n "$TARGET" ]] || { usage; exit 1; }
[[ "$TARGET" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+$ ]] || die "Target harus berbentuk USER@HOST, contoh: root@10.0.0.20"
[[ -z "$SSH_PORT" || "$SSH_PORT" =~ ^[0-9]+$ ]] || die "Port SSH tidak valid: ${SSH_PORT}"
need_root
command -v ssh >/dev/null || die "ssh client belum terpasang (apt install openssh-client)"

R_USER="${TARGET%@*}"
R_HOST="${TARGET#*@}"
DB="${DB_ARG:-${_ENV_DB:-${DB:-$(detect_primary_db 2>/dev/null || true)}}}"
[[ -n "$DB" ]] || die "Database tidak terdeteksi. Gunakan --db NAMA"
validate_db_name "$DB"
db_exists "$DB" || die "Database '${DB}' tidak ada di server ini"

step() { echo; log "=== $* ==="; }

# ---------------------------------------------------------------- SSH
# Jalankan ssh/rsync sebagai user yang memanggil sudo agar memakai key & known_hosts miliknya.
SSH_AS="root"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id "$SUDO_USER" >/dev/null 2>&1; then
  SSH_AS="$SUDO_USER"
fi
as_ssh_user() {
  if [[ "$SSH_AS" == "root" ]]; then "$@"; else runuser -u "$SSH_AS" -- "$@"; fi
}

CM_DIR="$(mktemp -d /tmp/otk-ssh.XXXXXX)"
chown "$SSH_AS" "$CM_DIR"
chmod 700 "$CM_DIR"
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=${CM_DIR}/%C" -o ControlPersist=30m
          -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=6
          -o StrictHostKeyChecking=accept-new)
[[ -n "$SSH_PORT" ]] && SSH_OPTS+=(-p "$SSH_PORT")
if [[ -n "$SSH_KEY" ]]; then
  [[ -f "$SSH_KEY" ]] || die "File key tidak ditemukan: ${SSH_KEY}"
  SSH_OPTS+=(-i "$SSH_KEY")
fi

rssh() { as_ssh_user ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }

R_SUDO_MODE=""   # root | nopass | pass
R_PASS=""
rsudo() {
  local cmd="$1" q
  q="$(printf '%q' "$cmd")"
  case "$R_SUDO_MODE" in
    root)   rssh "bash -c ${q}" ;;
    nopass) rssh "sudo -n bash -c ${q}" ;;
    pass)   printf '%s\n' "$R_PASS" | rssh "sudo -S -p '' bash -c ${q}" ;;
  esac
}

# ---------------------------------------------------------------- cleanup / rollback
MIG_DIR=""
SOURCE_STOPPED=0
SUCCESS=0
cleanup() {
  local rc=$?
  as_ssh_user ssh "${SSH_OPTS[@]}" -O exit "$TARGET" >/dev/null 2>&1 || true
  rm -rf "$CM_DIR"
  if [[ "$SUCCESS" != "1" && "$SOURCE_STOPPED" == "1" ]]; then
    warn "Migrasi tidak selesai — menyalakan lagi Odoo di server ini"
    odoo_service start || true
  fi
  [[ -n "$MIG_DIR" && -d "$MIG_DIR" ]] && chown -R root:root "$MIG_DIR" 2>/dev/null || true
  exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------- 1. pre-check
step "1/6 Cek server sumber & tujuan"
log "Sumber : $(hostname) ($(host_ip)) | DB ${DB} ($(human_bytes "$(db_size "$DB")")) | Odoo $(odoo_pkg_version)"
log "Tujuan : ${TARGET}${SSH_PORT:+ port ${SSH_PORT}} (ssh sebagai user lokal '${SSH_AS}')"

if ! rssh true; then
  die "Tidak bisa SSH ke ${TARGET}. Cek IP/port, key (-i), atau coba manual: ssh ${SSH_PORT:+-p ${SSH_PORT} }${TARGET}"
fi
log "SSH OK"

R_UID="$(rssh 'id -u')"
if [[ "$R_UID" == "0" ]]; then
  R_SUDO_MODE=root
elif rssh 'sudo -n true' >/dev/null 2>&1; then
  R_SUDO_MODE=nopass
elif [[ -t 0 ]]; then
  read -r -s -p "Password sudo untuk ${TARGET}: " R_PASS
  echo
  printf '%s\n' "$R_PASS" | rssh "sudo -S -p '' true" >/dev/null 2>&1 || die "Password sudo di ${TARGET} salah / user tidak punya sudo"
  R_SUDO_MODE=pass
else
  die "User ${R_USER} di tujuan butuh sudo tanpa password (atau jalankan di terminal interaktif)"
fi
log "Akses root di tujuan: ${R_SUDO_MODE}"

R_INFO="$(rssh 'set +e
. /etc/os-release 2>/dev/null; echo "OS=${ID:-?}"; echo "OSVER=${VERSION_ID:-?}"
echo "HOME=$HOME"
echo "FREE=$(df -PB1 / | awk "NR==2 {print \$4}")"
echo "ODOO=$(dpkg-query -W -f="\${Version}" odoo 2>/dev/null)"
echo "RSYNC=$(command -v rsync >/dev/null && echo 1 || echo 0)"
echo "ARCH=$(dpkg --print-architecture 2>/dev/null)"')"
rinfo() { sed -n "s/^$1=//p" <<<"$R_INFO" | head -1; }
R_OS="$(rinfo OS)"; R_OSVER="$(rinfo OSVER)"; R_HOME="$(rinfo HOME)"
R_FREE="$(rinfo FREE)"; R_ODOO="$(rinfo ODOO)"; R_RSYNC="$(rinfo RSYNC)"
log "Tujuan: ${R_OS} ${R_OSVER} | disk kosong $(human_bytes "${R_FREE:-0}") | Odoo: ${R_ODOO:-belum ada}"
[[ "$R_OS" == "ubuntu" || "$R_OS" == "debian" ]] || warn "OS tujuan ${R_OS} belum diuji (didukung: Ubuntu 22.04/24.04)"

LOCAL_ODOO="$(odoo_pkg_version)"
if [[ -n "$R_ODOO" && "${R_ODOO%%.*}" != "${LOCAL_ODOO%%.*}" ]]; then
  die "Odoo di tujuan (${R_ODOO}) beda versi major dengan sumber (${LOCAL_ODOO})"
fi

# File .deb (hanya perlu bila Odoo belum terpasang di tujuan)
DEB=""
if [[ -z "$R_ODOO" ]]; then
  DEB="${DEB_ARG:-${ODOO_DEB:-}}"
  if [[ -z "$DEB" ]]; then
    DEB="$(find /root /home /var/backups /opt /tmp /srv -maxdepth 4 -type f \
      -name "odoo_${LOCAL_ODOO}_all.deb" 2>/dev/null | head -1 || true)"
  fi
  [[ -n "$DEB" && -f "$DEB" ]] || die "File .deb Odoo ${LOCAL_ODOO} tidak ditemukan. Gunakan --deb /path/odoo_${LOCAL_ODOO}_all.deb"
  DEB_VER="$(dpkg-deb -f "$DEB" Version 2>/dev/null || echo '?')"
  [[ "${DEB_VER%%.*}" == "${LOCAL_ODOO%%.*}" ]] || die "Versi .deb (${DEB_VER}) beda major dengan Odoo sumber (${LOCAL_ODOO})"
  [[ "$DEB_VER" == "$LOCAL_ODOO" ]] || warn ".deb ${DEB_VER} beda minor dengan sumber ${LOCAL_ODOO}"
  log "Paket Odoo untuk tujuan: ${DEB}"
fi

# Ruang disk tujuan: bundle + ekstrak + database + filestore + paket
FS_PATH="$(detect_filestore "$DB" || true)"
FS_BYTES=0
[[ -n "$FS_PATH" ]] && FS_BYTES="$(dir_size_bytes "$FS_PATH")"
DB_BYTES="$(db_size "$DB")"
NEED_REMOTE=$(( DB_BYTES * 2 + FS_BYTES * 2 + 3 * 1024 * 1024 * 1024 ))
if [[ "${R_FREE:-0}" =~ ^[0-9]+$ ]] && (( R_FREE < NEED_REMOTE )); then
  warn_box "Disk tujuan kemungkinan tidak cukup" \
    "Butuh ~$(human_bytes "$NEED_REMOTE"), tersedia $(human_bytes "$R_FREE") di ${R_HOST}:/" \
    "Perbesar disk tujuan (mis. lvextend) atau lanjut dengan --force."
  [[ "$FORCE" == "1" ]] || die "Ruang disk tujuan kurang"
fi

# Database tujuan sudah ada?
R_DB_EXISTS="$(rsudo "command -v psql >/dev/null && cd / && runuser -u postgres -- psql -Atqc \"SELECT 1 FROM pg_database WHERE datname='${DB}'\" || true" 2>/dev/null | tr -d '[:space:]')"
if [[ "$R_DB_EXISTS" == "1" ]]; then
  warn "Database '${DB}' SUDAH ADA di ${R_HOST} dan akan ditimpa"
fi

# URL baru
OLD_URL="$(psql_as_postgres -d "$DB" -Atqc "SELECT value FROM ir_config_parameter WHERE key='web.base.url'" 2>/dev/null || true)"
if [[ -z "$BASE_URL" ]]; then
  BASE_URL="http://${R_HOST}:8069"
fi

SNAP_SQL="SELECT (SELECT count(*) FROM ir_module_module WHERE state='installed')||'/'||(SELECT count(*) FROM res_company)||'/'||(SELECT count(*) FROM res_users)||'/'||(SELECT count(*) FROM ir_attachment)"

step "Rencana migrasi"
cat <<EOF
  Database      : ${DB} ($(human_bytes "$DB_BYTES"), filestore $(human_bytes "$FS_BYTES"))
  Dari          : $(hostname) ($(host_ip))  — URL sekarang: ${OLD_URL:-?}
  Ke            : ${TARGET}  — URL baru: ${BASE_URL}
  Odoo tujuan   : ${R_ODOO:-dipasang dari $(basename "${DEB:-?}")}
  Mode          : $([[ "$CUTOVER" == 1 ]] && echo "CUTOVER — Odoo di server ini dimatikan permanen setelah sukses" || echo "SALIN — Odoo di server ini tetap jalan (perubahan setelah export tidak ikut)")
  Netralkan     : $([[ "$NEUTRALIZE" == 1 ]] && echo ya || echo tidak)
EOF

if [[ "$DRY_RUN" == "1" ]]; then
  echo
  log "DRY-RUN: semua pengecekan lolos. Tidak ada yang diubah."
  SUCCESS=1
  exit 0
fi
echo
if [[ "$R_DB_EXISTS" == "1" ]]; then
  confirm "Lanjut migrasi? Database '${DB}' di ${R_HOST} akan DITIMPA"
else
  confirm "Lanjut migrasi ke ${TARGET}?"
fi

# ---------------------------------------------------------------- 2. export
step "2/6 Export bundle di server ini"
MIG_DIR="${OUTPUT_DIR}/migrate-${DB}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$MIG_DIR"
chmod 700 "$MIG_DIR"
if [[ "$CUTOVER" == "1" ]]; then
  log "Cutover: menghentikan Odoo di server ini (tidak ada transaksi baru)"
  odoo_service stop || true
  SOURCE_STOPPED=1
fi
SRC_SNAP="$(psql_as_postgres -d "$DB" -Atqc "$SNAP_SQL" 2>/dev/null || true)"
DB="$DB" KEEP_STOPPED="$CUTOVER" STOP_ODOO="${STOP_ODOO:-1}" bash "${TOOLKIT_ROOT}/commands/export.sh" "$MIG_DIR"
BUNDLE="$(find "$MIG_DIR" -maxdepth 1 -type f \( -name "odoo-toolkit-${DB}-*.tar.zst" -o -name "odoo-toolkit-${DB}-*.tar.gz" \) | head -1)"
[[ -n "$BUNDLE" ]] || die "Bundle hasil export tidak ditemukan di ${MIG_DIR}"
[[ -n "$DEB" ]] && cp -a "$DEB" "$MIG_DIR/"
(cd "$MIG_DIR" && sha256sum -- * > SHA256SUMS)
chown -R "$SSH_AS" "$MIG_DIR"

# ---------------------------------------------------------------- 3. transfer
step "3/6 Kirim ke ${TARGET}"
R_DIR="${R_HOME%/}/odoo-toolkit-migrate"
rssh "mkdir -p '${R_DIR}/toolkit'"
if [[ "$R_RSYNC" != "1" ]]; then
  log "rsync belum ada di tujuan — memasang..."
  rsudo "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq rsync >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq rsync)" >/dev/null 2>&1 || true
  rssh 'command -v rsync >/dev/null' && R_RSYNC=1
fi
SSH_E="$(printf '%q ' ssh "${SSH_OPTS[@]}")"
if [[ "$R_RSYNC" == "1" ]] && command -v rsync >/dev/null; then
  as_ssh_user rsync -a --delete --exclude .git -e "$SSH_E" "${TOOLKIT_ROOT}/" "${TARGET}:${R_DIR}/toolkit/"
  as_ssh_user rsync -a --partial --info=progress2 -e "$SSH_E" "$MIG_DIR/" "${TARGET}:${R_DIR}/"
else
  warn "rsync tidak tersedia — memakai scp (tidak bisa dilanjutkan bila putus)"
  tar -C "$TOOLKIT_ROOT" --exclude .git -cf - . | rssh "tar -C '${R_DIR}/toolkit' -xf -"
  as_ssh_user scp "${SSH_OPTS[@]/#-p/-P}" "$MIG_DIR"/* "${TARGET}:${R_DIR}/"
fi
rssh "cd '${R_DIR}' && sha256sum -c --quiet SHA256SUMS" || die "Checksum file di tujuan tidak cocok — transfer korup, ulangi migrate"
log "Transfer OK (checksum cocok)"

# ---------------------------------------------------------------- 4. setup tujuan
step "4/6 Pasang toolkit${DEB:+ + PostgreSQL + Odoo} di tujuan"
rsudo "cd '${R_DIR}/toolkit' && bash ./install.sh"
if [[ -n "$DEB" ]]; then
  rsudo "OTK_NO_TUI=1 ODOO_DEB='${R_DIR}/$(basename "$DEB")' /opt/odoo-toolkit/bin/odoo-toolkit --yes setup"
fi

# ---------------------------------------------------------------- 5. restore tujuan
step "5/6 Restore di tujuan"
R_BUNDLE="${R_DIR}/$(basename "$BUNDLE")"
rsudo "OTK_NO_TUI=1 NEW_BASE_URL='${BASE_URL}' NEUTRALIZE='${NEUTRALIZE}' /opt/odoo-toolkit/bin/odoo-toolkit --yes restore '${R_BUNDLE}' --db '${DB}'"

# ---------------------------------------------------------------- 6. verifikasi
step "6/6 Verifikasi server baru"
DST_SNAP="$(rsudo "cd / && runuser -u postgres -- psql -d '${DB}' -Atqc \"${SNAP_SQL}\"" 2>/dev/null | tr -d '[:space:]')"
HTTP="$(rssh "curl -s -o /dev/null -w '%{http_code}' --max-time 20 http://127.0.0.1:8069/web/login" 2>/dev/null || echo 000)"
printf '  %-28s %-22s %s\n' "" "sumber" "tujuan"
printf '  %-28s %-22s %s\n' "modul/perusahaan/user/lampiran" "${SRC_SNAP:-?}" "${DST_SNAP:-?}"
printf '  %-28s %-22s %s\n' "HTTP /web/login" "-" "$HTTP"
VERIFY_OK=1
[[ -n "$SRC_SNAP" && "$SRC_SNAP" == "$DST_SNAP" ]] || { warn "Jumlah data sumber & tujuan berbeda"; VERIFY_OK=0; }
[[ "$HTTP" =~ ^(200|303)$ ]] || { warn "Odoo di tujuan belum merespons HTTP"; VERIFY_OK=0; }
EXT_HTTP="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${R_HOST}:8069/web/login" 2>/dev/null || echo 000)"
[[ "$EXT_HTTP" =~ ^(200|303)$ ]] || \
  warn "Port 8069 di ${R_HOST} tidak bisa diakses dari server ini (firewall/reverse proxy?) — cek dari browser"

if [[ "$VERIFY_OK" != "1" ]]; then
  die "Verifikasi gagal. Server ini tidak diubah$([[ "$CUTOVER" == 1 ]] && echo ' (Odoo dinyalakan lagi)'). Bundle: ${BUNDLE}"
fi

if [[ "$KEEP_REMOTE" != "1" ]]; then
  rssh "rm -rf '${R_DIR}'" || true
fi

SUCCESS=1
if [[ "$CUTOVER" == "1" ]]; then
  systemctl disable "${ODOO_SERVICE}" >/dev/null 2>&1 || true
  log "Odoo di server ini DIMATIKAN & dinonaktifkan (cutover). Nyalakan lagi: systemctl enable --now ${ODOO_SERVICE}"
fi

echo
log "MIGRASI SELESAI"
echo "  Server baru : ${BASE_URL}/web/login"
echo "  Database    : ${DB}"
echo "  Bundle lokal: ${BUNDLE} (simpan sebagai backup)"
if [[ "$CUTOVER" != "1" ]]; then
  echo "  Catatan     : Odoo di server ini MASIH JALAN. Transaksi setelah export tidak ikut pindah."
  echo "                Untuk pindah final: odoo-toolkit migrate ${TARGET} --cutover"
fi
echo "  Langkah lanjut: arahkan DNS / reverse proxy ke ${R_HOST}"
