#!/usr/bin/env bash
# Smoke test dasar (tidak butuh root, tidak sentuh sistem)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

check() {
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

echo "=== Syntax check ==="
for f in \
  "${ROOT}"/bin/odoo-toolkit \
  "${ROOT}"/install.sh \
  "${ROOT}"/lib/*.sh \
  "${ROOT}"/commands/*.sh \
  "${ROOT}"/scripts/*.sh
do
  [[ -f "$f" ]] || continue
  check "bash -n $(basename "$f")" bash -n "$f"
done

echo "=== CLI help / version ==="
check "odoo-toolkit help" "${ROOT}/bin/odoo-toolkit" help
check "odoo-toolkit version" "${ROOT}/bin/odoo-toolkit" version
check "odoo-toolkit --version" "${ROOT}/bin/odoo-toolkit" --version
check "flags after subcommand" "${ROOT}/bin/odoo-toolkit" help --dry-run
check "VERSION file" test -s "${ROOT}/VERSION"

echo "=== common.sh load ==="
check "source common.sh" bash -c "source '${ROOT}/lib/common.sh' && toolkit_version"

echo "=== Config example valid ==="
check "source toolkit.conf.example" bash -c "source '${ROOT}/config/toolkit.conf.example'"

echo "=== Unit template ==="
check "egress unit template" test -f "${ROOT}/scripts/odoo-egress-block.service"

echo "=== TUI ==="
if bash "${ROOT}/tests/tui.sh"; then
  echo "  PASS: tui suite"
  PASS=$((PASS + 1))
else
  echo "  FAIL: tui suite"
  FAIL=$((FAIL + 1))
fi

echo
echo "Hasil: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]]
