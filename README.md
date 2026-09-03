# Odoo Toolkit

**Plug & play CLI** untuk install Odoo, migrasi antar server, backup/restore, dan hardening offline — tanpa phone-home ke Odoo S.A.

Cocok untuk Odoo **16** (Community/Enterprise `.deb`). Enterprise `.deb` **tidak** disertakan (lisensi Odoo S.A.) — sediakan file `.deb` sendiri.

## Fitur

| Perintah | Fungsi |
|----------|--------|
| `setup` | Server baru: PostgreSQL + Odoo deb + toolkit |
| `init-db` | Database Odoo baru |
| `export` | Backup bundle (DB + filestore + addons + config) |
| `restore` | Restore bundle di server lain |
| `harden` | Matikan publisher-warranty, IAP, egress whitelist |
| `status` | Cek konfigurasi & hardening |

## Quick start

### 1. Install toolkit

```bash
git clone https://github.com/YOUR_USER/odoo-toolkit.git
cd odoo-toolkit
sudo ./install.sh
```

Atau one-liner (setelah repo public):

```bash
curl -fsSL https://raw.githubusercontent.com/YOUR_USER/odoo-toolkit/main/install.sh | sudo bash -s -- --from-git https://github.com/YOUR_USER/odoo-toolkit.git
```

### 2a. Server baru — install Odoo + DB baru

```bash
sudo odoo-toolkit init-config
sudo ODOO_DEB=/path/to/odoo_16.xxx.deb odoo-toolkit setup
sudo odoo-toolkit init-db --db production --modules base,sale
```

### 2b. Migrasi dari server lama

**Server sumber:**
```bash
sudo odoo-toolkit init-config
sudo nano /etc/odoo/egress-whitelist.conf   # domain integrasi bisnis
sudo odoo-toolkit export
scp /var/backups/odoo-toolkit-*.tar.zst root@TUJUAN:/var/backups/
```

**Server tujuan:**
```bash
git clone ... && cd odoo-toolkit && sudo ./install.sh
sudo ODOO_DEB=/path/to/odoo_16.xxx.deb odoo-toolkit setup
sudo NEW_BASE_URL=https://odoo.example.com odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst
```

Restore **tanpa git clone** (bootstrap dari bundle):
```bash
zstd -dc /var/backups/odoo-toolkit-*.tar.zst | tar -xf - -C /tmp
sudo /tmp/odoo-toolkit-*/staging/toolkit/install.sh
sudo odoo-toolkit restore /var/backups/odoo-toolkit-*.tar.zst
```

## Konfigurasi

File: `/etc/odoo/toolkit.conf` (dibuat via `init-config`)

```bash
sudo odoo-toolkit init-config
sudo nano /etc/odoo/toolkit.conf
sudo nano /etc/odoo/egress-whitelist.conf
```

Variabel penting:

| Variabel | Keterangan |
|----------|------------|
| `DB` | Nama database (kosong = auto) |
| `ODOO_DEB` | Path file `.deb` Odoo |
| `NEW_BASE_URL` | URL setelah migrasi |
| `EGRESS_MODE` | `whitelist` / `strict` / `off` |
| `INSTALL_DIR` | Default `/opt/odoo-toolkit` |

## Hardening

Secara default, `restore` menerapkan hardening:

1. Blok phone-home `publisher-warranty`
2. Redirect IAP/SMS ke localhost
3. Perbaiki overlay Enterprise blank
4. Firewall egress whitelist (LAN + domain di `egress-whitelist.conf`)

```bash
sudo odoo-toolkit harden
sudo odoo-toolkit status
```

## Struktur repo

```
odoo-toolkit/
├── bin/odoo-toolkit       # CLI entry
├── commands/              # subcommands
├── config/                # contoh config
├── lib/common.sh          # helpers
├── scripts/               # hardening scripts
└── install.sh
```

## Persyaratan

- Ubuntu 22.04 / 24.04 (Debian-compatible)
- Root access
- PostgreSQL (diinstall otomatis via `setup`)
- `zstd` (diinstall otomatis)
- Odoo `.deb` versi **sama** antara sumber & tujuan migrasi

## Lisensi

MIT — lihat [LICENSE](LICENSE).

Odoo adalah trademark Odoo S.A. Proyek ini **tidak** afiliasi dengan Odoo S.A.
