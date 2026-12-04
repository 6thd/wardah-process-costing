#!/usr/bin/env bash
# Migration 212: entry_seq under real concurrency. Four sessions write receipts and issues at the same time on two
# products of one organization (each write its own transaction, through the stock writers and so under the 191
# product lock). Then, for every product and warehouse, ordered by entry_seq:
#   - entry_seq is unique and never NULL for the new rows;
#   - qty_after_transaction(n) = qty_after_transaction(n-1) + actual_qty(n) exactly, and the same for stock_value
#     within 0.0001 (the writers round stock_value and stock_value_difference to four decimals separately: a known,
#     pre-212 rounding of one unit in the last place, runbook §6): the number was taken inside the lock, so the
#     insertion order it records is the order the running balance was computed in;
#   - the last row equals the bin, and the sum of all rows equals the bin.
# Usage: PGDATABASE=<db through 212> bash acceptance_212_concurrency.sh   (creates and drops one database from it).
set -Eeuo pipefail
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_c212"
OUT=$(mktemp -d)
ORG=52120212-0000-0000-0000-0000000000ca
USR=52120212-0000-0000-0000-0000000000c9
WH=52120212-0000-0000-0000-0000000000cf
P1=52120212-0000-0000-0000-0000000000d1
P2=52120212-0000-0000-0000-0000000000d2
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction > "$OUT/fixture.out" <<SQL
INSERT INTO auth.users (id, email) VALUES ('$USR', 'c@ap212.example.test');
INSERT INTO public.organizations (id, name, code, timezone) VALUES ('$ORG', 'AP212 C', 'AP212-C', 'Asia/Riyadh');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin) VALUES ('$USR', '$ORG', 'admin', true, true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES ('$WH', '$ORG', 'AP212-CW', 'W');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT v.id::uuid, '$ORG', v.code, v.code, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM (VALUES ('$P1', 'AP212-C1'), ('$P2', 'AP212-C2')) v(id, code);
SET LOCAL request.jwt.claim.sub = '$USR';
SELECT public.wardah_apply_stock_incoming('$ORG', p, '$WH', 1000, 10, 'Opening Stock', gen_random_uuid(), 'OPEN', '2026-11-01')
FROM unnest(ARRAY['$P1', '$P2']::uuid[]) p;
SQL

worker() { # $1 worker number: 25 transactions alternating products, receipts at varying cost and issues
  local w=$1 i sql=""
  for i in $(seq 1 25); do
    local p=$P1; (( (i + w) % 2 == 0 )) && p=$P2
    if (( i % 3 == 0 )); then
      sql+="BEGIN; SET LOCAL request.jwt.claim.sub = '$USR'; SELECT public.wardah_apply_stock_outgoing('$ORG', '$p', '$WH', $((w + 1)), 'Manual Stock Movement', gen_random_uuid(), 'W$w-$i', '2026-11-$(printf %02d $(( (i % 20) + 2 )))'); COMMIT;"$'\n'
    else
      sql+="BEGIN; SET LOCAL request.jwt.claim.sub = '$USR'; SELECT public.wardah_apply_stock_incoming('$ORG', '$p', '$WH', $((i + w)), $((9 + (i % 4))).25, 'Manual Stock Movement', gen_random_uuid(), 'W$w-$i', '2026-11-$(printf %02d $(( (i % 20) + 2 )))'); COMMIT;"$'\n'
    fi
  done
  printf '%s' "$sql" | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/w$w.out" 2>&1
}
pids=()
for w in 1 2 3 4; do worker "$w" & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || { echo "worker failed"; cat "$OUT"/w*.out; exit 1; }; done

psql -X -At -v ON_ERROR_STOP=1 -d "$DB" <<SQL | tee "$OUT/check.out"
DO \$chk\$
DECLARE v_rows bigint; v_bad bigint;
BEGIN
  SELECT count(*) INTO v_rows FROM public.stock_ledger_entries WHERE org_id = '$ORG';
  IF v_rows <> 102 THEN RAISE EXCEPTION 'AP212C_ROWS: %', v_rows; END IF;
  IF EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE org_id = '$ORG' AND entry_seq IS NULL) THEN
    RAISE EXCEPTION 'AP212C_NULL_SEQ';
  END IF;
  IF (SELECT count(DISTINCT entry_seq) FROM public.stock_ledger_entries WHERE org_id = '$ORG') <> v_rows THEN
    RAISE EXCEPTION 'AP212C_DUPLICATE_SEQ';
  END IF;
  -- Running balance follows entry_seq exactly (quantity and value).
  SELECT count(*) INTO v_bad FROM (
    SELECT qty_after_transaction - lag(qty_after_transaction, 1, 0::numeric) OVER w AS dq, actual_qty,
           stock_value - lag(stock_value, 1, 0::numeric) OVER w AS dv, stock_value_difference
    FROM public.stock_ledger_entries WHERE org_id = '$ORG'
    WINDOW w AS (PARTITION BY product_id, warehouse_id ORDER BY entry_seq)) x
  WHERE dq <> actual_qty OR abs(dv - stock_value_difference) > 0.0001;
  IF v_bad <> 0 THEN RAISE EXCEPTION 'AP212C_RUNNING_BALANCE_OUT_OF_SEQ: % rows', v_bad; END IF;
  -- The last row by entry_seq and the sum of all rows both equal the bin.
  SELECT count(*) INTO v_bad FROM public.bins b
  JOIN LATERAL (SELECT s.qty_after_transaction, s.stock_value FROM public.stock_ledger_entries s
                WHERE s.product_id = b.product_id AND s.warehouse_id = b.warehouse_id ORDER BY s.entry_seq DESC LIMIT 1) l ON true
  JOIN LATERAL (SELECT sum(s.actual_qty) q, sum(s.stock_value_difference) v FROM public.stock_ledger_entries s
                WHERE s.product_id = b.product_id AND s.warehouse_id = b.warehouse_id) t ON true
  WHERE b.org_id = '$ORG' AND (l.qty_after_transaction <> b.actual_qty OR t.q <> b.actual_qty
        OR abs(l.stock_value - b.stock_value) >= 0.000001 OR abs(t.v - b.stock_value) >= 0.005);
  IF v_bad <> 0 THEN RAISE EXCEPTION 'AP212C_BIN_MISMATCH: % bins', v_bad; END IF;
  RAISE NOTICE 'AP212C rows % checked', v_rows;
END
\$chk\$;
SQL
dropdb "$DB"
echo ORG_LOCAL_DATE_212_CONCURRENCY_OK
