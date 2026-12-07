#!/usr/bin/env bash
# Migration 214, owner review of 4ac37173 (cutover report), RED on that body, GREEN after the fix.
#   P1 (ت8-ج): a bin drift was "explained by the old writer" when the bin equalled the last row's stored stock_value; the
#      old writer's arithmetic was never replayed.
#     D1 forged: a receipt of 100 @ 1 by the pre-214 writer (100.0000), then the last row and the bin both set to
#        100.0001 (out of band). The replay gives 100.0000: the drift must be CUTOVER_BIN_DRIFT_UNEXPLAINED and block.
#     D2 real: the pre-214 writers only, nothing edited: receipt 200 @ 5.00005 (1,000.0100), issue 1 (cogs 5.00005 on a half
#        tie): bin 995.0100, sum of svd 995.0099, drift 0.0001 over 2 rows. The replay gives 995.0100: explained.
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
SELECT public.wardah_apply_stock_incoming('$G', '$P1', '$WB', 100, 1, 'Opening Stock', gen_random_uuid(), 'CR-D1', NULL::date, NULL::uuid);
SET session_replication_role = replica;
UPDATE public.stock_ledger_entries SET stock_value = 100.0001 WHERE voucher_number = 'CR-D1';
UPDATE public.bins SET stock_value = 100.0001 WHERE warehouse_id = '$WB' AND product_id = '$P1';
SET session_replication_role = origin;
SELECT public.wardah_apply_stock_incoming('$G', '$P2', '$WB', 200, 5.00005, 'Opening Stock', gen_random_uuid(), 'CR-D2-IN', NULL::date, NULL::uuid);
SELECT set_config('request.jwt.claim.sub', '52140214-0000-0000-0000-000000000a01', false),
       set_config('request.jwt.claims', '{\"sub\":\"52140214-0000-0000-0000-000000000a01\",\"role\":\"authenticated\"}', false);
SELECT public.wardah_apply_stock_outgoing('$G', '$P2', '$WB', 1, 'Material Consumption', gen_random_uuid(), 'CR-D2-OUT', NULL::date);"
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
