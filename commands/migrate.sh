#!/usr/bin/env bash
# Pindahkan Odoo dari server ini ke server lain lewat SSH (satu perintah) — hanya Odoo-nya:
# database, filestore, custom addons, konfigurasi, dan paket Odoo. Isi server lain tidak disentuh.
#
#   cek sumber & tujuan → siapkan paket (.deb di-repack bila perlu) → pasang PostgreSQL + Odoo
#   di tujuan → pra-sinkron filestore & addons (rsync, Odoo masih jalan) → dump database dari
#   satu snapshot → sinkron akhir → restore paralel → verifikasi (jumlah baris tiap tabel,
#   sidik jari data, kelengkapan filestore) → Odoo baru dinyalakan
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
load_config

usage() {
  cat <<'EOF'
Usage: odoo-toolkit migrate USER@HOST [opsi]

Pindahkan Odoo (database, filestore, custom addons, config, paket Odoo + wkhtmltopdf) dari
server ini ke server tujuan lewat SSH. Aplikasi lain di server ini tidak ikut dipindah.
Server tujuan cukup Ubuntu 22.04/24.04 fresh dengan akses SSH + sudo; PostgreSQL & Odoo
dipasang otomatis. File .deb Odoo tidak wajib: bila tidak ada, dibuat ulang (repack) dari
paket yang terpasang di server ini — termasuk patch lokalnya.

Mode:
  (default)  SALIN / uji coba: Odoo di server ini TETAP JALAN (tanpa downtime). Salinan di
             server baru dinetralkan (cron, email keluar, fetchmail mati) supaya tidak ada
             dua Odoo aktif yang mengirim email / menjalankan integrasi yang sama.
  --cutover  PINDAH FINAL: Odoo di server ini dihentikan sebelum dump (tidak ada transaksi
             tertinggal) dan dinonaktifkan setelah server baru terverifikasi. Bila gagal,
             Odoo di server ini dinyalakan lagi. Data server lama tidak dihapus.

Opsi:
  -p, --port PORT     port SSH (default 22)
  -i, --identity KEY  file private key SSH
  --db NAMA           database yang dipindah (default: terdeteksi otomatis)
  --deb PATH          file .deb Odoo untuk server tujuan (default: dicari, lalu repack)
  --base-url URL      web.base.url di server baru. Default: URL berbasis domain dipertahankan;
                      URL yang menunjuk IP/hostname server ini diganti ke HOST tujuan.
                      'keep' = jangan ubah sama sekali.
  --live-copy         mode SALIN tanpa dinetralkan (salinan aktif penuh — hati-hati)
  --neutralize        netralkan DB di server baru (default pada mode SALIN)
  --jobs N            job paralel pg_restore di tujuan (default: jumlah CPU tujuan, maks 8)
  --no-verify         lewati hitung-verifikasi jumlah baris tiap tabel
  --keep-remote-files jangan hapus file kiriman di server tujuan setelah selesai
  --dry-run           hanya cek & tampilkan rencana, tanpa mengubah apa pun
  -y, --yes           jangan tanya konfirmasi (DB tujuan yang sudah ada akan ditimpa)

Contoh:
  sudo odoo-toolkit migrate root@10.0.0.20 --dry-run
  sudo odoo-toolkit migrate root@10.0.0.20                 # uji coba, server ini tetap jalan
  sudo odoo-toolkit migrate ubuntu@10.0.0.20 -i ~/.ssh/id_ed25519 --cutover
EOF
}

TARGET=""
SSH_PORT=""
SSH_KEY=""
DB_ARG=""
DEB_ARG=""
BASE_URL_ARG=""
CUTOVER=0
NEUTRALIZE_ARG="${NEUTRALIZE:-}"
LIVE_COPY=0
KEEP_REMOTE=0
JOBS_ARG="${RESTORE_JOBS:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--port) SSH_PORT="${2:-}"; shift 2 ;;
    -i|--identity) SSH_KEY="${2:-}"; shift 2 ;;
    --db) DB_ARG="${2:-}"; shift 2 ;;
    --deb) DEB_ARG="${2:-}"; shift 2 ;;
    --base-url) BASE_URL_ARG="${2:-}"; shift 2 ;;
    --cutover) CUTOVER=1; shift ;;
    --neutralize) NEUTRALIZE_ARG=1; shift ;;
    --live-copy) LIVE_COPY=1; shift ;;
    --jobs) JOBS_ARG="${2:-}"; shift 2 ;;
    --no-verify) VERIFY=0; shift ;;
    --keep-remote-files) KEEP_REMOTE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "Opsi tidak dikenal: $1 (lihat: odoo-toolkit migrate --help)" ;;
    *) [[ -z "$TARGET" ]] && TARGET="$1" || die "Argumen berlebih: $1"; shift ;;
  esac
done

[[ -n "$TARGET" ]] || { usage; exit 1; }
[[ "$TARGET" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+$ ]] || die "Target harus berbentuk USER@HOST, contoh: root@10.0.0.20"
[[ -z "$SSH_PORT" || "$SSH_PORT" =~ ^[0-9]+$ ]] || die "Port SSH tidak valid: ${SSH_PORT}"
[[ -z "$JOBS_ARG" || "$JOBS_ARG" =~ ^[0-9]+$ ]] || die "--jobs harus angka"
if [[ -n "$BASE_URL_ARG" && "$BASE_URL_ARG" != "keep" && ! "$BASE_URL_ARG" =~ ^https?://[A-Za-z0-9._:/-]+$ ]]; then
  die "--base-url tidak valid: ${BASE_URL_ARG} (contoh: https://erp.example.com)"
fi
need_root
command -v ssh >/dev/null || die "ssh client belum terpasang (apt install openssh-client)"
command -v rsync >/dev/null || die "rsync belum terpasang (apt install rsync)"

# Netralkan: default YA pada mode salin (dua Odoo aktif = email/cron/integrasi ganda)
if [[ -n "$NEUTRALIZE_ARG" ]]; then
  NEUTRALIZE="$NEUTRALIZE_ARG"
elif [[ "$CUTOVER" == "1" || "$LIVE_COPY" == "1" ]]; then
  NEUTRALIZE=0
else
  NEUTRALIZE=1
fi

R_USER="${TARGET%@*}"
R_HOST="${TARGET#*@}"
DB="${DB_ARG:-${_ENV_DB:-${DB:-$(detect_primary_db 2>/dev/null || true)}}}"
[[ -n "$DB" ]] || die "Database tidak terdeteksi. Gunakan --db NAMA"
validate_db_name "$DB"
db_exists "$DB" || die "Database '${DB}' tidak ada di server ini"
[[ -n "$DEB_ARG" ]] && { [[ -f "$DEB_ARG" ]] || die "File .deb tidak ditemukan: ${DEB_ARG}"; ODOO_DEB="$DEB_ARG"; }

STEPS=7
step() { echo; log "=== $* ==="; }

# ---------------------------------------------------------------- SSH
# ssh dijalankan sebagai user yang memanggil sudo agar memakai key & known_hosts miliknya;
# rsync tetap jalan sebagai root (perlu membaca filestore milik user odoo).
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
# ControlPersist panjang: selama pg_dump (bisa > 30 menit) tidak ada aktivitas ssh; bila koneksi
# induk tertutup, langkah berikutnya akan meminta password lagi / gagal di mode non-interaktif.
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=${CM_DIR}/%C" -o ControlPersist=8h
          -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=6
          -o StrictHostKeyChecking=accept-new)
[[ -n "$SSH_PORT" ]] && SSH_OPTS+=(-p "$SSH_PORT")
if [[ -n "$SSH_KEY" ]]; then
  [[ -f "$SSH_KEY" ]] || die "File key tidak ditemukan: ${SSH_KEY}"
  SSH_OPTS+=(-i "$SSH_KEY")
fi
if [[ "$SSH_AS" == "root" ]]; then
  RSYNC_RSH="$(printf '%q ' ssh "${SSH_OPTS[@]}")"
else
  RSYNC_RSH="$(printf '%q ' runuser -u "$SSH_AS" -- ssh "${SSH_OPTS[@]}")"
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

# Progres rsync hanya di terminal (di log/pipa hanya jadi baris sampah)
RSYNC_PROGRESS=()
[[ -t 1 ]] && RSYNC_PROGRESS=(--info=progress2)

# rsync_to SUMBER... TUJUAN_REMOTE (path di server tujuan)
rsync_to() {
  local -a args=("$@")
  local dest="${args[-1]}"
  unset 'args[-1]'
  rsync -e "$RSYNC_RSH" "${args[@]}" "${TARGET}:${dest}"
}

# remote_disk_hints BUTUH TERSEDIA — baris petunjuk bila disk tujuan kurang: ruang LVM yang
# belum dialokasikan (kasus umum installer Ubuntu) dan mount lain yang lebih lega.
remote_disk_hints() {
  local need="$1" free="$2" info lv vgfree mnt mfree
  info="$(rsudo 'set +e
P=/var/lib; [ -d /var/lib/postgresql ] && P=/var/lib/postgresql
echo "LV=$(findmnt -no SOURCE -T "$P" 2>/dev/null)"
command -v vgs >/dev/null 2>&1 && echo "VGFREE=$(vgs --noheadings --units b --nosuffix -o vg_free 2>/dev/null | awk "{s += \$1} END {printf \"%d\", s}")"
M="$(df -P "$P" | awk "NR==2 {print \$6}")"
df -PB1 -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk -v m="$M" "NR > 1 && \$6 != m && \$6 !~ /^\/(boot|snap|run)/ {print \"MOUNT=\" \$6 \" \" \$4}"' 2>/dev/null || true)"
  lv="$(sed -n 's/^LV=//p' <<<"$info" | head -1)"
  vgfree="$(sed -n 's/^VGFREE=//p' <<<"$info" | head -1)"
  if [[ "$vgfree" =~ ^[0-9]+$ ]] && (( vgfree > 1073741824 )); then
    if (( free + vgfree >= need )); then
      echo "LVM di tujuan masih punya $(human_bytes "$vgfree") yang belum dialokasikan — cukup bila diperbesar:"
    else
      echo "LVM di tujuan punya $(human_bytes "$vgfree") belum dialokasikan (setelah diperbesar masih kurang ~$(human_bytes $(( need - free - vgfree )))):"
    fi
    echo "  di server tujuan:  sudo lvextend -r -l +100%FREE ${lv:-/dev/VG/LV}"
  fi
  while read -r mnt mfree; do
    [[ "$mfree" =~ ^[0-9]+$ ]] || continue
    (( mfree > free )) || continue
    echo "Mount lain di tujuan: ${mnt} punya $(human_bytes "$mfree") kosong (PostgreSQL dipasang di ${R_MNT})"
  done < <(sed -n 's/^MOUNT=//p' <<<"$info")
  return 0
}

# ---------------------------------------------------------------- lepas dari terminal
# Migrasi bisa berjalan berjam-jam dan tidak boleh mati hanya karena koneksi terminal/SSH
# operator terputus. Setelah semua input interaktif selesai (password, konfirmasi), keluaran
# dialihkan ke file log dan SIGHUP diabaikan; terminal hanya menampilkan `tail -f` log itu
# (penampil boleh mati bersama terminal). Ctrl-C tetap membatalkan selama terminal masih ada.
# OTK_DETACH=0 mematikan perilaku ini, OTK_DETACH=1 memaksanya.
TAIL_PID=""
MIG_LOG=""
detach_from_terminal() {
  local dir="${OTK_LOG_DIR:-/var/log/odoo-toolkit}" file
  file="${dir}/migrate-${DB}-$(date +%Y%m%d-%H%M%S).log"
  mkdir -p "$dir" 2>/dev/null || return 0
  : > "$file" 2>/dev/null || return 0
  chmod 600 "$file"
  chgrp adm "$file" 2>/dev/null && chmod 640 "$file"
  MIG_LOG="$file"
  log "Proses dilepas dari terminal: tetap jalan walau koneksi/sesi ini tertutup (Ctrl-C membatalkan)."
  log "Log: ${MIG_LOG} — pantau ulang kapan saja: sudo tail -f ${MIG_LOG}"
  tail -n +1 -f --pid=$$ "$MIG_LOG" 2>/dev/null &
  TAIL_PID=$!
  trap '' HUP
  exec >>"$MIG_LOG" 2>&1 </dev/null
  RSYNC_PROGRESS=()
}

# ---------------------------------------------------------------- cleanup / rollback
MIG_DIR=""
SOURCE_STOPPED=0
SUCCESS=0
cleanup() {
  local rc=$?
  snapshot_close || true
  as_ssh_user ssh "${SSH_OPTS[@]}" -O exit "$TARGET" >/dev/null 2>&1 || true
  rm -rf "$CM_DIR"
  if [[ "$SUCCESS" != "1" && "$SOURCE_STOPPED" == "1" ]]; then
    warn "Migrasi tidak selesai — menyalakan lagi Odoo di server ini"
    odoo_service start || true
  fi
  if [[ "$SUCCESS" != "1" && -n "$MIG_DIR" && -d "$MIG_DIR" ]]; then
    warn "File sementara migrasi masih ada di ${MIG_DIR} — hapus bila tidak diperlukan"
  fi
  if [[ -n "$TAIL_PID" ]]; then
    sleep 1.5   # beri waktu penampil log mencetak baris terakhir
    kill "$TAIL_PID" 2>/dev/null || true
  fi
  exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------- 1. pre-check
step "1/${STEPS} Cek server sumber & tujuan"
source_inventory "$DB"
log "Sumber : $(hostname) ($(host_ip))"
print_inventory
filestore_guard
[[ -n "${INV_OTHER_ROLES:-}" ]] && \
  warn "Role PostgreSQL lain di server ini (${INV_OTHER_ROLES}) TIDAK ikut dipindah — buat ulang di tujuan bila dipakai aplikasi lain"
[[ -n "${INV_DEFAULT_ACL:-}" ]] && \
  warn "Database punya default privileges khusus (${INV_DEFAULT_ACL}) — tidak diterapkan ulang saat restore"

memory_guard 300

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
P=/var/lib; [ -d /var/lib/postgresql ] && P=/var/lib/postgresql
echo "FREE=$(df -PB1 "$P" | awk "NR==2 {print \$4}")"
echo "MNTDATA=$(df -P "$P" | awk "NR==2 {print \$6}")"
echo "FREEHOME=$(df -PB1 "$HOME" | awk "NR==2 {print \$4}")"
echo "DEVROOT=$(df -P "$P" | awk "NR==2 {print \$1}")"
echo "DEVHOME=$(df -P "$HOME" | awk "NR==2 {print \$1}")"
echo "ODOO=$(dpkg-query -W -f="\${Version}" odoo 2>/dev/null)"
echo "RSYNC=$(command -v rsync >/dev/null && echo 1 || echo 0)"
echo "ARCH=$(dpkg --print-architecture 2>/dev/null)"
echo "PG=$(psql -V 2>/dev/null | grep -oE "[0-9]+" | head -1)"
echo "PGCAND=$(apt-cache policy postgresql 2>/dev/null | awk "/Candidate:/ {print \$2}")"
echo "WK=$( { command -v wkhtmltopdf >/dev/null 2>&1 || test -x /usr/local/bin/wkhtmltopdf; } && echo 1 || echo 0)"
echo "CPU=$(nproc 2>/dev/null)"
echo "MEM=$(awk "/^MemTotal:/ {printf \"%d\", \$2/1024}" /proc/meminfo 2>/dev/null)"')"
rinfo() { sed -n "s/^$1=//p" <<<"$R_INFO" | head -1; }
R_OS="$(rinfo OS)"; R_OSVER="$(rinfo OSVER)"; R_HOME="$(rinfo HOME)"
R_FREE="$(rinfo FREE)"; R_FREEHOME="$(rinfo FREEHOME)"; R_ODOO="$(rinfo ODOO)"; R_RSYNC="$(rinfo RSYNC)"
R_ARCH="$(rinfo ARCH)"; R_PG="$(rinfo PG)"; R_PGCAND="$(rinfo PGCAND)"; R_WK="$(rinfo WK)"
R_CPU="$(rinfo CPU)"; R_MEM="$(rinfo MEM)"; R_MNT="$(rinfo MNTDATA)"
R_MNT="${R_MNT:-/}"
[[ -n "$R_HOME" ]] || die "Tidak bisa membaca informasi server tujuan"
log "Tujuan: ${R_OS} ${R_OSVER} (${R_ARCH:-?}) | ${R_CPU:-?} CPU, ${R_MEM:-?} MB RAM | disk kosong $(human_bytes "${R_FREE:-0}") di ${R_MNT}"
log "        Odoo: ${R_ODOO:-belum ada} | PostgreSQL: ${R_PG:-belum ada${R_PGCAND:+ (akan dipasang: ${R_PGCAND})}} | wkhtmltopdf: $([[ "$R_WK" == 1 ]] && echo ada || echo 'belum ada')"
[[ "$R_OS" == "ubuntu" || "$R_OS" == "debian" ]] || warn "OS tujuan ${R_OS} belum diuji (didukung: Ubuntu 22.04/24.04)"

LOCAL_ODOO="$INV_ODOO_VERSION"
[[ "$LOCAL_ODOO" != "unknown" ]] || die "Paket odoo (.deb) tidak terpasang di server ini — migrate hanya mendukung instalasi Odoo dari paket .deb"
if [[ -n "$R_ODOO" && "${R_ODOO%%.*}" != "${LOCAL_ODOO%%.*}" ]]; then
  die "Odoo di tujuan (${R_ODOO}) beda versi major dengan sumber (${LOCAL_ODOO})"
fi
if [[ -n "$R_ODOO" && "$R_ODOO" != "$LOCAL_ODOO" ]]; then
  warn "Odoo di tujuan (${R_ODOO}) beda versi dengan sumber (${LOCAL_ODOO}) — agar persis sama, hapus Odoo di tujuan dulu (apt remove odoo) supaya dipasang ulang dari paket server ini"
fi

# PostgreSQL tujuan tidak boleh lebih lama dari sumber (pg_restore tidak bisa membaca dump-nya)
R_PG_MAJOR="${R_PG:-${R_PGCAND%%[+.~:]*}}"
if [[ "$R_PG_MAJOR" =~ ^[0-9]+$ && "${INV_PG_MAJOR}" =~ ^[0-9]+$ ]]; then
  if (( R_PG_MAJOR < INV_PG_MAJOR )); then
    die "PostgreSQL tujuan (${R_PG_MAJOR}) lebih lama dari sumber (${INV_PG_MAJOR}) — dump tidak bisa di-restore. Pakai Ubuntu 24.04, atau pasang PostgreSQL ${INV_PG_MAJOR} dari apt.postgresql.org di tujuan lebih dulu."
  fi
else
  warn "Versi PostgreSQL tujuan tidak terdeteksi (jalankan 'sudo apt-get update' di tujuan) — sumber memakai ${INV_PG_VERSION}"
fi

# Paket yang perlu dikirim
NEED_ODOO_DEB=0
[[ -z "$R_ODOO" ]] && NEED_ODOO_DEB=1
NEED_WK_DEB=0
WK_APT=0
if [[ "$R_WK" != "1" ]]; then
  case "$INV_WKHTML_PROVIDER" in
    wkhtmltox)
      if [[ "$(dpkg --print-architecture)" == "$R_ARCH" ]]; then NEED_WK_DEB=1
      else warn "Arsitektur tujuan (${R_ARCH}) beda — wkhtmltopdf harus dipasang manual di tujuan"; fi ;;
    wkhtmltopdf) WK_APT=1 ;;
    manual) warn "wkhtmltopdf di server ini dipasang manual (bukan paket) — pasang manual juga di tujuan agar laporan PDF jalan" ;;
  esac
fi
NEED_SETUP=0
[[ "$NEED_ODOO_DEB" == 1 || "$NEED_WK_DEB" == 1 || "$WK_APT" == 1 ]] && NEED_SETUP=1
PKG_PARTS=()
if [[ "$NEED_ODOO_DEB" == 1 ]]; then
  PKG_SRC="${ODOO_DEB:-$(find_odoo_deb "$LOCAL_ODOO" || true)}"
  if [[ -n "$PKG_SRC" ]] && ! dpkg -V odoo 2>/dev/null | grep -v ' c /' | grep -q .; then
    PKG_PARTS+=("odoo ${LOCAL_ODOO} dari ${PKG_SRC}")
  else
    PKG_PARTS+=("odoo ${LOCAL_ODOO} di-repack dari paket terpasang (persis sama, termasuk patch lokal)")
  fi
fi
[[ "$NEED_WK_DEB" == 1 ]] && PKG_PARTS+=("wkhtmltox di-repack")
[[ "$WK_APT" == 1 ]] && PKG_PARTS+=("wkhtmltopdf dari apt")
PKG_PLAN="tidak perlu (Odoo & wkhtmltopdf sudah ada di tujuan)"
if ((${#PKG_PARTS[@]})); then
  PKG_PLAN="$(printf '%s + ' "${PKG_PARTS[@]}")"
  PKG_PLAN="${PKG_PLAN% + }"
fi

# Ruang disk. Dump terkompresi diperkirakan dari data tabel saja (indeks tidak ikut dump).
CONSUME=1
[[ "$KEEP_REMOTE" == "1" ]] && CONSUME=0
EST_DUMP="$(estimate_dump_bytes)"
PKG_DIR="${OUTPUT_DIR}/packages"
NEED_LOCAL=$(( EST_DUMP + 200 * 1024 * 1024 ))
if [[ "$NEED_ODOO_DEB" == 1 && ! -f "${PKG_DIR}/odoo_${LOCAL_ODOO}_all.deb" ]]; then
  NEED_LOCAL=$(( NEED_LOCAL + $(repack_space_needed odoo) ))
fi
ensure_space "$OUTPUT_DIR" "$NEED_LOCAL" "dump database + paket (server ini)"
# Tujuan: database hasil restore (+10% untuk file sementara pembuatan indeks), dump, filestore,
# dan ~3 GB untuk PostgreSQL + Odoo. Bila home user SSH (tempat file kiriman) berada di disk
# lain dari PostgreSQL, keduanya dihitung terpisah.
NEED_DB="$(estimate_restore_bytes)"
NEED_SYS=$(( 3 * 1024 * 1024 * 1024 ))
[[ -n "$R_ODOO" ]] && NEED_SYS=$(( 512 * 1024 * 1024 ))   # PostgreSQL + Odoo sudah terpasang di tujuan
SAME_DEV=1
[[ "$(rinfo DEVROOT)" == "$(rinfo DEVHOME)" ]] || SAME_DEV=0
if [[ "$SAME_DEV" == 1 ]]; then
  NEED_REMOTE=$(( EST_DUMP + NEED_DB + INV_FS_BYTES * (2 - CONSUME) + NEED_SYS ))
else
  NEED_REMOTE=$(( EST_DUMP + NEED_DB + INV_FS_BYTES + NEED_SYS ))
fi

# Yang sudah ada di tujuan dan akan ditimpa: database & filestore lama (dihapus sebelum restore)
# serta dump sisa percobaan sebelumnya. Ruangnya bebas lagi, jadi ikut dihitung sebagai tersedia.
R_REUSE="$(rsudo 'set +e
DB='"$DB"'
STAGE='"${R_HOME%/}/odoo-toolkit-migrate"'
if command -v psql >/dev/null 2>&1; then
  echo "DBSIZE=$(cd / && runuser -u postgres -- psql -Atqc "SELECT pg_database_size(datname) FROM pg_database WHERE datname = \$q\$$DB\$q\$" 2>/dev/null)"
fi
TK="${INSTALL_DIR:-/opt/odoo-toolkit}"
if [ -f "$TK/lib/common.sh" ]; then
  FS="$(bash -c "source \"$TK/lib/common.sh\"; load_config; echo \"\$(conf_data_dir)/filestore/$DB\"" 2>/dev/null)"
  [ -n "$FS" ] && [ -d "$FS" ] && echo "FSOLD=$(du -sb "$FS" 2>/dev/null | cut -f1)"
fi
[ -f "$STAGE/bundle/database.dump" ] && echo "STALE=$(stat -c %s "$STAGE/bundle/database.dump" 2>/dev/null)"
[ -d "$STAGE/bundle/filestore" ] && echo "STAGEFS=$(du -sb "$STAGE/bundle/filestore" 2>/dev/null | cut -f1)"
true' 2>/dev/null || true)"
rreuse() {
  local v
  v="$(sed -n "s/^$1=//p" <<<"$R_REUSE" | head -1 | tr -d '[:space:]')"
  [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo ""
}
R_DB_BYTES="$(rreuse DBSIZE)"
R_DB_EXISTS=0
[[ -n "$R_DB_BYTES" ]] && R_DB_EXISTS=1
R_FS_OLD="$(rreuse FSOLD)"
R_STALE="$(rreuse STALE)"
# Filestore kiriman yang tertinggal dari percobaan sebelumnya dipakai ulang oleh rsync
R_STAGEFS="$(rreuse STAGEFS)"
R_RECLAIM=$(( ${R_DB_BYTES:-0} + ${R_FS_OLD:-0} + ${R_STALE:-0} + ${R_STAGEFS:-0} ))
if [[ "$R_DB_EXISTS" == "1" ]]; then
  warn "Database '${DB}' SUDAH ADA di ${R_HOST} ($(human_bytes "$R_DB_BYTES")) dan akan ditimpa"
fi

if [[ "${R_FREE:-0}" =~ ^[0-9]+$ ]]; then
  R_FREE_EFF=$(( R_FREE + R_RECLAIM ))
  if (( R_RECLAIM > 0 )); then
    log "Ruang tujuan: $(human_bytes "$R_FREE") kosong + $(human_bytes "$R_RECLAIM") yang bebas lagi saat data lama di tujuan ditimpa"
  fi
  if (( R_FREE_EFF < NEED_REMOTE )); then
    mapfile -t DISK_HINTS < <(remote_disk_hints "$NEED_REMOTE" "$R_FREE_EFF")
    warn_box "Disk server tujuan tidak cukup" \
      "Butuh ~$(human_bytes "$NEED_REMOTE") di ${R_HOST}:${R_MNT}, tersedia $(human_bytes "$R_FREE_EFF") (kurang ~$(human_bytes $(( NEED_REMOTE - R_FREE_EFF ))))" \
      "Rincian: database ~$(human_bytes "$NEED_DB") + dump ~$(human_bytes "$EST_DUMP") + filestore $(human_bytes "$INV_FS_BYTES") + PostgreSQL/Odoo ~$(human_bytes "$NEED_SYS")" \
      "${DISK_HINTS[@]}" \
      "Perbesar disk tujuan lalu ulangi (--force untuk memaksa; restore bisa gagal di tengah)."
    [[ "$FORCE" == "1" ]] || die "Ruang disk tujuan kurang"
  fi
fi
if [[ "$SAME_DEV" == 0 && "${R_FREEHOME:-0}" =~ ^[0-9]+$ ]] && \
   (( R_FREEHOME + ${R_STALE:-0} + ${R_STAGEFS:-0} < EST_DUMP + INV_FS_BYTES + 1024 * 1024 * 1024 )); then
  warn_box "Disk home user ${R_USER} di tujuan kemungkinan tidak cukup" \
    "File kiriman ditaruh di ${R_HOME}/odoo-toolkit-migrate: butuh ~$(human_bytes $(( EST_DUMP + INV_FS_BYTES ))), tersedia $(human_bytes "$R_FREEHOME")"
  [[ "$FORCE" == "1" ]] || die "Ruang disk home tujuan kurang"
fi

# URL: domain dipertahankan (tinggal arahkan DNS); URL ber-IP/hostname server ini diganti
OLD_URL="$INV_BASE_URL"
NEW_URL=""
case "$BASE_URL_ARG" in
  keep) ;;
  "")
    NEW_URL="$(python3 -I - "$OLD_URL" "$R_HOST" "$(hostname)" "$(hostname -f 2>/dev/null || true)" $INV_HOST_IPS <<'PY'
import sys
from urllib.parse import urlsplit
old, new_host, local_names = sys.argv[1], sys.argv[2], set(a for a in sys.argv[3:] if a)
local_names |= {"localhost", "127.0.0.1", "::1"}
u = urlsplit(old if "://" in old else "http://" + old) if old else None
if u is None or not u.hostname:
    print(f"http://{new_host}:8069")
elif u.hostname in local_names:
    port = f":{u.port}" if u.port else ""
    print(f"{u.scheme}://{new_host}{port}")
PY
)"
    ;;
  *) NEW_URL="$BASE_URL_ARG" ;;
esac
SHOW_URL="${NEW_URL:-${OLD_URL:-http://${R_HOST}:8069}}"

EGRESS_ENV=""
if [[ "$INV_EGRESS_ACTIVE" != "1" && -z "${_OTK_ENV_OVERRIDES[EGRESS_MODE]:-}" && ! -f "$TOOLKIT_CONF" ]]; then
  EGRESS_ENV="EGRESS_MODE=off"
fi
R_JOBS="$JOBS_ARG"
if [[ -z "$R_JOBS" ]]; then
  R_JOBS="${R_CPU:-2}"
  [[ "$R_JOBS" =~ ^[0-9]+$ ]] || R_JOBS=2
  (( R_JOBS > 8 )) && R_JOBS=8
fi

step "Rencana migrasi"
cat <<EOF
  Database      : ${DB} ($(human_bytes "$INV_DB_BYTES")) + filestore $(human_bytes "$INV_FS_BYTES") (${INV_FS_FILES} file)
  Dari          : $(hostname) ($(host_ip))
  Ke            : ${TARGET}
  Paket         : ${PKG_PLAN}
  URL           : ${OLD_URL:-?}$([[ -n "$NEW_URL" ]] && echo "  →  ${NEW_URL}" || echo "  (tidak diubah — arahkan DNS / reverse proxy ke server baru)")
  Mode          : $([[ "$CUTOVER" == 1 ]] && echo "CUTOVER — Odoo di server ini dihentikan saat dump, dinonaktifkan setelah sukses" || echo "SALIN / uji coba — Odoo di server ini tetap jalan (tanpa downtime)")
  Netralkan     : $([[ "$NEUTRALIZE" == 1 ]] && echo "ya — cron, email keluar & fetchmail salinan dimatikan" || echo "tidak — Odoo baru aktif penuh")
  Egress block  : $([[ -n "$EGRESS_ENV" ]] && echo "tidak dipasang (sumber juga tidak memakai)" || echo "dipasang seperti sumber (LAN ${INV_LAN_CIDR:-?} tetap diizinkan)")
  Restore       : pg_restore ${R_JOBS} job paralel, verifikasi $([[ "${VERIFY:-1}" == 0 ]] && echo "DIMATIKAN" || echo "jumlah baris tiap tabel + sidik jari + filestore")
  Ruang         : sumber ~$(human_bytes "$NEED_LOCAL") di ${OUTPUT_DIR} | tujuan ~$(human_bytes "$NEED_REMOTE")
EOF
if [[ "$CUTOVER" != "1" && "$NEUTRALIZE" != "1" ]]; then
  warn_box "Salinan AKTIF PENUH (--live-copy)" \
    "Dua Odoo dengan data yang sama akan berjalan bersamaan: cron, email keluar," \
    "fetchmail, dan integrasi (payment, WhatsApp, webhook) bisa berjalan GANDA."
fi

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
if [[ "${OTK_DETACH:-auto}" == "1" ]] || [[ "${OTK_DETACH:-auto}" == "auto" && -t 1 ]]; then
  detach_from_terminal
fi
# Seluruh pekerjaan migrasi (langkah 2-7). Dijalankan langsung, atau — bila proses sudah dilepas
# dari terminal — sebagai pekerja di process group tersendiri (lihat di bawah).
run_migration() {
T_START=$SECONDS

# ---------------------------------------------------------------- 2. paket
step "2/${STEPS} Siapkan paket untuk server tujuan"
MIG_DIR="${OUTPUT_DIR}/migrate-${DB}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$MIG_DIR" "$PKG_DIR"
chmod 700 "$MIG_DIR"
if [[ "$NEED_ODOO_DEB" == 1 || "$NEED_WK_DEB" == 1 ]]; then
  prepare_packages "$PKG_DIR" "$NEED_ODOO_DEB" "$NEED_WK_DEB"
else
  log "Tidak ada paket yang perlu dikirim"
fi

# ---------------------------------------------------------------- 3. siapkan tujuan
step "3/${STEPS} Siapkan server tujuan (toolkit$([[ "$NEED_SETUP" == 1 ]] && echo " + PostgreSQL + Odoo + wkhtmltopdf"))"
R_DIR="${R_HOME%/}/odoo-toolkit-migrate"
R_BUNDLE="${R_DIR}/bundle"
rssh "mkdir -p '${R_DIR}/toolkit' '${R_DIR}/packages' '${R_BUNDLE}/filestore' '${R_BUNDLE}/custom-addons' && chmod 700 '${R_DIR}' && rm -f '${R_BUNDLE}/database.dump'"
if [[ "$R_RSYNC" != "1" ]]; then
  log "rsync belum ada di tujuan — memasang..."
  rsudo "export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq rsync >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq rsync)" >/dev/null 2>&1 || true
  rssh 'command -v rsync >/dev/null' || die "rsync tidak bisa dipasang di tujuan — pasang manual: sudo apt-get install rsync"
fi
rsync_to -a --delete --exclude .git "${TOOLKIT_ROOT}/" "${R_DIR}/toolkit/"
rsudo "cd '${R_DIR}/toolkit' && bash ./install.sh"
if [[ "$NEED_SETUP" == 1 ]]; then
  PKG_FILES=()
  [[ "$NEED_ODOO_DEB" == 1 ]] && PKG_FILES+=("${PKG_DIR}/odoo_${LOCAL_ODOO}_all.deb")
  if [[ "$NEED_WK_DEB" == 1 ]]; then
    WK_FILE="${PKG_DIR}/$(pkg_deb_filename wkhtmltox)"
    [[ -f "$WK_FILE" ]] && PKG_FILES+=("$WK_FILE")
  fi
  if ((${#PKG_FILES[@]})); then
    rsync_to -a --partial "${RSYNC_PROGRESS[@]}" "${PKG_FILES[@]}" "${R_DIR}/packages/"
  fi
  rsudo "OTK_NO_TUI=1 PACKAGES_DIR='${R_DIR}/packages' WKHTMLTOPDF_APT=${WK_APT} \"\${INSTALL_DIR:-/opt/odoo-toolkit}/bin/odoo-toolkit\" --yes setup"
fi

# Firewall egress divalidasi SEKARANG di server tujuan — sebelum ada downtime — supaya aturan
# yang tidak valid tidak baru ketahuan di akhir restore.
if [[ -z "$EGRESS_ENV" && "${APPLY_HARDENING:-1}" == "1" ]]; then
  rsudo "EGRESS_CHECK_ONLY=1 bash \"\${INSTALL_DIR:-/opt/odoo-toolkit}/scripts/generate-odoo-egress-nft.sh\"" || \
    die "Aturan firewall egress tidak valid di server tujuan (lihat pesan di atas). Perbaiki whitelist egress di tujuan, atau jalankan ulang dengan EGRESS_MODE=off."
fi

# ---------------------------------------------------------------- 4. pra-sinkron
step "4/${STEPS} Pra-sinkron filestore & custom addons (Odoo masih jalan)"
sync_files() {
  local final="${1:-0}" key path mods
  local -a del=()
  # --delete hanya saat Odoo sudah berhenti: selama masih jalan, file yang dihapus Odoo
  # di tengah proses bisa saja masih dirujuk snapshot database.
  [[ "$final" == "1" && "$SOURCE_STOPPED" == "1" ]] && del=(--delete)
  if [[ -n "$INV_FILESTORE" ]]; then
    rsync_to -a "${del[@]}" --partial "${RSYNC_PROGRESS[@]}" "${INV_FILESTORE%/}/" "${R_BUNDLE}/filestore/"
  fi
  # fd 3 untuk daftar: ssh/rsync di dalam loop tidak boleh ikut membaca stdin loop
  while IFS=$'\t' read -r key path mods <&3; do
    [[ -n "$key" ]] || continue
    rssh "mkdir -p '${R_BUNDLE}/custom-addons/${key}'" </dev/null
    rsync_to -a --delete --exclude='__pycache__/' --exclude='*.pyc' "${path%/}/" "${R_BUNDLE}/custom-addons/${key}/" </dev/null
    [[ "$final" == "1" ]] || log "  addon: ${path} (${mods} modul)"
  done 3< <(addons_custom_tsv "$INV_ADDONS_JSON")
}
T0=$SECONDS
sync_files 0
log "Pra-sinkron selesai dalam $(fmt_duration $(( SECONDS - T0 )))"

# ---------------------------------------------------------------- 5. database + sinkron akhir
step "5/${STEPS} Dump database + sinkron akhir"
T_DOWN=$SECONDS
if [[ "$CUTOVER" == "1" ]]; then
  log "Cutover: menghentikan Odoo di server ini (tidak ada transaksi baru)"
  odoo_service stop || true
  SOURCE_STOPPED=1
fi
STAGE="${MIG_DIR}/bundle"
mkdir -p "$STAGE"
bundle_dump_db "$DB" "$STAGE" "$INV_FILESTORE" || die "Dump database gagal"
T_DUMP=$(( SECONDS - T_DOWN ))
bundle_copy_config "$STAGE"
bundle_copy_patches "$STAGE"
bundle_write_manifest "$STAGE" dir
(cd "$STAGE" && find . -maxdepth 1 -type f ! -name SHA256SUMS -printf '%P\0' | xargs -0 sha256sum -- > SHA256SUMS)

T0=$SECONDS
sync_files 1
rsync_to -a --partial "${RSYNC_PROGRESS[@]}" "${STAGE}/" "${R_BUNDLE}/"
rssh "cd '${R_BUNDLE}' && sha256sum -c --quiet SHA256SUMS" || die "Checksum file di tujuan tidak cocok — transfer korup, ulangi migrate"
T_SYNC=$(( SECONDS - T0 ))
log "Transfer OK (checksum cocok) dalam $(fmt_duration "$T_SYNC")"

# ---------------------------------------------------------------- 6. restore tujuan
step "6/${STEPS} Restore + verifikasi di server tujuan"
T0=$SECONDS
rsudo "OTK_NO_TUI=1 NEW_BASE_URL='${NEW_URL}' NEUTRALIZE='${NEUTRALIZE}' BUNDLE_CONSUME='${CONSUME}' RESTORE_JOBS='${R_JOBS}' VERIFY='${VERIFY:-1}' FORCE='${FORCE}' EGRESS_EXTRA_CIDR='${INV_LAN_CIDR}' ${EGRESS_ENV} \"\${INSTALL_DIR:-/opt/odoo-toolkit}/bin/odoo-toolkit\" --yes restore '${R_BUNDLE}' --db '${DB}'" || \
  die "Proses di server tujuan gagal — lihat pesan di atas untuk tahap yang gagal. Server ini tidak diubah$([[ "$CUTOVER" == 1 ]] && echo ' (Odoo dinyalakan lagi)')."
T_RESTORE=$(( SECONDS - T0 ))

# ---------------------------------------------------------------- 7. cek akhir
step "7/${STEPS} Cek akhir server baru"
HTTP="$(rssh "curl -s -o /dev/null -w '%{http_code}' --max-time 30 http://127.0.0.1:8069/web/login" 2>/dev/null || echo 000)"
T_TOTAL_DOWN=$(( SECONDS - T_DOWN ))
SNAP_SQL="SELECT (SELECT count(*) FROM ir_module_module WHERE state='installed')||'/'||(SELECT count(*) FROM res_users WHERE active)"
DST_SNAP="$(rsudo "cd / && runuser -u postgres -- psql -d '${DB}' -Atqc \"${SNAP_SQL}\"" 2>/dev/null | tr -d '[:space:]')"
printf '  %-30s %-18s %s\n' "" "sumber" "tujuan"
printf '  %-30s %-18s %s\n' "modul terinstal / user aktif" "${INV_MODULES:-?}/${INV_USERS:-?}" "${DST_SNAP:-?}"
printf '  %-30s %-18s %s\n' "HTTP /web/login" "-" "$HTTP"
[[ "$HTTP" =~ ^(200|303)$ ]] || die "Odoo di tujuan belum merespons HTTP (kode ${HTTP}). Cek di tujuan: journalctl -u ${ODOO_SERVICE} -n 50. Server ini tidak diubah$([[ "$CUTOVER" == 1 ]] && echo ' (Odoo dinyalakan lagi)')."
[[ "${INV_MODULES:-?}/${INV_USERS:-?}" == "$DST_SNAP" ]] || warn "Jumlah modul/user sumber & tujuan berbeda — periksa sebelum dipakai"
EXT_HTTP="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${R_HOST}:8069/web/login" 2>/dev/null || echo 000)"
[[ "$EXT_HTTP" =~ ^(200|303)$ ]] || \
  warn "Port 8069 di ${R_HOST} tidak bisa diakses dari server ini (firewall/reverse proxy?) — cek dari browser"

# Konfigurasi yang masih menunjuk ke server lama (integrasi, webhook) — informasi saja.
# Endpoint ".../odoo-server-disabled" adalah buatan hardening toolkit sendiri, bukan temuan.
IP_RE="$(printf '%s\n' 127.0.0.1 $INV_HOST_IPS | sed 's/\./\\./g' | paste -sd'|')"
HOST_RE="$(printf '%s\n' localhost "$(hostname)" | sed 's/\./\\./g' | paste -sd'|')"
printf '%s\n' "SELECT '    ' || key || ' = ' || left(value, 70) FROM ir_config_parameter WHERE (value ~ '(^|[^0-9.])(${IP_RE})([^0-9.]|\$)' OR value ~ '(//|@)(${HOST_RE})([:/]|\$)') AND key <> 'web.base.url' AND value !~ '(odoo-server-disabled|publisher-warranty-disabled)' ORDER BY key LIMIT 12;" | \
  rssh "cat > '${R_DIR}/refs.sql'" 2>/dev/null || true
OLD_REFS="$(rsudo "cat '${R_DIR}/refs.sql' | (cd / && runuser -u postgres -- psql -d '${DB}' -Atq)" 2>/dev/null || true)"

if [[ "$KEEP_REMOTE" != "1" ]]; then
  rsudo "rm -rf '${R_DIR}'" >/dev/null 2>&1 || rssh "rm -rf '${R_DIR}'" || true
fi

SUCCESS=1
if [[ "$CUTOVER" == "1" ]]; then
  systemctl disable "${ODOO_SERVICE}" >/dev/null 2>&1 || true
  log "Odoo di server ini DIMATIKAN & dinonaktifkan (cutover). Nyalakan lagi: systemctl enable --now ${ODOO_SERVICE}"
fi

echo
log "MIGRASI SELESAI dalam $(fmt_duration $(( SECONDS - T_START )))"
echo "  Server baru : ${SHOW_URL}/web/login  (langsung: http://${R_HOST}:8069)"
echo "  Database    : ${DB}"
echo "  Waktu       : dump $(fmt_duration "$T_DUMP") + kirim $(fmt_duration "$T_SYNC") + restore/verifikasi $(fmt_duration "$T_RESTORE")"
if [[ "$CUTOVER" == "1" ]]; then
  echo "  Downtime    : $(fmt_duration "$T_TOTAL_DOWN")"
  echo "  Server lama : database, filestore & addons TIDAK dihapus (cadangan / rollback)"
else
  echo "  Perkiraan downtime bila --cutover: ~$(fmt_duration "$T_TOTAL_DOWN") (sejak Odoo dihentikan sampai server baru siap)"
  echo "  Catatan     : Odoo di server ini MASIH JALAN. Transaksi setelah dump tidak ikut pindah."
  [[ "$NEUTRALIZE" == "1" ]] && \
    echo "                Salinan di server baru DINETRALKAN (cron/email mati) — hanya untuk diperiksa."
  echo "                Pindah final: odoo-toolkit migrate ${TARGET}${SSH_PORT:+ -p ${SSH_PORT}}${SSH_KEY:+ -i ${SSH_KEY}} --cutover"
fi
echo "  Dump lokal  : ${STAGE}/database.dump ($(human_bytes "$(stat -c %s "${STAGE}/database.dump" 2>/dev/null || echo 0)")) — hapus bila tidak diperlukan: rm -rf ${MIG_DIR}"
if [[ -n "$OLD_REFS" ]]; then
  echo "  Parameter sistem yang masih menunjuk ke server lama / localhost (cek integrasinya):"
  printf '%s\n' "$OLD_REFS"
fi
if [[ -z "$NEW_URL" ]]; then
  echo "  Langkah lanjut: arahkan DNS / reverse proxy ${OLD_URL:-} ke ${R_HOST}"
fi

}

if [[ -n "$MIG_LOG" ]]; then
  # Pekerja di process group TERSENDIRI. Mengabaikan SIGHUP saja tidak cukup: saat sesi
  # terminal operator benar-benar tertutup, sudo (mode pty) mengirim SIGTERM/SIGKILL ke process
  # group perintahnya. Induk di bawah ini boleh ikut mati; pekerja tetap jalan sampai selesai
  # dan menulis ke log. Ctrl-C (SIGINT ke induk) tetap membatalkan pekerja.
  VIEWER_PID="$TAIL_PID"
  TAIL_PID=""
  trap - EXIT
  set -m
  ( set +m; trap cleanup EXIT; trap 'exit 143' TERM; run_migration ) &
  WORKER=$!
  set +m
  trap 'kill -TERM -- "-${WORKER}" 2>/dev/null || true' INT
  WORKER_RC=0
  wait "$WORKER" || WORKER_RC=$?
  while kill -0 "$WORKER" 2>/dev/null; do
    WORKER_RC=0
    wait "$WORKER" || WORKER_RC=$?
  done
  sleep 1.5   # beri waktu penampil log mencetak baris terakhir
  if [[ -n "$VIEWER_PID" ]]; then
    kill "$VIEWER_PID" 2>/dev/null || true
  fi
  exit "$WORKER_RC"
else
  run_migration
fi
