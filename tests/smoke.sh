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
for f in "${ROOT}"/bin/odoo-toolkit "${ROOT}"/commands/*.sh "${ROOT}"/lib/common.sh "${ROOT}"/install.sh; do
  check "bash -n $(basename "$f")" bash -n "$f"
done

echo "=== CLI help ==="
check "odoo-toolkit help" "${ROOT}/bin/odoo-toolkit" help

echo "=== common.sh load ==="
check "source common.sh" bash -c "source '${ROOT}/lib/common.sh'"

echo "=== Config example valid ==="
check "source toolkit.conf.example" bash -c "source '${ROOT}/config/toolkit.conf.example'"

echo
echo "Hasil: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]]
