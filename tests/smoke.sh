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
check "migrate --help: mode & opsi baru" bash -c "'${ROOT}/bin/odoo-toolkit' migrate --help | grep -q -- '--live-copy'"
check "migrate target tanpa user ditolak" bash -c "'${ROOT}/bin/odoo-toolkit' migrate 10.0.0.20 2>&1 | grep -q 'USER@HOST'"
check "migrate opsi asing ditolak" bash -c "'${ROOT}/bin/odoo-toolkit' migrate root@h --bogus 2>&1 | grep -q 'tidak dikenal'"
check "migrate --base-url tidak valid ditolak" bash -c "'${ROOT}/bin/odoo-toolkit' migrate root@h --base-url \"x'y\" 2>&1 | grep -q 'tidak valid'"
check "export --help" bash -c "'${ROOT}/bin/odoo-toolkit' export --help | grep -q -- '--with-packages'"
check "inventory --help" bash -c "'${ROOT}/bin/odoo-toolkit' inventory --help | grep -q 'Hanya membaca'"
check "restore --help menyebut verifikasi" bash -c "'${ROOT}/bin/odoo-toolkit' restore --help | grep -q 'diverifikasi otomatis'"

echo "=== Pustaka migrasi (data_dir, addons, repack, verifikasi) ==="
LIBS="source '${ROOT}/lib/common.sh'; source '${ROOT}/lib/packages.sh'; source '${ROOT}/lib/verify.sh'; source '${ROOT}/lib/bundle.sh'; source '${ROOT}/lib/restore.sh'"
MT="$(mktemp -d)"
check "semua pustaka bisa di-source" bash -c "$LIBS"
check "data_dir bawaan = ~user/.local/share/Odoo" bash -c "$LIBS; ODOO_USER=root ODOO_CONF=/tidak/ada; unset DATA_DIR; test \"\$(conf_data_dir)\" = /root/.local/share/Odoo"
check "data_dir bawaan tanpa home = /var/lib/odoo" bash -c "$LIBS; ODOO_USER=otk_tidak_ada ODOO_CONF=/tidak/ada; unset DATA_DIR; test \"\$(conf_data_dir)\" = /var/lib/odoo"
printf '[options]\ndata_dir = %s/dd\naddons_path = %s/core/, %s/custom ,/tidak/ada\n' "$MT" "$MT" "$MT" > "$MT/odoo.conf"
mkdir -p "$MT/core" "$MT/custom/modul_a" "$MT/dd/filestore/dbx"
echo '{}' > "$MT/custom/modul_a/__manifest__.py"
check "data_dir dari odoo.conf" bash -c "$LIBS; ODOO_CONF='$MT/odoo.conf'; unset DATA_DIR; test \"\$(conf_data_dir)\" = '$MT/dd'"
check "DATA_DIR env menang atas odoo.conf" bash -c "$LIBS; ODOO_CONF='$MT/odoo.conf'; DATA_DIR=/x; test \"\$(conf_data_dir)\" = /x"
check "detect_filestore" bash -c "$LIBS; ODOO_CONF='$MT/odoo.conf'; unset DATA_DIR; test \"\$(detect_filestore dbx)\" = '$MT/dd/filestore/dbx'"
check "addons_path: core / custom / missing terurut" bash -c "$LIBS; ODOO_CONF='$MT/odoo.conf'; core_addons_path() { echo '$MT/core'; }; addons_path_json | python3 -I -c 'import json,sys; a=json.load(sys.stdin); assert [e[\"kind\"] for e in a] == [\"core\",\"custom\",\"missing\"], a; assert a[1][\"modules\"] == 1 and a[1][\"key\"]'"
check "core dengan garis miring akhir bukan custom addons" bash -c "$LIBS; ODOO_CONF='$MT/odoo.conf'; core_addons_path() { echo '$MT/core'; }; test \"\$(detect_custom_addons)\" = '$MT/custom'"
check "fmt_duration" bash -c "$LIBS; test \"\$(fmt_duration 3725)\" = '1 jam 2 mnt' && test \"\$(fmt_duration 65)\" = '1 mnt 5 dtk'"
check "same_filesystem: folder & anaknya (yang belum ada)" bash -c "$LIBS; same_filesystem '$MT' '$MT/belum/ada'"
check "memory_guard menolak bila RAM kurang" bash -c "$LIBS; FORCE=0; ! (memory_guard 99999999) >/dev/null 2>&1"
check "memory_guard --force tetap lanjut" bash -c "$LIBS; FORCE=1; memory_guard 99999999 2>/dev/null"
check "kompresi dump bisa dipaksa gzip" bash -c "$LIBS; DUMP_COMPRESS=gzip; test \"\$(dump_compress_method)\" = gzip"
check "restore_jobs mengikuti RESTORE_JOBS" bash -c "$LIBS; RESTORE_JOBS=3; test \"\$(restore_jobs)\" = 3"
mkdir -p "$MT/bin"
printf '#!/bin/sh\necho "hold ok installed"\n' > "$MT/bin/dpkg-query"
chmod +x "$MT/bin/dpkg-query"
check "paket berstatus hold dianggap terpasang" bash -c "$LIBS; PATH='$MT/bin':\$PATH; pkg_installed odoo && pkg_on_hold odoo"
if command -v dpkg-deb >/dev/null 2>&1 && dpkg-query -W hostname >/dev/null 2>&1; then
  check "repack paket terpasang menjadi .deb" bash -c "$LIBS; deb=\"\$(repack_installed_deb hostname '$MT/pkg')\" && test \"\$(dpkg-deb -f \"\$deb\" Package)\" = hostname && dpkg-deb -c \"\$deb\" | grep -q 'bin/hostname'"
  check "repack membersihkan folder kerja" bash -c "! ls -A '$MT/pkg' | grep -q '^\\.repack'"
fi
printf 't:a\t10\nt:b\t5\nfp:x\tabc\n' > "$MT/src.tsv"
printf 't:a\t10\nt:b\t5\nfp:x\tabc\n' > "$MT/same.tsv"
printf 't:a\t10\nt:b\t4\nfp:x\tabc\n' > "$MT/diff.tsv"
printf 't:a\t10\nfp:x\tabc\n' > "$MT/less.tsv"
check "verify_compare: identik" bash -c "$LIBS; verify_compare '$MT/src.tsv' '$MT/same.tsv'"
check "verify_compare: jumlah baris beda ditolak" bash -c "$LIBS; ! verify_compare '$MT/src.tsv' '$MT/diff.tsv' 2>/dev/null"
check "verify_compare: tabel hilang ditolak" bash -c "$LIBS; ! verify_compare '$MT/src.tsv' '$MT/less.tsv' 2>/dev/null"
check "verify_compare: perbedaan ditampilkan" bash -c "$LIBS; verify_compare '$MT/src.tsv' '$MT/diff.tsv' 2>&1 | grep -q 't:b .*sumber=5 .*hasil=4'"
printf 'aa/1\n' > "$MT/miss-src.txt"
printf 'aa/1\n' > "$MT/miss-same.txt"
printf 'aa/1\nbb/2\n' > "$MT/miss-more.txt"
check "filestore: yang sudah hilang di sumber ditoleransi" bash -c "$LIBS; verify_filestore_compare '$MT/miss-src.txt' '$MT/miss-same.txt'"
check "filestore: file hilang baru ditolak" bash -c "$LIBS; ! verify_filestore_compare '$MT/miss-src.txt' '$MT/miss-more.txt' 2>/dev/null"
if command -v nft >/dev/null 2>&1; then
  GEN="OTK_ALLOW_NONROOT=1 ODOO_USER=root TOOLKIT_CONF='$MT/none.conf' bash '${ROOT}/scripts/generate-odoo-egress-nft.sh'"
  printf '# hanya komentar\n' > "$MT/wl-empty.conf"
  printf '1.2.3.4\n8.8.8.0/24\n8.8.8.8\n' > "$MT/wl.conf"
  check "egress: whitelist kosong menghasilkan aturan valid" bash -c "$GEN '$MT/wl-empty.conf' '30.30.30.39/24' '$MT/a.nft' && ! grep -q 'elements' '$MT/a.nft'"
  check "egress: LAN dinormalisasi & tanpa tumpang tindih" bash -c "$GEN '$MT/wl-empty.conf' '30.30.30.39/24, 30.30.30.49/24, 192.168.1.7/24' '$MT/b.nft' && grep -q 'ip daddr { 10.0.0.0/8, 30.30.30.0/24, 127.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }' '$MT/b.nft'"
  check "egress: whitelist berisi → elements tanpa duplikat" bash -c "$GEN '$MT/wl.conf' '10.0.0.5/24' '$MT/c.nft' && grep -q 'elements = { 1.2.3.4/32, 8.8.8.0/24 }' '$MT/c.nft'"
  check "egress: mode cek tidak menulis file" bash -c "EGRESS_CHECK_ONLY=1 $GEN '$MT/wl-empty.conf' '10.0.0.5/24' '$MT/d.nft' && test ! -e '$MT/d.nft'"
  check "egress: aturan rusak ditolak & tidak dipasang" bash -c "! OTK_ALLOW_NONROOT=1 ODOO_USER='x{' TOOLKIT_CONF='$MT/none.conf' bash '${ROOT}/scripts/generate-odoo-egress-nft.sh' '$MT/wl-empty.conf' '10.0.0.5/24' '$MT/e.nft' 2>/dev/null && test ! -e '$MT/e.nft'"
fi
echo "=== Odoo bergantung pada firewall egress ==="
UD="$MT/systemd"
RENDER="OTK_ALLOW_NONROOT=1 OTK_SYSTEMD_DIR='$UD' TOOLKIT_CONF='$MT/none.conf' ODOO_SERVICE=odoo16"
check "unit blokir, drop-in & penjaga dirender" bash -c "$RENDER bash -c \"source '${ROOT}/lib/common.sh'; load_config; install_egress_block_unit; install_egress_guard\" && test -f '$UD/odoo-egress-block.service' -a -f '$UD/odoo16.service.d/10-egress-block.conf' -a -f '$UD/odoo-egress-guard.service' -a -f '$UD/odoo-egress-guard.timer'"
check "nama service Odoo terisi di unit blokir" grep -q '^Before=odoo16.service' "$UD/odoo-egress-block.service"
check "drop-in: Odoo butuh unit blokir" grep -q '^Requires=odoo-egress-block.service' "$UD/odoo16.service.d/10-egress-block.conf"
check "drop-in: cek tabel sebagai root sebelum start" grep -q '^ExecStartPre=+/bin/sh -c .*nft list table inet odoo_egress' "$UD/odoo16.service.d/10-egress-block.conf"
check "tidak ada placeholder tersisa" bash -c "! grep -rq '@ODOO_SERVICE@' '$UD'"
if command -v systemd-analyze >/dev/null 2>&1; then
  printf '[Unit]\nDescription=uji\n[Service]\nExecStart=/bin/true\n' > "$UD/odoo16.service"
  check "systemd-analyze: service Odoo + drop-in valid" systemd-analyze verify --man=no "$UD/odoo16.service"
  check "systemd-analyze: penjaga (service + timer) valid" bash -c "systemd-analyze verify --man=no '$UD/odoo-egress-guard.service' && systemd-analyze verify --man=no '$UD/odoo-egress-guard.timer'"
  if [[ -x /usr/sbin/nft ]]; then
    check "systemd-analyze: unit blokir valid" systemd-analyze verify --man=no "$UD/odoo-egress-block.service"
  fi
  rm -f "$UD/odoo16.service"
fi
check "EGRESS_MODE=off melepas drop-in & penjaga" bash -c "$RENDER bash -c \"source '${ROOT}/lib/common.sh'; load_config; remove_egress_guard\" && test ! -e '$UD/odoo16.service.d' -a ! -e '$UD/odoo-egress-guard.timer' -a -f '$UD/odoo-egress-block.service'"
harden_order_ok() {
  local fw first
  fw="$(grep -n 'generate-odoo-egress-nft.sh' "${ROOT}/commands/harden.sh" | head -1 | cut -d: -f1)"
  first="$(grep -n 'disable-publisher-warranty.sh\|block-odoo-servers.sh\|fix-blank-web.sh' "${ROOT}/commands/harden.sh" | head -1 | cut -d: -f1)"
  [[ -n "$fw" && -n "$first" ]] && (( fw < first ))
}
check "harden: firewall dimuat sebelum langkah yang menyalakan Odoo" harden_order_ok
rm -rf "$MT"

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
