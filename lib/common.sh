#!/usr/bin/env bash
# Shared helpers — Odoo Toolkit (https://github.com/...)
[[ -n "${_ODOO_TOOLKIT_COMMON_LOADED:-}" ]] && return 0
_ODOO_TOOLKIT_COMMON_LOADED=1

if [[ -z "${TOOLKIT_ROOT:-}" ]]; then
  TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
SCRIPTS_ROOT="${SCRIPTS_ROOT:-${TOOLKIT_ROOT}/scripts}"

INSTALL_DIR="${INSTALL_DIR:-/opt/odoo-toolkit}"
ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
ODOO_SERVICE="${ODOO_SERVICE:-odoo}"
ODOO_USER="${ODOO_USER:-odoo}"
OUTPUT_DIR="${OUTPUT_DIR:-/var/backups/odoo-toolkit}"
STOP_ODOO="${STOP_ODOO:-1}"
APPLY_HARDENING="${APPLY_HARDENING:-1}"
EGRESS_MODE="${EGRESS_MODE:-whitelist}"
WHITELIST_FILE="${WHITELIST_FILE:-/etc/odoo/egress-whitelist.conf}"
BUNDLE_FORMAT="odoo-toolkit-v1"
TOOLKIT_CONF="${TOOLKIT_CONF:-/etc/odoo/toolkit.conf}"

log() { printf '[odoo-toolkit] %s\n' "$*"; }
die() { log "ERROR: $*"; exit 1; }

need_root() {
  [[ "${EUID}" -eq 0 ]] || die "Jalankan sebagai root (sudo)"
}

load_config() {
  local f
  for f in \
    "${TOOLKIT_ROOT}/config/toolkit.conf.example" \
    "${TOOLKIT_ROOT}/toolkit.local.conf" \
    "${TOOLKIT_CONF}" \
    /etc/odoo/migrate.conf
  do
    [[ -f "$f" ]] || continue
    # example file: only defaults, skip empty assignments noise — still useful for docs
    [[ "$f" == *".example" ]] && continue
    # shellcheck disable=SC1090
    source "$f"
  done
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
  su -s /bin/bash postgres -c "$(printf '%q ' pg_dump -Fc -p "$(db_port)" -f "$out" "$db")"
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
