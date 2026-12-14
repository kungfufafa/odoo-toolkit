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

echo "=== CLI via symlink ==="
LINKDIR="$(mktemp -d)"
ln -s "${ROOT}/bin/odoo-toolkit" "${LINKDIR}/odoo-toolkit"
check "version via symlink" "${LINKDIR}/odoo-toolkit" version
rm -rf "$LINKDIR"

echo "=== Backup .zip Odoo helper ==="
ZT="$(mktemp -d)"
python3 - "$ZT/backup.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("dump.sql", "--\n-- Dumped from database version 14.15 (Ubuntu)\n"
               "CREATE SCHEMA unaccent_schema;\n"
               "CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;\n"
               "CREATE EXTENSION IF NOT EXISTS unaccent WITH SCHEMA unaccent_schema;\n"
               "CREATE TABLE public.x (id int);\n")
    z.writestr("filestore/ab/abcdef", "data")
    z.writestr("filestore/../../evil", "x")
PY
ZINFO="$(python3 -I "${ROOT}/lib/odoo_zip.py" info "$ZT/backup.zip")"
check "zip info: dump.sql" grep -q '"dump_member": "dump.sql"' <<<"$ZINFO"
check "zip info: pg version" grep -q '"dumped_from": "14.15"' <<<"$ZINFO"
check "zip info: filestore count" grep -q '"filestore_files": 2' <<<"$ZINFO"
ZEXT="$(python3 -I "${ROOT}/lib/odoo_zip.py" extensions "$ZT/backup.zip")"
check "zip extensions" test "$ZEXT" = "$(printf 'pg_trgm\tpublic\nunaccent\tunaccent_schema')"
check "zip stream" bash -c "python3 -I '${ROOT}/lib/odoo_zip.py' stream '$ZT/backup.zip' 2>/dev/null | grep -q 'CREATE TABLE public.x'"
python3 -I "${ROOT}/lib/odoo_zip.py" extract-filestore "$ZT/backup.zip" "$ZT/fs/db" >/dev/null 2>&1 || true
check "filestore extracted" test -f "$ZT/fs/db/ab/abcdef"
check "filestore path traversal blocked" test ! -e "$ZT/evil"
rm -rf "$ZT"

echo "=== Restore helpers ==="
check "suggest_db_name" bash -c "source '${ROOT}/lib/common.sh'; source '${ROOT}/lib/restore.sh'; test \"\$(suggest_db_name '/x/Backup Odoo - 14.Des.2024.zip')\" = backup_odoo_14_des_2024"
check "root bukan akun login" bash -c "source '${ROOT}/lib/common.sh'; ! odoo_user_is_login_user root"
check "human_bytes" bash -c "source '${ROOT}/lib/common.sh'; test \"\$(human_bytes 1073741824)\" = '1.0 GB'"

echo "=== Prioritas config vs env (regresi: DB tertimpa) ==="
CT="$(mktemp -d)"
printf 'DB=dari_conf\nSTOP_ODOO=1\n' > "$CT/toolkit.conf"
check "conf dipakai bila env kosong" bash -c "unset DB; TOOLKIT_CONF='$CT/toolkit.conf' bash -c 'source \"${ROOT}/lib/common.sh\"; load_config; test \"\$DB\" = dari_conf'"
check "env DB menang atas conf" bash -c "DB=dari_env TOOLKIT_CONF='$CT/toolkit.conf' bash -c 'source \"${ROOT}/lib/common.sh\"; load_config; test \"\$DB\" = dari_env'"
check "env STOP_ODOO menang atas conf" bash -c "STOP_ODOO=0 TOOLKIT_CONF='$CT/toolkit.conf' bash -c 'source \"${ROOT}/lib/common.sh\"; load_config; test \"\$STOP_ODOO\" = 0'"
check "DB dari manifest tidak tertimpa load_config ulang" bash -c "unset DB; TOOLKIT_CONF='$CT/toolkit.conf' bash -c 'source \"${ROOT}/lib/common.sh\"; load_config; DB=dari_manifest; load_config; test \"\$DB\" = dari_manifest'"
rm -rf "$CT"

echo "=== migrate CLI ==="
check "migrate --help" bash -c "'${ROOT}/bin/odoo-toolkit' migrate --help | grep -q 'USER@HOST'"
check "migrate target tanpa user ditolak" bash -c "'${ROOT}/bin/odoo-toolkit' migrate 10.0.0.20 2>&1 | grep -q 'USER@HOST'"
check "migrate opsi asing ditolak" bash -c "'${ROOT}/bin/odoo-toolkit' migrate root@h --bogus 2>&1 | grep -q 'tidak dikenal'"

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
