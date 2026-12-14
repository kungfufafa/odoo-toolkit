#!/usr/bin/env python3
"""Helper backup .zip Odoo (Database Manager / odoo.com / Odoo.sh).

Isi zip standar Odoo:
  dump.sql        plain SQL (pg_dump --no-owner)
  filestore/...   lampiran (boleh kosong)
  manifest.json   opsional: db_name, version, pg_version, modules

Subcommand (dipanggil dari commands/import.sh, selalu dengan python3 -I):
  info ZIP                 -> JSON ringkasan isi zip
  extensions ZIP           -> baris "nama<TAB>schema" CREATE EXTENSION di header dump
  stream ZIP [MEMBER]      -> tulis isi dump ke stdout, progres ke stderr
  extract-filestore ZIP DEST -> ekstrak filestore/ ke DEST (aman dari path traversal)
"""
import json
import os
import re
import shutil
import sys
import time
import zipfile

DUMP_CANDIDATES = ("dump.sql", "dump.dump", "database.dump")
CHUNK = 16 << 20


def human(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024
    return str(n)


def find_dump(zf):
    names = {i.filename: i for i in zf.infolist()}
    for cand in DUMP_CANDIDATES:
        if cand in names:
            return names[cand]
    for info in zf.infolist():
        if "/" not in info.filename.strip("/") and info.filename.endswith((".sql", ".dump")):
            return info
    return None


def read_manifest(zf):
    try:
        with zf.open("manifest.json") as f:
            return json.load(f)
    except (KeyError, ValueError):
        return {}


def header_lines(zf, member, limit_bytes=8 << 20):
    """Baris-baris header SQL sampai CREATE TABLE pertama (atau limit)."""
    read = 0
    with zf.open(member) as f:
        for raw in f:
            read += len(raw)
            line = raw.decode("utf-8", "replace").rstrip("\n")
            yield line
            if line.startswith("CREATE TABLE") or read > limit_bytes:
                break


def cmd_info(path):
    zf = zipfile.ZipFile(path)
    dump = find_dump(zf)
    manifest = read_manifest(zf)
    fs = [i for i in zf.infolist() if i.filename.startswith("filestore/") and not i.is_dir()]
    out = {
        "format": "odoo-zip",
        "dump_member": dump.filename if dump else "",
        "dump_kind": "",
        "dump_size": dump.file_size if dump else 0,
        "filestore_files": len(fs),
        "filestore_size": sum(i.file_size for i in fs),
        "manifest": bool(manifest),
        "db_name": manifest.get("db_name", ""),
        "odoo_version": manifest.get("version", ""),
        "pg_version": manifest.get("pg_version", ""),
        "dumped_from": "",
    }
    if dump is not None:
        if dump.filename.endswith(".sql"):
            out["dump_kind"] = "sql"
            for line in header_lines(zf, dump.filename, 64 << 10):
                m = re.match(r"-- Dumped from database version (\S+)", line)
                if m:
                    out["dumped_from"] = m.group(1)
                    break
        else:
            out["dump_kind"] = "custom"
    print(json.dumps(out))


def cmd_extensions(path):
    zf = zipfile.ZipFile(path)
    dump = find_dump(zf)
    if dump is None or not dump.filename.endswith(".sql"):
        return
    pat = re.compile(r'CREATE EXTENSION IF NOT EXISTS "?([\w-]+)"? WITH SCHEMA "?([\w-]+)"?')
    for line in header_lines(zf, dump.filename):
        m = pat.match(line)
        if m:
            print(f"{m.group(1)}\t{m.group(2)}")


def cmd_stream(path, member=None):
    zf = zipfile.ZipFile(path)
    info = zf.getinfo(member) if member else find_dump(zf)
    if info is None:
        sys.exit("dump tidak ditemukan di zip")
    total = info.file_size or 1
    done = 0
    last_pct = -1
    last_t = 0.0
    tty = sys.stderr.isatty()
    out = sys.stdout.buffer
    with zf.open(info) as src:
        while True:
            buf = src.read(CHUNK)
            if not buf:
                break
            out.write(buf)
            done += len(buf)
            pct = int(done * 100 / total)
            now = time.time()
            if pct != last_pct and (tty or pct % 5 == 0 or now - last_t > 60):
                msg = f"  restore SQL {pct:3d}%  ({human(done)} / {human(total)})"
                if tty:
                    sys.stderr.write("\r" + msg)
                else:
                    sys.stderr.write(msg + "\n")
                sys.stderr.flush()
                last_pct, last_t = pct, now
    out.flush()
    sys.stderr.write(("\n" if tty else "") + "  SQL terkirim; PostgreSQL menyelesaikan index/constraint...\n")


def cmd_extract_filestore(path, dest):
    zf = zipfile.ZipFile(path)
    dest = os.path.realpath(dest)
    os.makedirs(dest, exist_ok=True)
    count = 0
    for info in zf.infolist():
        if not info.filename.startswith("filestore/") or info.is_dir():
            continue
        rel = info.filename[len("filestore/"):]
        target = os.path.realpath(os.path.join(dest, rel))
        if not target.startswith(dest + os.sep):
            sys.stderr.write(f"  lewati path mencurigakan: {info.filename}\n")
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with zf.open(info) as src, open(target, "wb") as dst:
            shutil.copyfileobj(src, dst, CHUNK)
        count += 1
    print(count)


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__)
    cmd, path = argv[1], argv[2]
    if cmd == "info":
        cmd_info(path)
    elif cmd == "extensions":
        cmd_extensions(path)
    elif cmd == "stream":
        cmd_stream(path, argv[3] if len(argv) > 3 else None)
    elif cmd == "extract-filestore" and len(argv) > 3:
        cmd_extract_filestore(path, argv[3])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    try:
        main(sys.argv)
    except BrokenPipeError:
        sys.exit(1)
    except zipfile.BadZipFile as e:
        sys.exit(f"Zip tidak valid: {e}")
