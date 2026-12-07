#!/usr/bin/env bash
# Migration 214, owner reviews of 4ac37173 and 3a5a57ef (cutover report), RED on those bodies, GREEN after the fixes.
#   P1 (ت8-ج): a bin drift was "explained by the old writer" when the bin equalled the last row's stored stock_value; the
#      old writer's arithmetic was never replayed.
#     D1 forged: a receipt of 100 @ 1 by the pre-214 writer (100.0000), then the last row and the bin both set to
#        100.0001 (out of band). The replay gives 100.0000: the drift must be CUTOVER_BIN_DRIFT_UNEXPLAINED and block.
#     D2 real: the pre-214 writers only, nothing edited: receipt 200 @ 5.00005 (1,000.0100), issue 1 (cogs 5.00005 on a half
#        tie): bin 995.0100, sum of svd 995.0099, drift 0.0001 over 2 rows. The replay gives 995.0100: explained.
#   Review of 3a5a57ef (ت8-ج): every outgoing row's recorded difference must be the one the old writer's arithmetic
#      produces (round(-qty x value / quantity, 4)), not only the final value.
#     D3 forged difference: receipt 100 @ 1, issue 1 (-1.0000 by the writer); the issue's stock_value_difference alone set
#        to -1.0001 out of band; bin and last row stay 99.0000. Drift 0.0001 over 2 rows, final values agree, but the
#        arithmetic gives -1.0000: CUTOVER_BIN_DRIFT_UNEXPLAINED, blocking, with the row listed (recorded -1.0001, replay
#        -1.0000). D2 above stays explained with no listed row.
#     D4 a cancelled adjustment (no drift, so the replay is read directly): receipt 3 @ 1, adjustment +1 @ 2, cancelled
#        (reversal -1 / -2.0000, bin restored to 3.0000), issue 1: replay 2.0000 and no row listed; a reversal is not an
#        outgoing row of the weighted-average writer.
#   P2 (design §8 item 2): a warehouse with no inventory account in either source.
#     W1 stock of 100 @ 250 = 25,000.00 in such a warehouse: listed with its value and CUTOVER_WAREHOUSE_ACCOUNT_MISSING
#        blocks; the value does not vanish from the report.
#     W2 (separate database) an empty warehouse with no account: listed as empty, and does not block by itself.
#   The history is written on a database through 213 (the pre-214 writers), then 214 is applied, as at a real upgrade.
# Usage: PG213=<db through 213> [MIG214=<214 file>] bash acceptance_214_cutover_review.sh
#   Prints PASS/FAIL per check and CUTOVER214_REVIEW_OK at the end; exits 1 if any check failed (CI expects that on 4ac37173).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
B213=${PG213:?PG213 (a database through 213) is required}
MIG=${MIG214:-$HERE/../../../sql/migrations/214_material_issue_gl_posting.sql}
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1
WB=52140214-0000-0000-0000-0000000000f2
WN=52140214-0000-0000-0000-0000000004e1
WE=52140214-0000-0000-0000-0000000004e2
P1=52140214-0000-0000-0000-0000000002f1
P2=52140214-0000-0000-0000-0000000002f2
P3=52140214-0000-0000-0000-0000000002f3
P4=52140214-0000-0000-0000-0000000002f4
U1=52140214-0000-0000-0000-000000000a01
U6=52140214-0000-0000-0000-000000000a06
FAILS=0
ok() { echo "PASS $1"; }
ko() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }
q() { psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }

prepare() { # $1 label, $2 history SQL run on the 213 copy before 214
  DB="${B213}_cr$1"
  dropdb --if-exists "$DB" >/dev/null 2>&1; createdb -T "$B213" "$DB"
  { echo '\i acceptance_214_fixtures.sql'; printf '%s\n' "$2"; } \
    | ( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" ) > "$OUT/$1.fx" 2>&1 \
    || { cat "$OUT/$1.fx"; echo "CUTOVER214_FIXTURE_FAILED $1"; exit 1; }
  psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d "$DB" -f "$MIG" > "$OUT/$1.mig" 2>&1 \
    || { tail -5 "$OUT/$1.mig"; echo "CUTOVER214_APPLY_FAILED $1"; exit 1; }
  REPORT=$(q "SELECT wardah_internal.inventory_gl_cutover_report_core_214('$G', NULL)::text")
}

# ---------------------------------------------------------------------------------------------------------------------
# D: the old writer's arithmetic (both bins in WB, so one database).
prepare D "
INSERT INTO public.items (id, org_id, code, name) VALUES ('$P3', '$G', 'GL214-P3', 'Film 3'), ('$P4', '$G', 'GL214-P4', 'Film 4');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id IN ('$P3', '$P4');
SELECT public.wardah_apply_stock_incoming('$G', '$P1', '$WB', 100, 1, 'Opening Stock', gen_random_uuid(), 'CR-D1', NULL::date, NULL::uuid);
SET session_replication_role = replica;
UPDATE public.stock_ledger_entries SET stock_value = 100.0001 WHERE voucher_number = 'CR-D1';
UPDATE public.bins SET stock_value = 100.0001 WHERE warehouse_id = '$WB' AND product_id = '$P1';
SET session_replication_role = origin;
SELECT public.wardah_apply_stock_incoming('$G', '$P2', '$WB', 200, 5.00005, 'Opening Stock', gen_random_uuid(), 'CR-D2-IN', NULL::date, NULL::uuid);
SELECT set_config('request.jwt.claim.sub', '52140214-0000-0000-0000-000000000a01', false),
       set_config('request.jwt.claims', '{\"sub\":\"52140214-0000-0000-0000-000000000a01\",\"role\":\"authenticated\"}', false);
SELECT public.wardah_apply_stock_outgoing('$G', '$P2', '$WB', 1, 'Material Consumption', gen_random_uuid(), 'CR-D2-OUT', NULL::date);
SELECT public.wardah_apply_stock_incoming('$G', '$P3', '$WB', 100, 1, 'Opening Stock', gen_random_uuid(), 'CR-D3-IN', NULL::date, NULL::uuid);
SELECT public.wardah_apply_stock_outgoing('$G', '$P3', '$WB', 1, 'Material Consumption', gen_random_uuid(), 'CR-D3-OUT', NULL::date);
SET session_replication_role = replica;
UPDATE public.stock_ledger_entries SET stock_value_difference = -1.0001 WHERE voucher_number = 'CR-D3-OUT';
SET session_replication_role = origin;
SELECT public.wardah_apply_stock_incoming('$G', '$P4', '$WB', 3, 1, 'Opening Stock', gen_random_uuid(), 'CR-D4-IN', NULL::date, NULL::uuid);
SELECT set_config('request.jwt.claim.sub', '$U6', false),
       set_config('request.jwt.claims', '{\"sub\":\"$U6\",\"role\":\"authenticated\"}', false);
SELECT set_config('cr.adj', (public.rpc_create_stock_adjustment(jsonb_build_object(
    'org_id', '$G', 'adjustment_type', 'PHYSICAL_COUNT', 'reason', 'cr214', 'warehouse_id', '$WB', 'requires_approval', false,
    'inventory_account_id', '52140214-0000-0000-0000-000000001320', 'increase_account_id', '52140214-0000-0000-0000-000000003200',
    'decrease_account_id', '52140214-0000-0000-0000-000000005991',
    'items', jsonb_build_array(jsonb_build_object('product_id', '$P4', 'warehouse_id', '$WB', 'current_qty', 3, 'new_qty', 4,
      'difference_qty', 1, 'current_rate', 1, 'new_rate', 2, 'value_difference', 2)))))->>'adjustment_id', false);
SELECT public.rpc_submit_stock_adjustment(current_setting('cr.adj')::uuid);
SELECT public.rpc_cancel_stock_adjustment(current_setting('cr.adj')::uuid, 'cr214 cancel');
SELECT set_config('request.jwt.claim.sub', '$U1', false),
       set_config('request.jwt.claims', '{\"sub\":\"$U1\",\"role\":\"authenticated\"}', false);
SELECT public.wardah_apply_stock_outgoing('$G', '$P4', '$WB', 1, 'Material Consumption', gen_random_uuid(), 'CR-D4-OUT', NULL::date);"
bin() { # $1 product: "<status>|<replay>|<stock_value>|<drift>" of the WB bin in bins_drift
  psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "SELECT COALESCE((SELECT concat_ws('|', b->>'status', b->>'replay', b->>'stock_value', b->>'drift')
      FROM jsonb_array_elements(\$r\$$REPORT\$r\$::jsonb->'bins_drift') b
      WHERE b->>'warehouse_id' = '$WB' AND b->>'product_id' = '$1'), 'not listed')"
}
blocks() { # $1 code: t/f
  psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "SELECT \$r\$$REPORT\$r\$::jsonb->'blocking' ? '$1'"
}
d1=$(bin "$P1"); d2=$(bin "$P2"); bd=$(blocks CUTOVER_BIN_DRIFT_UNEXPLAINED)
check_d1=$(psql -X -At -d "$DB" -c "SELECT split_part('$d1', '|', 1) = 'CUTOVER_BIN_DRIFT_UNEXPLAINED'
  AND split_part('$d1', '|', 2)::numeric = 100 AND split_part('$d1', '|', 3)::numeric = 100.0001" 2>/dev/null || echo f)
if [ "$check_d1" = t ] && [ "$bd" = t ]; then
  ok "D1 forged bin and last row (100.0001) against a replay of 100.0000: unexplained and blocking ($d1)"
else
  ko "D1 forged stored value accepted as the old writer's drift ($d1; blocking CUTOVER_BIN_DRIFT_UNEXPLAINED: $bd)"
fi
check_d2=$(psql -X -At -d "$DB" -c "SELECT split_part('$d2', '|', 1) = 'explained_by_old_writer'
  AND split_part('$d2', '|', 2)::numeric = 995.0100 AND split_part('$d2', '|', 3)::numeric = 995.0100
  AND split_part('$d2', '|', 4)::numeric = 0.0001" 2>/dev/null || echo f)
if [ "$check_d2" = t ]; then
  ok "D2 real drift of the pre-214 writers (half tie, nothing edited): replay 995.0100 = bin, explained ($d2)"
else
  ko "D2 real old-writer drift not proven by the replay ($d2)"
fi
mism() { # $1 product: "<outgoing rows>|<listed rows as recorded/replay>" of the WB bin in bins_drift
  psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "SELECT COALESCE((SELECT concat_ws('|', b->>'outgoing_rows',
        (SELECT string_agg((m->>'recorded') || '/' || COALESCE(m->>'replay', 'none'), ',') FROM jsonb_array_elements(b->'outgoing_svd_mismatches') m))
      FROM jsonb_array_elements(\$r\$$REPORT\$r\$::jsonb->'bins_drift') b
      WHERE b->>'warehouse_id' = '$WB' AND b->>'product_id' = '$1'), 'not listed')" 2>/dev/null || echo error
}
d3=$(bin "$P3"); m3=$(mism "$P3"); m2=$(mism "$P2")
check_d3=$(psql -X -At -d "$DB" -c "SELECT split_part('$d3', '|', 1) = 'CUTOVER_BIN_DRIFT_UNEXPLAINED'
  AND split_part('$d3', '|', 2)::numeric = 99 AND split_part('$d3', '|', 3)::numeric = 99
  AND split_part('$d3', '|', 4)::numeric = 0.0001" 2>/dev/null || echo f)
if [ "$check_d3" = t ] && [ "$m3" = "1|-1.0001/-1.0000" ] && [ "$bd" = t ]; then
  ok "D3 forged issue difference -1.0001 against the writer's -1.0000 (bin and last row 99.0000): unexplained, row listed ($d3; $m3)"
else
  ko "D3 forged issue difference accepted as rounding ($d3; outgoing rows/listed: $m3; blocking: $bd)"
fi
if [ "$m2" = "1" ]; then
  ok "D2 per-row check: its one issue (-5.0001 = round(-5.00005, 4)) is the writer's own, nothing listed ($m2)"
else
  ko "D2 per-row check lists the real issue or is missing ($m2)"
fi
d4=$(q "SELECT concat_ws('|', r.replay_value, r.outgoing_rows, r.svd_mismatches)
  FROM wardah_internal.inventory_gl_bin_replay_214('$G', '$WB', '$P4', false, NULL) r" 2>/dev/null || echo error)
b4=$(q "SELECT concat_ws('|', actual_qty, stock_value) FROM public.bins WHERE warehouse_id = '$WB' AND product_id = '$P4'")
if [ "$d4" = "2.0000|1|[]" ] && [ "$b4" = "2.000000|2.0000" ]; then
  ok "D4 cancelled adjustment then issue: replay 2.0000 = bin, the reversal is not taken for an outgoing row ($d4)"
else
  ko "D4 cancelled adjustment replayed wrongly ($d4; bin $b4)"
fi
dropdb "$DB"

# ---------------------------------------------------------------------------------------------------------------------
# W1: 25,000.00 in a warehouse with no account in either source.
prepare W1 "
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES ('$WN', '$G', 'GL214-WN', 'No account', NULL);
SELECT public.wardah_apply_stock_incoming('$G', '$P1', '$WN', 100, 250, 'Opening Stock', gen_random_uuid(), 'CR-W1', NULL::date, NULL::uuid);"
w=$(psql -X -At -d "$DB" -c "SELECT COALESCE((SELECT concat_ws('|', a->>'status', a->>'stock_value', a->>'quantity')
      FROM jsonb_array_elements(\$r\$$REPORT\$r\$::jsonb->'warehouses_without_account') a WHERE a->>'warehouse_id' = '$WN'), 'not listed')")
wb=$(blocks CUTOVER_WAREHOUSE_ACCOUNT_MISSING)
check_w1=$(psql -X -At -d "$DB" -c "SELECT split_part('$w', '|', 1) = 'CUTOVER_WAREHOUSE_ACCOUNT_MISSING'
  AND split_part('$w', '|', 2)::numeric = 25000 AND split_part('$w', '|', 3)::numeric = 100" 2>/dev/null || echo f)
if [ "$check_w1" = t ] && [ "$wb" = t ]; then
  ok "W1 25,000.00 in a warehouse with no account in either source: listed with its value and blocking ($w)"
else
  ko "W1 stock in a warehouse with no account missing from the report or not blocking ($w; blocking: $wb)"
fi
dropdb "$DB"

# W2: an empty warehouse with no account, on its own.
prepare W2 "
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES ('$WE', '$G', 'GL214-WE', 'Empty', NULL);"
w=$(psql -X -At -d "$DB" -c "SELECT COALESCE((SELECT concat_ws('|', a->>'status', a->>'stock_value', a->>'bins')
      FROM jsonb_array_elements(\$r\$$REPORT\$r\$::jsonb->'warehouses_without_account') a WHERE a->>'warehouse_id' = '$WE'), 'not listed')")
wb=$(blocks CUTOVER_WAREHOUSE_ACCOUNT_MISSING)
if [ "$w" = "empty|0|0" ] && [ "$wb" = f ]; then
  ok "W2 an empty warehouse with no account: listed as empty, not blocking ($w)"
else
  ko "W2 empty warehouse with no account: listed '$w', blocking $wb"
fi
dropdb "$DB"

[ "$FAILS" -eq 0 ] || { echo "CUTOVER214_REVIEW_FAIL ($FAILS checks)"; echo "(outputs in $OUT)"; exit 1; }
echo CUTOVER214_REVIEW_OK
