#!/usr/bin/env bash
# Interactive TUI — Mole-style menu + wizards over existing commands.
set -euo pipefail
TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
# shellcheck disable=SC1091
source "${TOOLKIT_ROOT}/lib/common.sh"
# shellcheck source=../lib/ui.sh
# shellcheck disable=SC1091
source "${TOOLKIT_ROOT}/lib/ui.sh"
# shellcheck source=../lib/tui.sh
# shellcheck disable=SC1091
source "${TOOLKIT_ROOT}/lib/tui.sh"
load_config

tui_require_root() {
  if [[ "${EUID}" -eq 0 ]]; then
    return 0
  fi
  printf '\n'
  ui_warn "Perintah ini butuh root. Jalankan ulang: sudo odoo-toolkit"
  ui_pause
  return 1
}

tui_run_cmd() {
  local rc=0
  printf '\n'
  if ! bash "${TOOLKIT_ROOT}/commands/${1}.sh" "${@:2}"; then
    rc=$?
  fi
  if [[ "$rc" -eq 0 ]]; then
    printf '\n'
    ui_ok "Selesai."
  else
    printf '\n'
    ui_err "Gagal (kode ${rc})."
  fi
  ui_pause
  return 0
}

tui_heading() {
  ui_clear
  ui_banner
  printf '%s%s%s\n\n' "${OTK_BOLD}" "$1" "${OTK_NC}"
}

tui_action_status() {
  tui_heading "Status server"
  bash "${TOOLKIT_ROOT}/commands/status.sh" || true
  ui_pause
}

tui_action_setup() {
  tui_require_root || return 0
  tui_heading "Setup server baru"
  printf 'Butuh file .deb Odoo 16 (Community/Enterprise — sediakan sendiri).\n\n'
  local deb
  deb="$(ui_ask "Path file .deb Odoo" "${ODOO_DEB:-}")" || return 0
  printf '\n'
  if [[ -z "$deb" ]]; then
    ui_err "Path .deb wajib diisi."
    ui_pause
    return 0
  fi
  if [[ ! -f "$deb" ]]; then
    ui_err "File tidak ditemukan: ${deb}"
    ui_pause
    return 0
  fi
  printf 'Akan menjalankan: odoo-toolkit setup %s\n' "$deb"
  ui_ask_yesno "Lanjutkan" "Y" || return 0
  ASSUME_YES=1 tui_run_cmd setup "$deb"
}

tui_action_init_db() {
  tui_require_root || return 0
  tui_heading "Database baru"
  local db modules demo=0 pass demo_label
  db="$(ui_ask "Nama database" "${DB:-production}")" || return 0
  printf '\n'
  modules="$(ui_ask "Modul (pisah koma)" "${INIT_MODULES:-base}")" || return 0
  printf '\n'
  if ui_ask_yesno "Sertakan data demo" "n"; then
    demo=1
    demo_label="ya"
  else
    demo_label="tidak"
  fi
  printf '\n'
  pass="$(ui_ask_secret "Password admin (kosong = generate acak)")" || return 0
  printf '\nRingkasan:\n'
  printf '  DB       : %s\n' "$db"
  printf '  Modul    : %s\n' "$modules"
  printf '  Demo     : %s\n' "$demo_label"
  printf '  Password : %s\n' "$([[ -n "$pass" ]] && echo "(diset)" || echo "(acak)")"
  printf '\n'
  ui_ask_yesno "Lanjutkan" "Y" || return 0
  local -a args=()
  mapfile -t args < <(tui_init_db_args "$db" "$modules" "$demo")
  ADMIN_PASSWORD="$pass" ASSUME_YES=1 tui_run_cmd init-db "${args[@]}"
}

tui_action_export() {
  tui_require_root || return 0
  tui_heading "Backup / export"
  local db out detected=""
  if declare -F detect_primary_db >/dev/null 2>&1; then
    detected="$(detect_primary_db 2>/dev/null || true)"
  fi
  db="$(ui_ask "Database" "${DB:-${detected}}")" || return 0
  printf '\n'
  out="$(ui_ask "Folder output" "${OUTPUT_DIR}")" || return 0
  printf '\nAkan export database %s ke %s\n' "$db" "$out"
  ui_ask_yesno "Lanjutkan" "Y" || return 0
  ASSUME_YES=1 DB="$db" tui_run_cmd export "$out"
}

tui_action_restore() {
  tui_require_root || return 0
  tui_heading "Restore / migrasi"
  local bundle url i choice
  local -a bundles=()
  mapfile -t bundles < <(tui_list_bundles "${OUTPUT_DIR}")
  if ((${#bundles[@]})); then
    printf 'Bundle di %s:\n\n' "${OUTPUT_DIR}"
    for i in "${!bundles[@]}"; do
      printf '  %s) %s\n' "$((i + 1))" "$(basename "${bundles[$i]}")"
    done
    printf '\n'
    choice="$(ui_ask "Nomor bundle atau path lengkap" "1")" || return 0
    printf '\n'
    if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#bundles[@]})); then
      bundle="${bundles[$((choice - 1))]}"
    else
      bundle="$choice"
    fi
  else
    bundle="$(ui_ask "Path bundle (.tar.zst / .tar.gz)" "")" || return 0
    printf '\n'
  fi
  if [[ -z "$bundle" || ! -f "$bundle" ]]; then
    ui_err "Bundle tidak ditemukan: ${bundle:-'(kosong)'}"
    ui_pause
    return 0
  fi
  url="$(ui_ask "URL baru setelah migrasi (kosong = biarkan)" "${NEW_BASE_URL:-}")" || return 0
  printf '\nAkan restore: %s\n' "$bundle"
  [[ -n "$url" ]] && printf 'NEW_BASE_URL=%s\n' "$url"
  ui_ask_yesno "Lanjutkan (database tujuan akan ditimpa jika ada)" "n" || return 0
  ASSUME_YES=1 NEW_BASE_URL="$url" tui_run_cmd import "$bundle"
}

tui_action_harden() {
  tui_require_root || return 0
  tui_heading "Hardening offline"
  local db detected="" mode
  if declare -F detect_primary_db >/dev/null 2>&1; then
    detected="$(detect_primary_db 2>/dev/null || true)"
  fi
  db="$(ui_ask "Database" "${DB:-${detected}}")" || return 0
  printf '\n'
  mode="$(ui_ask "Egress mode (whitelist / strict / off)" "${EGRESS_MODE:-whitelist}")" || return 0
  printf '\n'
  if ! tui_valid_egress "$mode"; then
    ui_err "EGRESS_MODE tidak valid: ${mode}"
    ui_pause
    return 0
  fi
  printf 'Akan harden DB=%s egress=%s\n' "$db" "$mode"
  ui_ask_yesno "Lanjutkan" "Y" || return 0
  ASSUME_YES=1 EGRESS_MODE="$mode" tui_run_cmd harden "$db"
}

tui_action_config() {
  tui_require_root || return 0
  tui_heading "Konfigurasi"
  printf 'Menulis %s dan template whitelist jika belum ada.\n\n' "${TOOLKIT_CONF}"
  ui_ask_yesno "Lanjutkan" "Y" || return 0
  ASSUME_YES=1 tui_run_cmd init-config
}

tui_action_care() {
  tui_heading "Perawatan"
  ui_menu_option 1 "Scan outbound" "Cek koneksi keluar Odoo" 0
  ui_menu_option 2 "Recover" "Pulihkan service yang mati / 503" 0
  ui_menu_option 3 "Fix assets" "Hapus compiled assets (UI blank)" 0
  printf '\n'
  local choice
  choice="$(ui_ask "Pilih 1/2/3 (kosong = batal)" "")" || return 0
  printf '\n'
  case "$choice" in
    1)
      tui_require_root || return 0
      tui_run_cmd scan
      ;;
    2)
      tui_require_root || return 0
      tui_run_cmd recover
      ;;
    3)
      tui_require_root || return 0
      tui_run_cmd fix-assets
      ;;
    *)
      return 0
      ;;
  esac
}

tui_action_help() {
  tui_heading "Bantuan"
  bash "${TOOLKIT_ROOT}/commands/help.sh" || true
  printf '\n'
  bash "${TOOLKIT_ROOT}/commands/version.sh" || true
  ui_pause
}

tui_dispatch() {
  ui_alt_screen_off
  ui_show_cursor
  case "$1" in
    1) tui_action_status ;;
    2) tui_action_setup ;;
    3) tui_action_init_db ;;
    4) tui_action_export ;;
    5) tui_action_restore ;;
    6) tui_action_harden ;;
    7) tui_action_config ;;
    8) tui_action_care ;;
    9) tui_action_help ;;
  esac
  ui_alt_screen_on
}

tui_cleanup() {
  ui_alt_screen_off
}

tui_die_signal() {
  local code="${1:-130}"
  ui_alt_screen_off
  trap - EXIT INT TERM
  exit "$code"
}

tui_main() {
  local current=1 key idx
  if ! [[ -t 0 && -t 1 ]] && [[ "${OTK_FORCE_TUI:-0}" != "1" ]]; then
    die "Butuh terminal interaktif. Jalankan di TTY, atau: odoo-toolkit help"
  fi
  trap tui_cleanup EXIT
  trap 'tui_die_signal 130' INT
  trap 'tui_die_signal 143' TERM
  ui_alt_screen_on
  while true; do
    ui_redraw_start
    tui_render_menu "$current"
    ui_redraw_end
    ui_read_key
    key="${UI_KEY:-QUIT}"
    case "$key" in
      UP) current="$(ui_wrap_index "$current" "$TUI_MENU_COUNT" -1)" ;;
      DOWN) current="$(ui_wrap_index "$current" "$TUI_MENU_COUNT" 1)" ;;
      ENTER) tui_dispatch "$current" ;;
      QUIT)
        ui_alt_screen_off
        trap - EXIT INT TERM
        printf '\n'
        exit 0
        ;;
      'CHAR:h'|'CHAR:H'|'CHAR:?')
        tui_dispatch 9
        ;;
      CHAR:*)
        if idx="$(tui_index_from_key "$key")"; then
          if ((idx >= 1 && idx <= TUI_MENU_COUNT)); then
            current="$idx"
            tui_dispatch "$current"
          fi
        fi
        ;;
    esac
  done
}

tui_main
