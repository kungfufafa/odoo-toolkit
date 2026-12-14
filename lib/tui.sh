#!/usr/bin/env bash
# TUI menu data and pure helpers (safe to source in tests).
[[ -n "${_ODOO_TOOLKIT_TUI_LOADED:-}" ]] && return 0
_ODOO_TOOLKIT_TUI_LOADED=1

if [[ -z "${TOOLKIT_ROOT:-}" ]]; then
  TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

TUI_MENU_COUNT=9

tui_menu_title() {
  case "$1" in
    1) echo "Status" ;;
    2) echo "Setup" ;;
    3) echo "Database baru" ;;
    4) echo "Backup / Pindah" ;;
    5) echo "Restore" ;;
    6) echo "Hardening" ;;
    7) echo "Konfigurasi" ;;
    8) echo "Perawatan" ;;
    9) echo "Bantuan" ;;
    *) echo "" ;;
  esac
}

tui_menu_desc() {
  case "$1" in
    1) echo "Kesehatan Odoo, database, dan hardening" ;;
    2) echo "Pasang PostgreSQL + Odoo dari file .deb" ;;
    3) echo "Buat database baru (modul, demo, password)" ;;
    4) echo "Export bundle, atau pindahkan Odoo ke server lain via SSH" ;;
    5) echo "Restore bundle + URL baru" ;;
    6) echo "Blok phone-home, IAP, egress whitelist" ;;
    7) echo "Tulis /etc/odoo/toolkit.conf" ;;
    8) echo "Scan outbound, recover, perbaiki assets" ;;
    9) echo "Cara pakai CLI & flag" ;;
    *) echo "" ;;
  esac
}

tui_init_db_args() {
  local db="$1" modules="$2" demo="$3"
  printf '%s\n' --db "$db" --modules "$modules"
  [[ "$demo" == "1" ]] && printf '%s\n' --demo
}

tui_list_bundles() {
  local dir="${1:-}"
  local f
  local -a files=()
  [[ -n "$dir" && -d "$dir" ]] || return 0
  shopt -s nullglob
  files=("${dir}"/odoo-toolkit-*.tar.zst "${dir}"/odoo-toolkit-*.tar.gz "${dir}"/*.zip)
  shopt -u nullglob
  for f in "${files[@]}"; do
    [[ -f "$f" ]] && printf '%s\n' "$f"
  done
}

tui_valid_ssh_target() {
  [[ "${1:-}" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+$ ]]
}

tui_migrate_args() {
  local target="$1" port="$2" key="$3" url="$4" cutover="$5"
  printf '%s\n' "$target"
  [[ -n "$port" && "$port" != "22" ]] && printf '%s\n' --port "$port"
  [[ -n "$key" ]] && printf '%s\n' --identity "$key"
  [[ -n "$url" ]] && printf '%s\n' --base-url "$url"
  [[ "$cutover" == "1" ]] && printf '%s\n' --cutover
  return 0
}

tui_valid_db_name() {
  [[ "${1:-}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*$ ]]
}

tui_valid_egress() {
  case "$1" in
    whitelist|strict|off) return 0 ;;
    *) return 1 ;;
  esac
}

tui_index_from_key() {
  local key="$1"
  case "$key" in
    CHAR:[1-9]) printf '%s\n' "${key#CHAR:}"; return 0 ;;
    *) return 1 ;;
  esac
}

tui_status_strip() {
  local ver="?" db="—" svc="mati" cfg="belum"
  if declare -F odoo_pkg_version >/dev/null 2>&1; then
    ver="$(odoo_pkg_version)"
  fi
  if [[ -n "${DB:-}" ]]; then
    db="$DB"
  elif declare -F conf_get_db >/dev/null 2>&1; then
    db="$(conf_get_db 2>/dev/null || echo "—")"
    [[ -n "$db" ]] || db="—"
  fi
  if declare -F odoo_service >/dev/null 2>&1 && odoo_service is-active >/dev/null 2>&1; then
    svc="aktif"
  fi
  if [[ -n "${TOOLKIT_CONF:-}" && -f "${TOOLKIT_CONF}" ]]; then
    cfg="ada"
  fi
  printf 'Odoo %s  ·  DB %s  ·  service %s  ·  config %s' "$ver" "$db" "$svc" "$cfg"
}

tui_render_menu() {
  local selected="${1:-1}" i sel
  ui_banner
  printf '  %s%s%s\n\n' "${OTK_GRAY}" "$(tui_status_strip)" "${OTK_NC}"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '  %sMode DRY-RUN — tidak ada perubahan%s\n\n' "${OTK_YELLOW}" "${OTK_NC}"
  fi
  for ((i = 1; i <= TUI_MENU_COUNT; i++)); do
    sel=0
    [[ "$i" -eq "$selected" ]] && sel=1
    ui_menu_option "$i" "$(tui_menu_title "$i")" "$(tui_menu_desc "$i")" "$sel"
  done
  printf '\n  %s↑↓ atau j/k  ·  Enter  ·  1–9  ·  ? bantuan  ·  Q keluar%s\n' "${OTK_GRAY}" "${OTK_NC}"
}
