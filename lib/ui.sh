#!/usr/bin/env bash
# Terminal UI primitives — Mole-style, zero extra dependencies.
[[ -n "${_ODOO_TOOLKIT_UI_LOADED:-}" ]] && return 0
_ODOO_TOOLKIT_UI_LOADED=1

if [[ -z "${TOOLKIT_ROOT:-}" ]]; then
  TOOLKIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

ui_use_color() {
  [[ -z "${NO_COLOR:-}" ]] || return 1
  [[ "${OTK_FORCE_COLOR:-0}" == "1" ]] && return 0
  [[ -t 1 ]]
}

if ui_use_color; then
  OTK_NC=$'\033[0m'
  OTK_BOLD=$'\033[1m'
  OTK_RED=$'\033[31m'
  OTK_GREEN=$'\033[32m'
  OTK_YELLOW=$'\033[33m'
  OTK_CYAN=$'\033[36m'
  OTK_GRAY=$'\033[90m'
else
  OTK_NC=""
  OTK_BOLD=""
  OTK_RED=""
  OTK_GREEN=""
  OTK_YELLOW=""
  OTK_CYAN=""
  OTK_GRAY=""
fi

ui_toolkit_version() {
  if declare -F toolkit_version >/dev/null 2>&1; then
    toolkit_version
  elif [[ -f "${TOOLKIT_ROOT}/VERSION" ]]; then
    tr -d '[:space:]' < "${TOOLKIT_ROOT}/VERSION"
  else
    echo "dev"
  fi
}

ui_clear() { printf '\033[2J\033[H'; }
ui_hide_cursor() {
  if [[ -t 1 ]]; then
    printf '\033[?25l'
  fi
}
ui_show_cursor() {
  if [[ -t 1 ]]; then
    printf '\033[?25h'
  fi
}

# Alternate buffer for the menu only — wizard/command output stays on the
# real screen so passwords and logs remain in scrollback after quit.
ui_alt_screen_on() {
  if [[ -t 1 ]]; then
    printf '\033[?1049h'
    ui_hide_cursor
  fi
}
ui_alt_screen_off() {
  if [[ -t 1 ]]; then
    ui_show_cursor
    printf '\033[?1049l'
  fi
}
ui_redraw_start() { printf '\033[H'; }
ui_redraw_end() { printf '\033[J'; }

ui_should_launch_tui() {
  [[ "${OTK_NO_TUI:-0}" == "1" ]] && return 1
  [[ "${OTK_FORCE_TUI:-0}" == "1" ]] && return 0
  [[ -t 0 && -t 1 ]]
}

ui_banner() {
  local ver
  ver="$(ui_toolkit_version)"
  cat <<EOF
${OTK_GREEN}  ___ _____ _  __${OTK_NC}
${OTK_GREEN} / _ \\_   _| |/ /${OTK_NC}  ${OTK_BOLD}odoo-toolkit${OTK_NC}  ${OTK_GRAY}v${ver}${OTK_NC}
${OTK_GREEN}| | | || | | ' < ${OTK_NC}  ${OTK_GRAY}install · migrate · restore · harden${OTK_NC}
${OTK_GREEN}| |_| || | | . \\ ${OTK_NC}
${OTK_GREEN} \\___/ |_| |_|\\_\\${OTK_NC}  ${OTK_CYAN}plug & play Odoo 16${OTK_NC}

EOF
}

ui_menu_option() {
  local number="$1" title="$2" desc="${3:-}" selected="${4:-0}"
  if [[ "$selected" == "1" || "$selected" == "true" ]]; then
    printf '%s▸ %s. %s%s' "${OTK_CYAN}" "$number" "$title" "${OTK_NC}"
    if [[ -n "$desc" ]]; then
      printf '  %s%s%s' "${OTK_GRAY}" "$desc" "${OTK_NC}"
    fi
    printf '\n'
  else
    printf '  %s. %s' "$number" "$title"
    if [[ -n "$desc" ]]; then
      printf '  %s%s%s' "${OTK_GRAY}" "$desc" "${OTK_NC}"
    fi
    printf '\n'
  fi
}

ui_wrap_index() {
  local cur="$1" max="$2" delta="$3" n
  n=$((cur + delta))
  if (( n < 1 )); then
    n=$max
  elif (( n > max )); then
    n=1
  fi
  printf '%s\n' "$n"
}

ui_map_key() {
  local key="${1-}" a="${2-}" b="${3-}"
  if [[ -z "$key" || "$key" == $'\n' || "$key" == $'\r' ]]; then
    printf 'ENTER\n'
    return 0
  fi
  case "$key" in
    q|Q) printf 'QUIT\n' ;;
    j|J) printf 'DOWN\n' ;;
    k|K) printf 'UP\n' ;;
    $'\x03') printf 'QUIT\n' ;;
    $'\x1b')
      case "${a}${b}" in
        '') printf 'QUIT\n' ;;
        '[A'|'OA') printf 'UP\n' ;;
        '[B'|'OB') printf 'DOWN\n' ;;
        '[C'|'OC') printf 'RIGHT\n' ;;
        '[D'|'OD') printf 'LEFT\n' ;;
        *) printf 'OTHER\n' ;;
      esac
      ;;
    [[:print:]]) printf 'CHAR:%s\n' "$key" ;;
    *) printf 'OTHER\n' ;;
  esac
}

ui_read_key() {
  local key="" a="" b="" token=""
  UI_KEY=""
  if ! IFS= read -r -s -n 1 key; then
    UI_KEY="QUIT"
    return 0
  fi
  if [[ "$key" == $'\x1b' ]]; then
    if IFS= read -r -s -n 1 -t 0.2 a; then
      if [[ "$a" == '[' || "$a" == 'O' ]]; then
        IFS= read -r -s -n 1 -t 0.2 b || b=""
      fi
      token="$(ui_map_key "$key" "$a" "$b")"
    else
      token="$(ui_map_key "$key")"
    fi
    UI_KEY="$token"
    return 0
  fi
  UI_KEY="$(ui_map_key "$key")"
}

ui_ask() {
  local prompt="$1" default="${2:-}" reply=""
  if [[ -n "$default" ]]; then
    printf '%s%s%s [%s]: ' "${OTK_CYAN}" "$prompt" "${OTK_NC}" "$default" >&2
  else
    printf '%s%s%s: ' "${OTK_CYAN}" "$prompt" "${OTK_NC}" >&2
  fi
  if [[ -t 0 ]]; then
    IFS= read -r -e reply || return 1
  else
    IFS= read -r reply || return 1
  fi
  if [[ -z "$reply" ]]; then
    printf '%s' "$default"
  else
    printf '%s' "$reply"
  fi
}

ui_ask_secret() {
  local prompt="$1" reply=""
  printf '%s%s%s: ' "${OTK_CYAN}" "$prompt" "${OTK_NC}" >&2
  IFS= read -r -s reply || return 1
  printf '\n' >&2
  printf '%s' "$reply"
}

ui_ask_yesno() {
  local prompt="$1" default="${2:-n}" reply
  reply="$(ui_ask "$prompt" "$default")" || return 1
  [[ "$reply" =~ ^[Yy] ]]
}

ui_pause() {
  printf '\n%sTekan tombol apa saja untuk kembali ke menu...%s' "${OTK_GRAY}" "${OTK_NC}" >&2
  ui_read_key
  printf '\n' >&2
}

ui_ok() { printf '%s%s%s\n' "${OTK_GREEN}" "$*" "${OTK_NC}"; }
ui_warn() { printf '%s%s%s\n' "${OTK_YELLOW}" "$*" "${OTK_NC}"; }
ui_err() { printf '%s%s%s\n' "${OTK_RED}" "$*" "${OTK_NC}"; }
