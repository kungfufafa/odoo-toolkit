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
  "${ROOT}"/lib/common.sh \
  "${ROOT}"/commands/*.sh \
  "${ROOT}"/scripts/*.sh
do
  [[ -f "$f" ]] || continue
  rel="${f#