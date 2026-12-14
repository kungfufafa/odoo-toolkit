#!/usr/bin/env bash
# Unit tests for Mole-style TUI helpers (no root, no TTY required)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  PASS: ${desc}"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${desc}"
    echo "        expected: [${expected}]"
    echo "        actual:   [${actual}]"
    FAIL=$((FAIL + 1))
  fi
}

assert_ok() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "  PASS: ${desc}"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${desc}"
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "  PASS: ${desc}"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${desc}"
    echo "        missing [${needle}] in:"
    echo "        ${haystack}"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== TUI helpers ==="
assert_ok "lib/ui.sh exists" test -f "${ROOT}/lib/ui.sh"
assert_ok "lib/tui.sh exists" test -f "${ROOT}/lib/tui.sh"
assert_ok "commands/tui.sh exists" test -f "${ROOT}/commands/tui.sh"

# shellcheck source=../lib/ui.sh
source "${ROOT}/lib/ui.sh"
# shellcheck source=../lib/tui.sh
source "${ROOT}/lib/tui.sh"

assert_eq "Enter from empty key" "ENTER" "$(ui_map_key "")"
assert_eq "Enter from newline" "ENTER" "$(ui_map_key $'\n')"
assert_eq "q quits" "QUIT" "$(ui_map_key q)"
assert_eq "Q quits" "QUIT" "$(ui_map_key Q)"
assert_eq "j is down" "DOWN" "$(ui_map_key j)"
assert_eq "k is up" "UP" "$(ui_map_key k)"
assert_eq "arrow up" "UP" "$(ui_map_key $'\x1b' '[' 'A')"
assert_eq "arrow down" "DOWN" "$(ui_map_key $'\x1b' '[' 'B')"
assert_eq "number 3" "CHAR:3" "$(ui_map_key 3)"
assert_eq "ESC alone quits" "QUIT" "$(ui_map_key $'\x1b')"

assert_eq "wrap down from last" "1" "$(ui_wrap_index 8 8 1)"
assert_eq "wrap up from first" "8" "$(ui_wrap_index 1 8 -1)"
assert_eq "increment" "3" "$(ui_wrap_index 2 8 1)"
assert_eq "wrap down at menu count 9" "1" "$(ui_wrap_index 9 9 1)"
assert_eq "h is help char not left" "CHAR:h" "$(ui_map_key h)"
assert_eq "unknown CSI is OTHER" "OTHER" "$(ui_map_key $'\x1b' '[' 'Z')"

OTK_NO_TUI=1 OTK_FORCE_TUI=0 assert_ok "NO_TUI blocks launch" \
  bash -c 'source "'"${ROOT}"'/lib/ui.sh"; ! ui_should_launch_tui'
OTK_NO_TUI=0 OTK_FORCE_TUI=1 assert_ok "FORCE_TUI launches without TTY" \
  bash -c 'source "'"${ROOT}"'/lib/ui.sh"; ui_should_launch_tui'

sel="$(ui_menu_option 1 "Status" "Lihat kesehatan" 1)"
unsel="$(ui_menu_option 1 "Status" "Lihat kesehatan" 0)"
assert_contains "selected option marks row" "Status" "$sel"
assert_contains "selected option uses marker" "▸" "$sel"
assert_ok "unselected option has no marker" bash -c "[[ \"${unsel}\" != *▸* ]]"

banner="$(ui_banner)"
assert_contains "banner names the toolkit" "odoo-toolkit" "$banner"

got="$(printf '\n' | ui_ask "Nama database" "production" 2>/dev/null)"
assert_eq "ui_ask keeps default on empty" "production" "$got"
got="$(printf 'shop\n' | ui_ask "Nama database" "production" 2>/dev/null)"
assert_eq "ui_ask takes typed value" "shop" "$got"

if printf '\n' | ui_ask_yesno "Tanpa demo" "Y" 2>/dev/null; then
  echo "  PASS: yesno default Y is yes"
  PASS=$((PASS + 1))
else
  echo "  FAIL: yesno default Y is yes"
  FAIL=$((FAIL + 1))
fi
if printf '\n' | ui_ask_yesno "Lanjut" "n" 2>/dev/null; then
  echo "  FAIL: yesno default n is no"
  FAIL=$((FAIL + 1))
else
  echo "  PASS: yesno default n is no"
  PASS=$((PASS + 1))
fi

if ui_ask "x" "d" </dev/null >/dev/null 2>/dev/null; then
  echo "  FAIL: ui_ask EOF does not accept default"
  FAIL=$((FAIL + 1))
else
  echo "  PASS: ui_ask EOF cancels"
  PASS=$((PASS + 1))
fi

mapfile -t args < <(tui_init_db_args "shop" "base,sale" "0")
joined="${args[*]}"
assert_contains "init-db includes --db" "--db shop" "$joined"
assert_contains "init-db includes modules" "--modules base,sale" "$joined"
assert_ok "init-db password stays off argv" bash -c "[[ \"${joined}\" != *--password* ]]"
assert_ok "init-db without demo flag" bash -c "[[ \"${joined}\" != *--demo* ]]"

mapfile -t args < <(tui_init_db_args "shop" "base" "1")
joined="${args[*]}"
assert_contains "init-db demo flag" "--demo" "$joined"

tmp="$(mktemp -d)"
touch "${tmp}/odoo-toolkit-acme-20260101.tar.zst"
touch "${tmp}/odoo-toolkit-acme-20260102.tar.gz"
touch "${tmp}/readme.txt"
mapfile -t bundles < <(tui_list_bundles "$tmp")
assert_eq "list finds two bundles" "2" "${#bundles[@]}"
rm -rf "$tmp"

assert_ok "egress whitelist valid" tui_valid_egress whitelist
assert_ok "egress garbage invalid" bash -c "source '${ROOT}/lib/tui.sh'; ! tui_valid_egress banana"

assert_eq "key 5 picks index 5" "5" "$(tui_index_from_key CHAR:5)"
assert_ok "QUIT is not an index" bash -c "source '${ROOT}/lib/tui.sh'; ! tui_index_from_key QUIT"

echo "=== TUI CLI wiring ==="
help_out="$("${ROOT}/bin/odoo-toolkit" help)"
assert_contains "help mentions interactive menu" "menu interaktif" "$help_out"
assert_contains "help lists tui command" "tui" "$help_out"

timeout 4s env OTK_NO_TUI=1 "${ROOT}/bin/odoo-toolkit" >/tmp/otk-notui.out 2>/tmp/otk-notui.err || true
assert_contains "no-TUI empty args prints help" "Perintah" "$(cat /tmp/otk-notui.out)"

timeout 4s env OTK_FORCE_TUI=1 "${ROOT}/bin/odoo-toolkit" </dev/null >/tmp/otk-tui.out 2>/tmp/otk-tui.err || true
tui_out="$(cat /tmp/otk-tui.out; cat /tmp/otk-tui.err)"
assert_contains "forced TUI shows Status" "Status" "$tui_out"
assert_contains "forced TUI shows Setup" "Setup" "$tui_out"
assert_contains "forced TUI shows Backup" "Backup" "$tui_out"
assert_contains "forced TUI shows Restore" "Restore" "$tui_out"

qrc=0
timeout 4s bash -c "printf 'q' | OTK_FORCE_TUI=1 '${ROOT}/bin/odoo-toolkit'" >/tmp/otk-q.out 2>/tmp/otk-q.err || qrc=$?
assert_eq "q exits TUI successfully" "0" "$qrc"

int_rc=0
python3 - "${ROOT}/bin/odoo-toolkit" <<'PY' || int_rc=$?
import os, signal, subprocess, sys, time
binpath = sys.argv[1]
env = os.environ.copy()
env["OTK_FORCE_TUI"] = "1"
p = subprocess.Popen(
    [binpath, "tui"],
    stdin=subprocess.PIPE,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    env=env,
    preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
)
time.sleep(0.4)
p.send_signal(signal.SIGINT)
sys.exit(p.wait(timeout=5))
PY
if [[ "$int_rc" -eq 130 ]]; then
  echo "  PASS: SIGINT exits 130"
  PASS=$((PASS + 1))
else
  echo "  FAIL: SIGINT exits 130 (got ${int_rc})"
  FAIL=$((FAIL + 1))
fi

echo "=== Migrate wizard helpers ==="
assert_ok "ssh target valid" tui_valid_ssh_target "root@10.0.0.20"
assert_ok "ssh target hostname" tui_valid_ssh_target "ubuntu@odoo-baru.example.com"
if tui_valid_ssh_target "10.0.0.20"; then r=bad; else r=ok; fi
assert_eq "ssh target tanpa user ditolak" "ok" "$r"
if tui_valid_ssh_target "root@host;rm -rf /"; then r=bad; else r=ok; fi
assert_eq "ssh target injeksi ditolak" "ok" "$r"
assert_eq "migrate args minimal" "root@h" "$(tui_migrate_args root@h 22 '' '' 0 | paste -sd' ')"
assert_eq "migrate args lengkap" "root@h --port 2222 --identity /k --base-url https://x --cutover" \
  "$(tui_migrate_args root@h 2222 /k https://x 1 | paste -sd' ')"
assert_eq "menu 4 title" "Backup / Pindah" "$(tui_menu_title 4)"

echo
echo "Hasil TUI: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]]
