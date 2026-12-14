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
  NEW_BASE_URL INSTALL_DIR ODOO_CONF ODOO_SERVICE ODOO_USER ODOO_DEB WHITELIST_FILE)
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

need_root() {
  [[ "${EUID}" -eq 0 ]] || die "Jalankan sebagai root (sudo)"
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

conf_data_dir() {
  local d
  d="${DATA_DIR:-}"
  [[ -n "$d" ]] && { echo "$d"; return 0; }
  d="$(conf_get data_dir || true)"
  [[ -n "$d" ]] && { echo "$d"; return 0; }
  echo "/var/lib/odoo"
}

db_port() {
  local port
  port="$(conf_get db_port || true)"
  [[ "$port" =~ ^[0-9]+$ ]] && echo "$port" || echo "5432"
}

psql_as_postgres() {
  local -a args=(-p "$(db_port)")
  args+=("$@")
  su -s /bin/bash postgres -c "$(printf '%q ' psql "${args[@]}")"
}

pg_dump_as_postgres() {
  local db="$1" out="$2"
  # Tulis lewat stdout: user postgres tidak punya izin tulis ke folder milik root
  su -s /bin/bash postgres -c "$(printf '%q ' pg_dump -Fc -p "$(db_port)" "$db")" > "$out"
}

detect_filestore() {
  local db="$1" p
  p="$(conf_data_dir)/filestore/${db}"
  [[ -d "$p" ]] && { echo "$p"; return 0; }
  return 1
}

detect_custom_addons() {
  local path core custom=()
  core="$(core_addons_path)"
  path="$(conf_get addons_path || true)"
  [[ -n "$path" ]] || return 1
  local IFS=','
  read -ra parts <<< "$path"
  local p
  for p in "${parts[@]}"; do
    p="${p#"${p%%[![:space:]]*}"}"
    p="${p%"${p##*[![:space:]]}"}"
    [[ -z "$p" || "$p" == "$core" || ! -d "$p" ]] && continue
    custom+=("$p")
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
    tar -C "$(dirname "$src")" -cf - "$(basename "$src")" | zstd -T0 -19 -o "$dest"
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

install_egress_block_unit() {
  local src="${TOOLKIT_ROOT}/scripts/odoo-egress-block.service"
  local dest="/etc/systemd/system/odoo-egress-block.service"
  [[ -f "$src" ]] || src="${SCRIPTS_ROOT}/odoo-egress-block.service"
  [[ -f "$src" ]] || die "Unit template tidak ada: scripts/odoo-egress-block.service"
  need_root
  sed "s/@ODOO_SERVICE@/${ODOO_SERVICE}/g" "$src" > "$dest"
  chmod 0644 "$dest"
  log "Unit systemd: ${dest}"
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
