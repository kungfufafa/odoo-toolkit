#!/usr/bin/env bash
# Paket yang dibutuhkan Odoo di server tujuan: file .deb Odoo & wkhtmltopdf.
# Butuh lib/common.sh sudah di-source.

# odoo.conf netral untuk .deb hasil repack — konfigurasi asli (berisi password) TIDAK ikut
# masuk ke dalam .deb; konfigurasi asli dipindah terpisah lewat bundle.
_repack_default_odoo_conf() {
  cat <<'EOF'
[options]
; This is the password that allows database operations:
; admin_passwd = admin
db_host = False
db_port = False
db_user = odoo
db_password = False
;addons_path = /usr/lib/python3/dist-packages/odoo/addons
default_productivity_apps = True
EOF
}

# Terpasang penuh. Status paket yang di-hold (apt-mark hold) adalah "hold ok installed".
pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qE '^(install|hold) ok installed$'
}

pkg_on_hold() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q '^hold '
}

# Nama file .deb baku untuk paket terpasang: nama_versi_arch.deb (epoch dibuang)
pkg_deb_filename() {
  local pkg="$1" ver arch
  ver="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" || return 1
  arch="$(dpkg-query -W -f='${Architecture}' "$pkg" 2>/dev/null)" || return 1
  echo "${pkg}_${ver#*:}_${arch}.deb"
}

# repack_installed_deb PAKET FOLDER_OUTPUT
# Membuat ulang file .deb dari paket yang SEDANG TERPASANG (tanpa butuh .deb asli maupun
# dpkg-repack). Isinya persis file di disk — termasuk patch lokal (mis. hardening) — sehingga
# server tujuan mendapat kode yang identik dengan server ini. Mencetak path .deb di stdout.
repack_installed_deb() {
  local pkg="$1" outdir="$2"
  local deb work root arch info f rc=0
  pkg_installed "$pkg" || { warn "Paket '${pkg}' tidak terpasang — tidak bisa di-repack"; return 1; }
  command -v dpkg-deb >/dev/null 2>&1 || { warn "dpkg-deb tidak ada"; return 1; }
  mkdir -p "$outdir"
  deb="${outdir%/}/$(pkg_deb_filename "$pkg")"
  arch="$(dpkg-query -W -f='${Architecture}' "$pkg")"
  work="$(mktemp -d "${outdir%/}/.repack-${pkg}.XXXXXX")"
  root="${work}/root"
  mkdir -p "${root}/DEBIAN"

  # control: status paket tanpa field yang hanya berlaku untuk paket terpasang
  dpkg-query -s "$pkg" | awk '
    /^Status:/ || /^Config-Version:/ { next }
    /^Conffiles:/ { skip = 1; next }
    skip && /^ / { next }
    { skip = 0; print }
  ' > "${root}/DEBIAN/control"

  # skrip maintainer & metadata (postinst membuat user odoo, folder log, dst.)
  for f in preinst postinst prerm postrm config templates conffiles triggers shlibs symbols md5sums; do
    for info in "/var/lib/dpkg/info/${pkg}.${f}" "/var/lib/dpkg/info/${pkg}:${arch}.${f}"; do
      [[ -f "$info" ]] || continue
      cp "$info" "${root}/DEBIAN/${f}"
      case "$f" in
        preinst|postinst|prerm|postrm|config) chmod 0755 "${root}/DEBIAN/${f}" ;;
        *) chmod 0644 "${root}/DEBIAN/${f}" ;;
      esac
      break
    done
  done

  # isi paket: persis daftar file milik paket, apa adanya dari disk.
  # Folder yang di sistem ini berupa symlink (merged-usr: /lib -> usr/lib) tetapi punya isi
  # di dalam paket harus menjadi folder biasa di .deb, bukan symlink.
  dpkg -L "$pkg" | python3 -I -c '
import os, sys
work = sys.argv[1]
paths = []
for line in sys.stdin:
    p = line.rstrip("\n")
    if p.startswith("/") and p not in ("/", "/."):
        paths.append(p)
parents = set()
for p in paths:
    d = os.path.dirname(p)
    while d and d != "/":
        parents.add(d)
        d = os.path.dirname(d)
files, dirs = [], []
for p in paths:
    rel = p.lstrip("/")
    if os.path.islink(p):
        if p in parents and os.path.isdir(p):
            dirs.append(rel)
        else:
            files.append(rel)
    elif os.path.isdir(p):
        files.append(rel)
    elif os.path.isfile(p) and os.access(p, os.R_OK):
        files.append(rel)
with open(os.path.join(work, "files.list"), "w") as fh:
    fh.write("".join(f + "\n" for f in files))
with open(os.path.join(work, "dirs.list"), "w") as fh:
    fh.write("".join(d + "\n" for d in dirs))
' "$work" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] && mkdir -p "${root}/${f}"
    done < "${work}/dirs.list"
    tar -C / --no-recursion --verbatim-files-from -T "${work}/files.list" -cf - | tar -C "$root" -xf - || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    rm -rf "$work"
    warn "Gagal menyalin isi paket ${pkg}"
    return 1
  fi

  if [[ "$pkg" == "odoo" && -d "${root}/etc/odoo" ]]; then
    _repack_default_odoo_conf > "${root}/etc/odoo/odoo.conf"
    chmod 0640 "${root}/etc/odoo/odoo.conf"
  fi

  local -a opts=(-Zgzip -z1)
  [[ "${EUID}" -eq 0 ]] || opts+=(--root-owner-group)
  if ! dpkg-deb "${opts[@]}" -b "$root" "$deb" >/dev/null 2>"${work}/dpkg-deb.err"; then
    warn "dpkg-deb gagal: $(tail -n 2 "${work}/dpkg-deb.err" | tr '\n' ' ')"
    rm -rf "$work" "$deb"
    return 1
  fi
  rm -rf "$work"
  dpkg-deb -f "$deb" Package >/dev/null 2>&1 || { warn "File .deb hasil repack tidak valid: ${deb}"; rm -f "$deb"; return 1; }
  echo "$deb"
}

# Cari file .deb Odoo dengan versi persis sama di lokasi umum. Cetak path bila ada.
find_odoo_deb() {
  local ver="$1" found
  found="$(find /root /home /var/backups /opt /tmp /srv /var/cache/apt/archives -maxdepth 4 -type f \
    -name "odoo_${ver}_all.deb" 2>/dev/null | head -1 || true)"
  [[ -n "$found" ]] && echo "$found"
}

# Paket penyedia wkhtmltopdf: wkhtmltox (build resmi, patched Qt) | wkhtmltopdf (distro) |
# manual (biner ada tetapi bukan dari paket) | kosong (tidak terpasang)
wkhtmltopdf_provider() {
  if pkg_installed wkhtmltox; then echo wkhtmltox
  elif pkg_installed wkhtmltopdf; then echo wkhtmltopdf
  elif command -v wkhtmltopdf >/dev/null 2>&1 || [[ -x /usr/local/bin/wkhtmltopdf ]]; then echo manual
  fi
}

wkhtmltopdf_version() {
  local bin
  bin="$(command -v wkhtmltopdf 2>/dev/null || true)"
  [[ -n "$bin" ]] || bin=/usr/local/bin/wkhtmltopdf
  [[ -x "$bin" ]] || return 0
  "$bin" --version 2>/dev/null | head -1
}

# Ruang sementara yang dibutuhkan repack (byte): isi terpasang + .deb
repack_space_needed() {
  local pkg="$1" kb
  kb="$(dpkg-query -W -f='${Installed-Size}' "$pkg" 2>/dev/null || echo 0)"
  [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
  echo $(( kb * 1024 * 3 / 2 ))
}

# prepare_packages FOLDER NEED_ODOO NEED_WKHTML
# Siapkan .deb untuk server tujuan di FOLDER. .deb yang sudah ada (versi sama) dipakai ulang.
# ODOO_DEB (bila diset & versinya cocok) dipakai apa adanya.
prepare_packages() {
  local dir="$1" need_odoo="${2:-1}" need_wk="${3:-1}"
  local ver name src deb
  mkdir -p "$dir"
  if [[ "$need_odoo" == "1" ]]; then
    ver="$(odoo_pkg_version)"
    name="odoo_${ver}_all.deb"
    if [[ -f "${dir}/${name}" ]]; then
      log "Paket Odoo sudah siap: ${dir}/${name}"
    else
      src="${ODOO_DEB:-}"
      [[ -n "$src" && -f "$src" ]] || src="$(find_odoo_deb "$ver" || true)"
      if [[ -n "$src" && -f "$src" ]]; then
        if [[ "$(dpkg-deb -f "$src" Version 2>/dev/null)" != "$ver" ]]; then
          warn "$(basename "$src") bukan versi ${ver} — dibuat ulang dari paket terpasang"
          src=""
        elif dpkg -V odoo 2>/dev/null | grep -v ' c /' | grep -q .; then
          # Ada file paket yang diubah di server ini (mis. patch hardening). .deb asli tidak
          # memuatnya; repack supaya server baru persis sama.
          log "Paket odoo di server ini punya file yang dimodifikasi — repack agar identik"
          src=""
        fi
      fi
      if [[ -n "$src" ]]; then
        log "Pakai file .deb yang ada: ${src}"
        cp -a "$src" "${dir}/${name}"
      else
        ensure_space "$dir" "$(repack_space_needed odoo)" "repack paket odoo"
        log "Membuat ulang odoo_${ver}_all.deb dari paket terpasang (repack, beberapa menit)..."
        deb="$(repack_installed_deb odoo "$dir")" || die "Repack paket odoo gagal. Sediakan file .deb: --deb /path/odoo_${ver}_all.deb"
        log "Paket Odoo: ${deb} ($(human_bytes "$(stat -c %s "$deb")"))"
      fi
    fi
  fi
  if [[ "$need_wk" == "1" && "$(wkhtmltopdf_provider)" == "wkhtmltox" ]]; then
    name="$(pkg_deb_filename wkhtmltox)"
    if [[ -f "${dir}/${name}" ]]; then
      log "Paket wkhtmltox sudah siap: ${dir}/${name}"
    elif deb="$(repack_installed_deb wkhtmltox "$dir")"; then
      log "Paket wkhtmltopdf: ${deb} ($(human_bytes "$(stat -c %s "$deb")"))"
    else
      warn "Repack wkhtmltox gagal — pasang wkhtmltopdf manual di server tujuan (laporan PDF)"
    fi
  fi
}

# install_wkhtmltopdf [FOLDER_PAKET]
# Pasang wkhtmltopdf bila belum ada: dari wkhtmltox_*.deb di folder, atau paket distro bila
# WKHTMLTOPDF_APT=1. Tanpa wkhtmltopdf, Odoo tidak bisa mencetak laporan PDF.
install_wkhtmltopdf() {
  local dir="${1:-}" deb=""
  if command -v wkhtmltopdf >/dev/null 2>&1 || [[ -x /usr/local/bin/wkhtmltopdf ]]; then
    return 0
  fi
  if [[ -n "$dir" && -d "$dir" ]]; then
    deb="$(find "$dir" -maxdepth 1 -type f -name 'wkhtmltox_*.deb' | head -1)"
  fi
  if [[ -n "$deb" ]]; then
    if [[ "$(dpkg-deb -f "$deb" Architecture 2>/dev/null)" != "$(dpkg --print-architecture)" ]]; then
      warn "Arsitektur $(basename "$deb") tidak cocok dengan server ini — lewati"
    else
      log "Pasang wkhtmltopdf: $(basename "$deb")"
      if dpkg -i "$deb" >/dev/null 2>&1 || apt_install -f; then
        command -v wkhtmltopdf >/dev/null 2>&1 || [[ -x /usr/local/bin/wkhtmltopdf ]] && return 0
      fi
      warn "Pemasangan $(basename "$deb") belum tuntas — cek: sudo apt-get install -f"
    fi
  elif [[ "${WKHTMLTOPDF_APT:-0}" == "1" ]]; then
    log "Pasang wkhtmltopdf dari repositori distro"
    apt_install wkhtmltopdf && return 0
  fi
  warn_box "wkhtmltopdf belum terpasang" \
    "Odoo tetap jalan, tetapi laporan PDF (invoice, surat jalan, dll.) tidak bisa dicetak." \
    "Pasang build resmi (patched Qt): https://wkhtmltopdf.org/downloads.html"
  return 1
}
