#!/usr/bin/env bash
# Shared helpers — Odoo Toolkit
[[ -n "${_ODOO_TOOLKIT_COMMON_LOADED:-}" ]] && return 0
_ODOO_TOOLKIT_COMMON_LOADED=1

if [[ -z "${TOOLKIT_ROOT:-}" ]]; then
  TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
SCRIPTS_ROOT="${SCRIPTS_ROOT:-${TOOLKIT_ROOT}/scripts}"

# Variabel yang diset lewat environment (mis. DB=x odoo-toolkit export) harus menang
# atas nilai di toolkit.conf. Catat sebelum default & config diterapkan.
_OTK_ENV_KEYS=(DB DATA_DIR OUTPUT_DIR STOP_ODOO APPLY_HARDENING EGRESS_MODE EGRESS_LAN_CIDR
  NEW_BASE_URL INSTALL_DIR ODOO_CONF ODOO_SERVICE ODOO_USER ODOO_DEB WHITELIST_FILE
  ZSTD_LEVEL DUMP_COMPRESS RESTORE_JOBS VERIFY)
declare -A _OTK_ENV_OVERRIDES=()
for _k in "${_OTK_ENV_KEYS[@]}"; do
  if [[ -n "${!_k+x}" ]] && declare -p "$_k" 2>/dev/null | grep -q '^declare -[a-zA-Z]*x'; then
    _OTK_ENV_OVERRIDES[$_k]="${!_k}"
  fi
done
unset _k

INSTALL_DIR="${INSTALL_DIR:-/opt/odoo-toolkit}"
ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
ODOO_SERVICE="${ODOO_SERVICE:-odoo}"
ODOO_USER="${ODOO_USER:-odoo}"
OUTPUT_DIR="${OUTPUT_DIR:-/var/backups/odoo-toolkit}"
STOP_ODOO="${STOP_ODOO:-1}"
APPLY_HARDENING="${APPLY_HARDENING:-1}"
EGRESS_MODE="${EGRESS_MODE:-whitelist}"
WHITELIST_FILE="${WHITELIST_FILE:-/etc/odoo/egress-whitelist.conf}"
# shellcheck disable=SC2034
BUNDLE_FORMAT="odoo-toolkit-v1"
TOOLKIT_CONF="${TOOLKIT_CONF:-/etc/odoo/toolkit.conf}"
DRY_RUN="${DRY_RUN:-0}"
FORCE="${FORCE:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
# Level zstd untuk arsip filestore/addons/bundle. 3 = cepat & hemat RAM; level tinggi (mis. 19)
# memakai ratusan MB per thread dan bisa memicu OOM di server yang RAM-nya sudah penuh.
ZSTD_LEVEL="${ZSTD_LEVEL:-3}"
# Kompresi pg_dump: auto (zstd bila pg_dump >= 16, selain itu gzip) | gzip | zstd | none
DUMP_COMPRESS="${DUMP_COMPRESS:-auto}"
# Jumlah job paralel pg_restore (kosong = otomatis dari jumlah CPU, maks 8)
RESTORE_JOBS="${RESTORE_JOBS:-}"
# VERIFY=0 mematikan hitung-verifikasi (jumlah baris tiap tabel + sidik jari data)
VERIFY="${VERIFY:-1}"

# shellcheck source=ui.sh
# shellcheck disable=SC1091
[[ -f "${TOOLKIT_ROOT}/lib/ui.sh" ]] && source "${TOOLKIT_ROOT}/lib/ui.sh"

toolkit_version() {
  local f="${TOOLKIT_ROOT}/VERSION"
  if [[ -f "$f" ]]; then
    tr -d '[:space:]' < "$f"
  else
    echo "0.0.0-dev"
  fi
}

log() {
  if [[ -n "${OTK_CYAN:-}" ]]; then
    printf '%s[odoo-toolkit]%s %s\n' "${OTK_CYAN}" "${OTK_NC}" "$*"
  else
    printf '[odoo-toolkit] %s\n' "$*"
  fi
}
die() {
  if [[ -n "${OTK_RED:-}" ]]; then
    printf '%s[odoo-toolkit]%s %sERROR:%s %s\n' "${OTK_CYAN}" "${OTK_NC}" "${OTK_RED}" "${OTK_NC}" "$*"
  else
    log "ERROR: $*"
  fi
  exit 1
}

warn() {
  if [[ -n "${OTK_YELLOW:-}" ]]; then
    printf '%s[odoo-toolkit]%s %sWARNING:%s %s\n' "${OTK_CYAN}" "${OTK_NC}" "${OTK_YELLOW}" "${OTK_NC}" "$*" >&2
  else
    printf '[odoo-toolkit] WARNING: %s\n' "$*" >&2
  fi
}

# Kotak peringatan multi-baris: warn_box "Judul" "baris 1" "baris 2" ...
warn_box() {
  local title="$1" line
  shift
  printf '\n%s┌─ %s%s\n' "${OTK_YELLOW:-}" "$title" "${OTK_NC:-}" >&2
  for line in "$@"; do
    printf '%s│%s %s\n' "${OTK_YELLOW:-}" "${OTK_NC:-}" "$line" >&2
  done
  printf '%s└─%s\n\n' "${OTK_YELLOW:-}" "${OTK_NC:-}" >&2
}

# OTK_ALLOW_NONROOT=1 hanya untuk test (tests/e2e-mock.sh) — di server sungguhan wajib root
need_root() {
  [[ "${EUID}" -eq 0 || "${OTK_ALLOW_NONROOT:-0}" == "1" ]] || die "Jalankan sebagai root (sudo)"
}

confirm() {
  local msg="$1"
  [[ "$ASSUME_YES" == "1" || "$FORCE" == "1" ]] && return 0
  [[ -t 0 ]] || die "Butuh konfirmasi. Gunakan --yes atau ASSUME_YES=1"
  read -r -p "${msg} [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]] || die "Dibatalkan"
}

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY-RUN: $*"
    return 0
  fi
  "$@"
}

load_config() {
  local f
  # DB yang sudah ditentukan (env, --db, atau manifest bundle) TIDAK boleh ditimpa
  # oleh DB= di toolkit.conf — bisa menimpa database yang salah saat restore.
  local _keep_db="${DB:-}"
  for f in \
    "${TOOLKIT_ROOT}/config/toolkit.conf.example" \
    "${TOOLKIT_ROOT}/toolkit.local.conf" \
    "${TOOLKIT_CONF}" \
    /etc/odoo/migrate.conf
  do
    [[ -f "$f" ]] || continue
    [[ "$f" == *".example" ]] && continue
    # shellcheck disable=SC1090
    source "$f"
  done
  local _k
  for _k in "${!_OTK_ENV_OVERRIDES[@]}"; do
    printf -v "$_k" '%s' "${_OTK_ENV_OVERRIDES[$_k]}"
  done
  [[ -n "$_keep_db" ]] && DB="$_keep_db"
  INSTALL_DIR="${INSTALL_DIR:-/opt/odoo-toolkit}"
  ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
  ODOO_SERVICE="${ODOO_SERVICE:-odoo}"
  ODOO_USER="${ODOO_USER:-odoo}"
  OUTPUT_DIR="${OUTPUT_DIR:-/var/backups/odoo-toolkit}"
  WHITELIST_FILE="${WHITELIST_FILE:-/etc/odoo/egress-whitelist.conf}"
  SCRIPTS_ROOT="${TOOLKIT_ROOT}/scripts"
  if [[ -d "${INSTALL_DIR}/scripts" ]]; then
    SCRIPTS_ROOT="${INSTALL_DIR}/scripts"
  fi
}

conf_get() {
  local key="$1" file="${2:-$ODOO_CONF}"
  [[ -f "$file" ]] || return 0
  python3 - "$file" "$key" <<'PY'
import sys
from pathlib import Path
path, key = sys.argv[1], sys.argv[2]
for raw in Path(path).read_text(errors="replace").splitlines():
    line = raw.strip()
    if not line or line.startswith((";", "#", "[")):
        continue
    if "=" not in line:
        continue
    name, _, value = line.partition("=")
    if name.strip() == key:
        print(value.strip().strip("\"'"))
        break
PY
}

conf_set() {
  local key="$1" value="$2" file="${3:-$ODOO_CONF}"
  python3 - "$file" "$key" "$value" <<'PY'
import re, sys
from pathlib import Path
path, key, val = sys.argv[1:4]
text = Path(path).read_text() if Path(path).exists() else ""
pat = rf'^[ \t]*{re.escape(key)}[ \t]*=.*$'
line = f'{key} = {val}'
if re.search(pat, text, flags=re.M):
    text = re.sub(pat, line, text, count=1, flags=re.M)
else:
    text += f'\n{line}\n'
Path(path).write_text(text)
PY
}

core_addons_path() {
  local p
  for p in \
    /usr/lib/python3/dist-packages/odoo/addons \
    /usr/lib/odoo/addons \
    /opt/odoo/addons
  do
    [[ -d "$p" ]] && { echo "$p"; return 0; }
  done
  echo "/usr/lib/python3/dist-packages/odoo/addons"
}

conf_get_db() {
  local raw db
  raw="$(conf_get dbfilter || true)"
  if [[ -n "$raw" ]]; then
    db="$(printf '%s' "$raw" | sed -E 's/[\^$()]//g')"
    [[ -n "$db" ]] && { echo "$db"; return 0; }
  fi
  return 1
}

detect_primary_db() {
  local db
  db="${DB:-}"
  [[ -n "$db" ]] && { echo "$db"; return 0; }
  db="$(conf_get_db || true)"
  [[ -n "$db" ]] && { echo "$db"; return 0; }
  db="$(psql_as_postgres -Atqc "
    SELECT datname FROM pg_database d
    WHERE datallowconn AND NOT datistemplate AND datname NOT IN ('postgres')
      AND EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                  WHERE n.nspname='public' AND c.relname='ir_module_module')
    ORDER BY pg_database_size(datname) DESC LIMIT 1
  " 2>/dev/null || true)"
  [[ -n "$db" ]] && { echo "$db"; return 0; }
  return 1
}

# data_dir bawaan Odoo bila tidak diset di odoo.conf: ~ODOO_USER/.local/share/Odoo selama
# home user-nya ada (paket .deb: /var/lib/odoo/.local/share/Odoo), selain itu /var/lib/odoo.
odoo_default_data_dir() {
  local home
  home="$(getent passwd "${ODOO_USER}" 2>/dev/null | cut -d: -f6)"
  if [[ -n "$home" && -d "$home" ]]; then
    echo "${home%/}/.local/share/Odoo"
  else
    echo "/var/lib/odoo"
  fi
}

conf_data_dir() {
  local d
  d="${DATA_DIR:-}"
  [[ -n "$d" ]] && { echo "$d"; return 0; }
  d="$(conf_get data_dir || true)"
  [[ -n "$d" && "$d" != "False" ]] && { echo "$d"; return 0; }
  odoo_default_data_dir
}

db_port() {
  local port
  port="$(conf_get db_port || true)"
  [[ "$port" =~ ^[0-9]+$ ]] && echo "$port" || echo "5432"
}

# Jalankan perintah sebagai OS user postgres (peer auth, superuser database).
# OTK_PG_DIRECT=1: jalankan langsung sebagai user saat ini (cluster milik sendiri atau
# PGHOST/PGUSER di environment) — dipakai test/CI, tanpa su.
as_postgres() {
  if [[ "${OTK_PG_DIRECT:-0}" == "1" ]]; then
    "$@"
  else
    su -s /bin/bash postgres -c "cd / && $(printf '%q ' "$@")"
  fi
}

psql_as_postgres() {
  as_postgres psql -p "$(db_port)" "$@"
}

# Versi major client pg_dump/pg_restore yang terpasang (mis. 16)
pg_client_major() {
  local v
  v="$(pg_dump --version 2>/dev/null | grep -oE '[0-9]+' | head -1)"
  [[ -n "$v" ]] && echo "$v"
}

# Metode kompresi dump yang dipakai: zstd | gzip | none
dump_compress_method() {
  local major
  case "${DUMP_COMPRESS:-auto}" in
    gzip|none) echo "$DUMP_COMPRESS" ;;
    zstd*) echo zstd ;;
    *)
      # zstd jauh lebih cepat dari gzip (dump = bagian downtime terbesar); butuh PostgreSQL >= 16
      major="$(pg_client_major || true)"
      if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 16 )); then echo zstd; else echo gzip; fi
      ;;
  esac
}

# pg_dump_as_postgres DB FILE [SNAPSHOT_ID]
pg_dump_as_postgres() {
  local db="$1" out="$2" snapshot="${3:-}"
  local -a args=(pg_dump -Fc -p "$(db_port)")
  case "$(dump_compress_method)" in
    zstd) args+=("--compress=zstd:3") ;;
    none) args+=("--compress=0") ;;
  esac
  [[ -n "$snapshot" ]] && args+=("--snapshot=${snapshot}")
  args+=("$db")
  # Tulis lewat stdout: user postgres tidak punya izin tulis ke folder milik root
  as_postgres "${args[@]}" > "$out"
}

# Folder filestore database. Dicek di data_dir konfigurasi, lalu bawaan Odoo, lalu /var/lib/odoo
# — odoo.conf paket .deb tidak menyetel data_dir sehingga filestore ada di
# ~odoo/.local/share/Odoo, bukan /var/lib/odoo/filestore.
detect_filestore() {
  local db="$1" d p
  local -A seen=()
  for d in "$(conf_data_dir)" "$(odoo_default_data_dir)" /var/lib/odoo; do
    [[ -n "$d" && -z "${seen[$d]:-}" ]] || continue
    seen[$d]=1
    p="${d%/}/filestore/${db}"
    [[ -d "$p" ]] && { echo "$p"; return 0; }
  done
  return 1
}

detect_custom_addons() {
  local path core custom=()
  core="$(core_addons_path)"
  path="$(conf_get addons_path || true)"
  [[ -n "$path" ]] || return 1
  local IFS=','
  read -ra parts <<< "$path"
  local p real core_real
  core_real="$(readlink -f "$core" 2>/dev/null || echo "$core")"
  for p in "${parts[@]}"; do
    p="${p#"${p%%[![:space:]]*}"}"
    p="${p%"${p##*[![:space:]]}"}"
    [[ -z "$p" || ! -d "$p" ]] && continue
    # Bandingkan path nyata: 'core/' atau symlink ke core bukan custom addons
    real="$(readlink -f "$p" 2>/dev/null || echo "$p")"
    [[ "$real" == "$core_real" ]] && continue
    custom+=("${p%/}")
  done
  ((${#custom[@]})) || return 1
  printf '%s\n' "${custom[@]}"
}

detect_lan_cidr() {
  local iface cidr ip
  iface="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)"
  [[ -n "$iface" ]] || return 1
  cidr="$(ip -4 addr show dev "$iface" 2>/dev/null | awk '/inet / {print $2; exit}')"
  [[ -n "$cidr" ]] && { echo "$cidr"; return 0; }
  ip="$(ip -4 addr show dev "$iface" 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]; exit}')"
  [[ -n "$ip" ]] && { echo "${ip%.*}.0/24"; return 0; }
  return 1
}

resolve_lan_cidr() {
  local cidr="${EGRESS_LAN_CIDR:-}"
  [[ -n "$cidr" ]] && { echo "$cidr"; return 0; }
  cidr="$(detect_lan_cidr || true)"
  [[ -n "$cidr" ]] && { echo "$cidr"; return 0; }
  echo "192.168.0.0/16"
}

odoo_pkg_version() {
  dpkg-query -W -f='${Version}' odoo 2>/dev/null || echo "unknown"
}

odoo_service() {
  systemctl "$@" "${ODOO_SERVICE}" 2>/dev/null || systemctl "$@" odoo 2>/dev/null || return 1
}

compress_path() {
  local src="$1" dest="$2"
  if command -v zstd >/dev/null 2>&1; then
    tar -C "$(dirname "$src")" -cf - "$(basename "$src")" | zstd -q -T0 "-${ZSTD_LEVEL:-3}" -o "$dest"
  else
    dest="${dest%.zst}.gz"
    tar -C "$(dirname "$src")" -czf "$dest" "$(basename "$src")"
  fi
  echo "$dest"
}

extract_archive_to() {
  local archive="$1" dest="$2"
  mkdir -p "$dest"
  case "$archive" in
    *.tar.zst) zstd -dc "$archive" | tar -xf - -C "$dest" ;;
    *.tar.gz|*.tgz) tar -xzf "$archive" -C "$dest" ;;
    *) die "Format arsip tidak dikenali: $archive" ;;
  esac
}

ensure_odoo_user() {
  id "${ODOO_USER}" >/dev/null 2>&1 || \
    useradd -r -d /var/lib/odoo -s /usr/sbin/nologin "${ODOO_USER}" 2>/dev/null || true
}

install_toolkit_to() {
  local dest="${1:-$INSTALL_DIR}"
  need_root
  mkdir -p "$dest"
  rsync -a --exclude='.git' "${TOOLKIT_ROOT}/" "${dest}/"
  chmod +x "${dest}/bin/odoo-toolkit" "${dest}/commands/"*.sh "${dest}/scripts/"*.sh 2>/dev/null || true
  ln -sf "${dest}/bin/odoo-toolkit" /usr/local/bin/odoo-toolkit 2>/dev/null || true
  log "Toolkit terpasang di ${dest} (CLI: odoo-toolkit)"
}

# Folder unit systemd (OTK_SYSTEMD_DIR hanya untuk test)
_systemd_dir() {
  echo "${OTK_SYSTEMD_DIR:-/etc/systemd/system}"
}

# _render_unit NAMA_TEMPLATE TUJUAN — salin template scripts/ dengan nama service Odoo terisi
_render_unit() {
  local name="$1" dest="$2" src="${TOOLKIT_ROOT}/scripts/$1"
  [[ -f "$src" ]] || src="${SCRIPTS_ROOT}/${name}"
  [[ -f "$src" ]] || die "Unit template tidak ada: scripts/${name}"
  mkdir -p "$(dirname "$dest")"
  sed "s/@ODOO_SERVICE@/${ODOO_SERVICE}/g" "$src" > "$dest"
  chmod 0644 "$dest"
}

install_egress_block_unit() {
  local dest
  dest="$(_systemd_dir)/odoo-egress-block.service"
  need_root
  _render_unit odoo-egress-block.service "$dest"
  log "Unit systemd: ${dest}"
}

# Odoo tidak boleh berjalan tanpa firewall egress:
#   - drop-in service Odoo: Requires= unit blokir + cek tabel nft sebelum start (dimuat ulang
#     bila hilang; bila gagal dimuat, Odoo tidak start)
#   - penjaga tiap menit yang memuat ulang tabel bila terhapus saat Odoo berjalan
#     (mis. seseorang menjalankan `nft flush ruleset` / service nftables)
install_egress_guard() {
  local dir
  dir="$(_systemd_dir)"
  need_root
  _render_unit odoo-egress-require.conf "${dir}/${ODOO_SERVICE}.service.d/10-egress-block.conf"
  _render_unit odoo-egress-guard.service "${dir}/odoo-egress-guard.service"
  _render_unit odoo-egress-guard.timer "${dir}/odoo-egress-guard.timer"
  log "Odoo bergantung pada firewall egress: ${dir}/${ODOO_SERVICE}.service.d/10-egress-block.conf + penjaga tiap menit"
}

# EGRESS_MODE=off: lepas ketergantungan & penjaga (aturan/unit blokir yang ada tidak disentuh)
remove_egress_guard() {
  local dir dropin
  dir="$(_systemd_dir)"
  dropin="${dir}/${ODOO_SERVICE}.service.d/10-egress-block.conf"
  [[ -e "$dropin" || -e "${dir}/odoo-egress-guard.timer" ]] || return 0
  need_root
  if [[ -z "${OTK_SYSTEMD_DIR:-}" ]]; then
    systemctl disable --now odoo-egress-guard.timer >/dev/null 2>&1 || true
  fi
  rm -f "$dropin" "${dir}/odoo-egress-guard.service" "${dir}/odoo-egress-guard.timer"
  rmdir "${dir}/${ODOO_SERVICE}.service.d" 2>/dev/null || true
  if [[ -z "${OTK_SYSTEMD_DIR:-}" ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  log "Ketergantungan Odoo pada firewall egress dilepas (EGRESS_MODE=off)"
}

db_exists() {
  local db="$1"
  psql_as_postgres -Atqc "SELECT 1 FROM pg_database WHERE datname='${db}'" 2>/dev/null | grep -q 1
}

db_size() {
  local db="$1"
  psql_as_postgres -Atqc "SELECT pg_database_size('${db}')" 2>/dev/null || echo 0
}

dir_size_bytes() {
  du -sb "$1" 2>/dev/null | awk '{print $1}' || echo 0
}

require_space() {
  local path="$1" needed="$2"
  local avail
  avail="$(df -P "$path" 2>/dev/null | awk 'NR==2 {print $4}')" || return 0
  [[ -n "$avail" && "$avail" =~ ^[0-9]+$ ]] || return 0
  if (( avail * 1024 < needed )); then
    die "Ruang disk tidak cukup di ${path}: butuh ~$((needed/1024/1024))MB, tersedia $((avail/1024))MB"
  fi
}

odoo_major_version() {
  local v
  v="$(odoo_pkg_version)"
  [[ "$v" =~ ^([0-9]+) ]] && echo "${BASH_REMATCH[1]}" || echo ""
}

check_odoo_version_compat() {
  local expected="$1"
  local actual
  actual="$(odoo_pkg_version)"
  [[ "$actual" == "unknown" ]] && return 0
  local exp_major act_major
  exp_major="${expected%%.*}"
  act_major="${actual%%.*}"
  if [[ "$exp_major" != "$act_major" ]]; then
    die "Versi Odoo tidak cocok: bundle=${expected}, terpasang=${actual}. Install versi major yang sama."
  fi
  if [[ "$expected" != "$actual" ]]; then
    log "WARNING: versi minor beda (bundle=${expected}, terpasang=${actual}) — lanjutkan dengan hati-hati"
  fi
}

validate_db_name() {
  local db="$1"
  [[ "$db" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*$ ]] || die "Nama database tidak valid: ${db}"
}

http_wait() {
  local url="$1" max="${2:-60}" i code
  for ((i=1; i<=max; i++)); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || echo 000)"
    [[ "$code" =~ ^(200|302|303)$ ]] && return 0
    sleep 2
  done
  return 1
}

human_bytes() {
  local b="${1:-0}"
  python3 -c 'import sys
b=float(sys.argv[1])
for u in ("B","KB","MB","GB","TB"):
    if b < 1024 or u == "TB":
        print(f"{b:.1f} {u}" if u != "B" else f"{int(b)} B"); break
    b /= 1024' "$b"
}

# Byte kosong pada filesystem yang memuat $1 (naik ke parent jika path belum ada)
free_bytes() {
  local path="$1"
  while [[ ! -e "$path" && "$path" != "/" ]]; do path="$(dirname "$path")"; done
  df -PB1 "$path" 2>/dev/null | awk 'NR==2 {print $4}'
}

# Petunjuk perbesar disk bila volume group LVM masih punya ruang kosong
lvm_free_hint() {
  local path="$1" dev vg_free lv
  command -v vgs >/dev/null 2>&1 || return 0
  dev="$(df -P "$path" 2>/dev/null | awk 'NR==2 {print $1}')"
  [[ "$dev" == /dev/mapper/* || "$dev" == /dev/*/* ]] || return 0
  lv="$(lvs --noheadings -o lv_path "$dev" 2>/dev/null | tr -d ' ')" || return 0
  [[ -n "$lv" ]] || return 0
  vg_free="$(vgs --noheadings --units b --nosuffix -o vg_free "$(lvs --noheadings -o vg_name "$dev" 2>/dev/null | tr -d ' ')" 2>/dev/null | tr -d ' ' | cut -d. -f1)"
  [[ "$vg_free" =~ ^[0-9]+$ ]] && (( vg_free > 1073741824 )) || return 0
  echo "LVM masih punya $(human_bytes "$vg_free") kosong → sudo lvextend -r -l +100%FREE ${lv}"
}

# Benar bila dua path berada di filesystem yang sama (path yang belum ada: pakai induknya)
same_filesystem() {
  local a="$1" b="$2" da db
  while [[ ! -e "$a" && "$a" != "/" ]]; do a="$(dirname "$a")"; done
  while [[ ! -e "$b" && "$b" != "/" ]]; do b="$(dirname "$b")"; done
  da="$(df -P "$a" 2>/dev/null | awk 'NR==2 {print $1}')"
  db="$(df -P "$b" 2>/dev/null | awk 'NR==2 {print $1}')"
  [[ -n "$da" && "$da" == "$db" ]]
}

# ensure_space PATH BYTES "keterangan" — die dengan petunjuk bila kurang
ensure_space() {
  local path="$1" needed="$2" what="${3:-data}" avail hint
  avail="$(free_bytes "$path")"
  [[ "$avail" =~ ^[0-9]+$ ]] || return 0
  if (( avail < needed )); then
    hint="$(lvm_free_hint "$path" || true)"
    warn_box "Ruang disk tidak cukup" \
      "Untuk ${what} butuh sekitar $(human_bytes "$needed") di ${path}" \
      "Tersedia: $(human_bytes "$avail")" \
      ${hint:+"$hint"}
    [[ "$FORCE" == "1" ]] && { warn "--force: tetap lanjut"; return 0; }
    die "Ruang disk kurang. Tambah disk lalu ulangi (atau --force untuk tetap lanjut)."
  fi
  log "Ruang disk OK: butuh ~$(human_bytes "$needed"), tersedia $(human_bytes "$avail") (${what})"
}

# Benar jika ODOO_USER adalah akun login manusia (uid >= 1000 dengan shell login).
# Firewall egress berbasis uid akan ikut memblokir sesi SSH/tool milik user ini.
odoo_user_is_login_user() {
  local user="${1:-$ODOO_USER}" entry uid shell
  entry="$(getent passwd "$user" 2>/dev/null)" || return 1
  uid="$(cut -d: -f3 <<<"$entry")"
  shell="$(cut -d: -f7 <<<"$entry")"
  [[ "$uid" =~ ^[0-9]+$ ]] || return 1
  (( uid >= 1000 && uid < 60000 )) || return 1
  case "$shell" in
    */nologin|*/false|"") return 1 ;;
  esac
  return 0
}

# apt-get install dengan retry: update + --fix-missing, lalu mirror cadangan sementara
# (mis. mirror lokal balas 403). Tidak mengubah /etc/apt/sources.list*.
APT_FALLBACK_MIRROR="${APT_FALLBACK_MIRROR:-http://archive.ubuntu.com/ubuntu/}"
apt_install() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y "$@" && return 0
  warn "apt-get install gagal — coba apt-get update + --fix-missing"
  apt-get update -qq || true
  apt-get install -y --fix-missing "$@" && return 0
  [[ -n "$APT_FALLBACK_MIRROR" ]] || return 1
  warn "Masih gagal (mirror mungkin menolak / 403). Coba mirror cadangan: ${APT_FALLBACK_MIRROR}"
  local tmp f
  tmp="$(mktemp -d)"
  mkdir -p "${tmp}/sources.list.d"
  for f in /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list /etc/apt/sources.list; do
    [[ -s "$f" ]] || continue
    sed -E "s#https?://[a-z]{2}\.archive\.ubuntu\.com/ubuntu/?#${APT_FALLBACK_MIRROR}#g" "$f" \
      > "${tmp}/sources.list.d/$(basename "$f" | sed 's/^sources\.list$/main.list/')"
  done
  local -a opts=(-o "Dir::Etc::sourcelist=/dev/null" -o "Dir::Etc::sourceparts=${tmp}/sources.list.d")
  local rc=0
  apt-get "${opts[@]}" update -qq && apt-get "${opts[@]}" install -y "$@" || rc=$?
  rm -rf "$tmp"
  if [[ "$rc" -ne 0 ]]; then
    warn_box "Gagal memasang paket: $*" \
      "Cek koneksi/mirror apt. Ganti mirror di /etc/apt/sources.list.d/ubuntu.sources" \
      "lalu jalankan: sudo apt-get update && sudo apt-get install -f"
    return 1
  fi
  log "Terpasang lewat mirror cadangan (${APT_FALLBACK_MIRROR})"
}

# Python dependency yang sering hilang di Ubuntu 24.04 (lxml >= 5.2 memisahkan html.clean)
ensure_odoo_python_deps() {
  if ! python3 -c 'import lxml.html.clean' >/dev/null 2>&1; then
    log "lxml.html.clean terpisah (lxml >= 5.2 / Ubuntu 24.04) — pasang python3-lxml-html-clean"
    apt_install python3-lxml-html-clean || \
      warn "python3-lxml-html-clean gagal dipasang — Odoo 16 tidak akan bisa start"
  fi
}

# Cek Odoo bisa di-import (deteksi dependency Python yang hilang sebelum service gagal)
odoo_import_check() {
  local out
  if out="$(cd / && python3 -c 'import odoo, odoo.tools.mail, odoo.modules' 2>&1)"; then
    return 0
  fi
  warn_box "Odoo gagal di-import oleh Python" "$(tail -n 2 <<<"$out")" \
    "Pasang paket yang disebut di atas (apt), lalu: sudo systemctl restart ${ODOO_SERVICE}"
  return 1
}

# Tampilkan penyebab bila service Odoo gagal start
odoo_service_diagnose() {
  local lines
  odoo_service is-active >/dev/null 2>&1 && return 0
  lines="$(journalctl -u "${ODOO_SERVICE}" --no-pager -n 40 2>/dev/null | grep -E 'Error|error:|Exception' | tail -n 3 || true)"
  warn_box "Service ${ODOO_SERVICE} tidak aktif" \
    "${lines:-Lihat: journalctl -u ${ODOO_SERVICE} -n 50}" \
    "Detail: journalctl -u ${ODOO_SERVICE} -n 50 --no-pager"
  return 1
}

host_ip() {
  hostname -I 2>/dev/null | awk '{print $1}'
}

# RAM yang masih bisa dipakai (MB)
mem_available_mb() {
  awk '/^MemAvailable:/ {printf "%d\n", $2 / 1024; exit}' /proc/meminfo 2>/dev/null
}

# Durasi ramah-baca: fmt_duration 3725 -> "1 jam 2 mnt"
fmt_duration() {
  local s="${1:-0}"
  if (( s >= 3600 )); then
    printf '%d jam %d mnt\n' $(( s / 3600 )) $(( s % 3600 / 60 ))
  elif (( s >= 60 )); then
    printf '%d mnt %d dtk\n' $(( s / 60 )) $(( s % 60 ))
  else
    printf '%d dtk\n' "$s"
  fi
}

# Berhenti bila RAM server hampir habis. Dump/rsync/kompresi di server yang memorinya sudah
# penuh (swap habis) bisa membuat seluruh server macet — lebih aman menolak dari awal.
memory_guard() {
  local min="${1:-300}" avail swap_free top
  avail="$(mem_available_mb || true)"
  [[ "$avail" =~ ^[0-9]+$ ]] || return 0
  (( avail >= min )) && return 0
  swap_free="$(awk '/^SwapFree:/ {printf "%d", $2 / 1024; exit}' /proc/meminfo 2>/dev/null || echo '?')"
  top="$(ps -eo rss,comm --sort=-rss 2>/dev/null | awk 'NR>=2 && NR<=4 {printf "%s %d MB; ", $2, $1/1024}')"
  warn_box "RAM server ini hampir habis: ${avail} MB tersedia (swap kosong ${swap_free} MB)" \
    "Menjalankan dump/sinkron dalam kondisi ini berisiko membuat server macet total." \
    "Pemakai memori terbesar: ${top}" \
    "Bebaskan memori dulu (mis. restart service yang bocor), lalu ulangi."
  [[ "$FORCE" == "1" ]] && { warn "--force: tetap lanjut walau RAM hampir habis"; return 0; }
  die "RAM tidak cukup aman untuk melanjutkan (butuh >= ${min} MB tersedia; --force untuk memaksa)"
}

# Tampilkan ukuran file yang sedang ditulis, tiap N detik, sampai proses induknya berhenti.
# Pakai: progress_watch FILE "label" & ; PROG=$! ; ... ; kill "$PROG"
progress_watch() {
  local file="$1" label="$2" every="${3:-30}" start=$SECONDS size
  # sleep tidak boleh memegang stdout: pipa (ssh/tee) baru tertutup setelah semua pemegangnya selesai
  while sleep "$every" </dev/null >/dev/null 2>&1; do
    size="$(stat -c %s "$file" 2>/dev/null || echo 0)"
    log "  ${label}: $(human_bytes "$size") ($(fmt_duration $(( SECONDS - start ))))"
  done
}
