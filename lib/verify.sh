#!/usr/bin/env bash
# Verifikasi data sumber vs hasil restore:
#   - jumlah baris PERSIS setiap tabel
#   - sidik jari data bisnis (hash user+password, total debit/kredit, stok, dll.)
#   - kelengkapan filestore (setiap lampiran di database punya file-nya)
# Data sumber diambil pada snapshot yang sama dengan pg_dump, sehingga hasil restore harus
# identik 100% — walau Odoo masih dipakai saat export. Butuh lib/common.sh.

# ---------------------------------------------------------------- snapshot
# Membuka transaksi REPEATABLE READ dan meng-export snapshot-nya. Selama transaksi ini terbuka,
# pg_dump --snapshot dan query verifikasi melihat data yang persis sama.
SNAP_ID=""
SNAP_PID=""
SNAP_FD=""

snapshot_open() {
  local db="$1" dir="$2" i
  SNAP_ID=""
  rm -f "${dir}/snap.in" "${dir}/snap.out"
  mkfifo "${dir}/snap.in" || return 1
  ( as_postgres psql -X -q -At -p "$(db_port)" -d "$db" \
      < "${dir}/snap.in" > "${dir}/snap.out" 2> "${dir}/snap.err" ) &
  SNAP_PID=$!
  exec {SNAP_FD}> "${dir}/snap.in"
  printf '%s\n' "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;" "SELECT pg_export_snapshot();" >&"$SNAP_FD"
  for ((i = 0; i < 150; i++)); do
    [[ -s "${dir}/snap.out" ]] && break
    kill -0 "$SNAP_PID" 2>/dev/null || break
    sleep 0.1
  done
  SNAP_ID="$(head -n 1 "${dir}/snap.out" 2>/dev/null | tr -d '[:space:]')"
  if [[ ! "$SNAP_ID" =~ ^[0-9A-Fa-f-]+$ ]]; then
    SNAP_ID=""
    snapshot_close
    return 1
  fi
  return 0
}

snapshot_close() {
  if [[ -n "${SNAP_FD:-}" ]]; then
    { printf '%s\n' 'ROLLBACK;' '\q' >&"$SNAP_FD"; } 2>/dev/null || true
    # Redirect error HARUS di luar exec: "exec ... 2>/dev/null" membungkam stderr shell selamanya
    { exec {SNAP_FD}>&-; } 2>/dev/null || true
    SNAP_FD=""
  fi
  if [[ -n "${SNAP_PID:-}" ]]; then
    wait "$SNAP_PID" 2>/dev/null || true
    SNAP_PID=""
  fi
}

# ---------------------------------------------------------------- SQL
# Skrip psql; keluaran TSV "kunci<TAB>nilai":
#   t:<tabel>    jumlah baris persis
#   fp:<nama>    sidik jari data
# Jumlah dihitung sebagai numeric supaya tidak bergantung urutan baca (paralel/fisik).
verify_sql() {
  local snapshot="${1:-}"
  echo "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;"
  [[ -n "$snapshot" ]] && echo "SET TRANSACTION SNAPSHOT '${snapshot}';"
  cat <<'SQL'
SELECT format('SELECT %L, count(*) FROM %I.%I', 't:' || c.relname, n.nspname, c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p')
ORDER BY c.relname
\gexec
SELECT format('SELECT %L, (%s)', 'fp:' || v.name, v.q)
FROM (VALUES
  ('user_login_password', 'res_users', ARRAY['login', 'password', 'active'],
   $q$SELECT md5(coalesce(string_agg(id::text || ':' || login || ':' || coalesce(password, '') || ':' || active::text, '|' ORDER BY id), '')) FROM res_users$q$),
  ('user_groups', 'res_groups_users_rel', ARRAY['gid', 'uid'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(gid::numeric * 1000003 + uid), 0)::text FROM res_groups_users_rel$q$),
  ('company', 'res_company', ARRAY['name'],
   $q$SELECT md5(coalesce(string_agg(id::text || ':' || name, '|' ORDER BY id), '')) FROM res_company$q$),
  ('partner', 'res_partner', ARRAY['id'],
   $q$SELECT count(*)::text || '/' || coalesce(max(id), 0)::text || '/' || coalesce(sum(id::numeric), 0)::text FROM res_partner$q$),
  ('module_installed', 'ir_module_module', ARRAY['name', 'state', 'latest_version'],
   $q$SELECT md5(coalesce(string_agg(name || '=' || coalesce(latest_version, ''), ',' ORDER BY name), '')) FROM ir_module_module WHERE state = 'installed'$q$),
  ('journal_item_debit_credit', 'account_move_line', ARRAY['debit', 'credit'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(debit::numeric), 0)::text || '/' || coalesce(sum(credit::numeric), 0)::text FROM account_move_line$q$),
  ('journal_entry_posted', 'account_move', ARRAY['state', 'amount_total'],
   $q$SELECT count(*) FILTER (WHERE state = 'posted')::text || '/' || coalesce(sum(amount_total::numeric), 0)::text FROM account_move$q$),
  ('payment_amount', 'account_payment', ARRAY['amount'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(amount::numeric), 0)::text FROM account_payment$q$),
  ('sale_order_total', 'sale_order', ARRAY['amount_total'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(amount_total::numeric), 0)::text FROM sale_order$q$),
  ('purchase_order_total', 'purchase_order', ARRAY['amount_total'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(amount_total::numeric), 0)::text FROM purchase_order$q$),
  ('pos_order_total', 'pos_order', ARRAY['amount_total'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(amount_total::numeric), 0)::text FROM pos_order$q$),
  ('stock_move_done_qty', 'stock_move', ARRAY['state', 'product_qty'],
   $q$SELECT count(*) FILTER (WHERE state = 'done')::text || '/' || coalesce(sum(product_qty::numeric) FILTER (WHERE state = 'done'), 0)::text FROM stock_move$q$),
  ('stock_quant_qty', 'stock_quant', ARRAY['quantity'],
   $q$SELECT count(*)::text || '/' || coalesce(sum(quantity::numeric), 0)::text FROM stock_quant$q$),
  ('stock_valuation', 'stock_valuation_layer', ARRAY['value', 'quantity'],
   $q$SELECT coalesce(sum(value::numeric), 0)::text || '/' || coalesce(sum(quantity::numeric), 0)::text FROM stock_valuation_layer$q$),
  ('product', 'product_product', ARRAY['id'],
   $q$SELECT count(*)::text || '/' || coalesce(max(id), 0)::text FROM product_product$q$),
  ('message', 'mail_message', ARRAY['id'],
   $q$SELECT count(*)::text || '/' || coalesce(max(id), 0)::text FROM mail_message$q$),
  ('attachment_file', 'ir_attachment', ARRAY['store_fname', 'file_size'],
   $q$SELECT count(*) FILTER (WHERE store_fname IS NOT NULL)::text || '/' || coalesce(sum(file_size::numeric) FILTER (WHERE store_fname IS NOT NULL), 0)::text || '/' || count(DISTINCT store_fname)::text FROM ir_attachment$q$)
) AS v(name, tbl, cols, q)
WHERE to_regclass('public.' || v.tbl) IS NOT NULL
  AND (SELECT count(*) FROM information_schema.columns c
       WHERE c.table_schema = 'public' AND c.table_name = v.tbl
         AND c.column_name = ANY (v.cols)) = cardinality(v.cols)
ORDER BY v.name
\gexec
COMMIT;
SQL
}

# verify_collect DB [SNAPSHOT_ID] → TSV di stdout
verify_collect() {
  local db="$1" snapshot="${2:-}"
  verify_sql "$snapshot" | psql_as_postgres -X -q -At -F $'\t' -v ON_ERROR_STOP=1 -d "$db"
}

# verify_compare SUMBER.tsv HASIL.tsv
# Sukses (0) hanya bila semua kunci & nilai identik. Mencetak ringkasan / daftar perbedaan.
verify_compare() {
  local src="$1" dst="$2" out rc=0
  out="$(python3 -I - "$src" "$dst" <<'PY'
import sys

def load(path):
    data = {}
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                continue
            key, _, val = line.partition("\t")
            data[key] = val
    return data

src, dst = load(sys.argv[1]), load(sys.argv[2])
tables = [k for k in src if k.startswith("t:")]
prints = [k for k in src if k.startswith("fp:")]
rows = sum(int(src[k]) for k in tables if src[k].isdigit())
diffs = [(k, src.get(k), dst.get(k)) for k in sorted(set(src) | set(dst)) if src.get(k) != dst.get(k)]
print(f"SUMMARY\t{len(tables)}\t{len(prints)}\t{rows}\t{len(diffs)}")
for key, a, b in diffs:
    print("DIFF\t%s\t%s\t%s" % (key, "(tidak ada)" if a is None else a, "(tidak ada)" if b is None else b))
sys.exit(1 if diffs or not tables else 0)
PY
)" || rc=$?
  local n_tables n_fp n_rows n_diff
  IFS=$'\t' read -r _ n_tables n_fp n_rows n_diff < <(grep '^SUMMARY' <<<"$out" || echo $'SUMMARY\t0\t0\t0\t0')
  if [[ "$rc" -eq 0 ]]; then
    log "Verifikasi data COCOK: ${n_tables} tabel (${n_rows} baris) + ${n_fp} sidik jari identik dengan sumber"
    return 0
  fi
  if [[ "${n_tables:-0}" == "0" ]]; then
    warn "Data verifikasi sumber kosong / tidak terbaca: ${src}"
    return 1
  fi
  local -a lines=()
  mapfile -t lines < <(grep '^DIFF' <<<"$out" | head -n 15 | \
    awk -F'\t' '{printf "%-44s sumber=%s  hasil=%s\n", $2, $3, $4}' | cut -c1-110)
  (( ${n_diff:-0} > 15 )) && lines+=("... dan $(( n_diff - 15 )) perbedaan lain")
  warn_box "Verifikasi data GAGAL: ${n_diff} perbedaan dari ${n_tables} tabel + ${n_fp} sidik jari" "${lines[@]}"
  return 1
}

# ---------------------------------------------------------------- filestore
# verify_filestore_missing DB FOLDER_FILESTORE [SNAPSHOT_ID]
# Cetak store_fname yang dirujuk database tetapi file-nya tidak ada (satu per baris, terurut).
verify_filestore_missing() {
  local db="$1" filestore="$2" snapshot="${3:-}"
  {
    echo "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;"
    [[ -n "$snapshot" ]] && echo "SET TRANSACTION SNAPSHOT '${snapshot}';"
    echo "SELECT DISTINCT store_fname FROM ir_attachment WHERE store_fname IS NOT NULL ORDER BY 1;"
    echo "COMMIT;"
  } | psql_as_postgres -X -q -At -v ON_ERROR_STOP=1 -d "$db" | python3 -I -c '
import os, sys
root = sys.argv[1]
for line in sys.stdin:
    name = line.rstrip("\n")
    if name and not os.path.isfile(os.path.join(root, name)):
        print(name)
' "$filestore"
}

# verify_filestore_compare HILANG_DI_SUMBER.txt HILANG_DI_HASIL.txt
# Sukses bila tidak ada file yang hilang di hasil restore selain yang memang sudah hilang di sumber.
verify_filestore_compare() {
  local src_missing="$1" dst_missing="$2" new n_src n_new
  [[ -f "$src_missing" ]] || src_missing=/dev/null
  new="$(comm -13 <(LC_ALL=C sort -u "$src_missing") <(LC_ALL=C sort -u "$dst_missing"))"
  n_src="$(grep -c . "$src_missing" 2>/dev/null || true)"
  if [[ -z "$new" ]]; then
    if (( ${n_src:-0} > 0 )); then
      log "Filestore lengkap (kecuali ${n_src} file yang memang sudah tidak ada di server sumber)"
    else
      log "Filestore lengkap: semua lampiran di database punya file-nya"
    fi
    return 0
  fi
  n_new="$(grep -c . <<<"$new")"
  local -a lines=()
  mapfile -t lines < <(head -n 8 <<<"$new")
  (( n_new > 8 )) && lines+=("... dan $(( n_new - 8 )) lainnya")
  warn_box "Filestore TIDAK lengkap: ${n_new} file lampiran hilang" "${lines[@]}"
  return 1
}
