#!/usr/bin/env bash
# Migration 213: the earlier suites whose outcome 213 changes on purpose (runbook §7). Each runs on its own copy of a
# database through 213, with only the documented change; every other suite runs unchanged in the workflow.
#   204, 206  change organizations.timezone (212 freeze trigger disabled, as in the 212 workflow); 206 also copies an
#             approved record or input as owner and re-dates its execution: the copy's three 213 costing columns are
#             set to NULL (a row is inserted without a costing period; 213 writes it only at approval).
#   207       passes with the 211 month-bounds trigger disabled (as in the 211/212 workflows).
#   208, 211  stop where they stopped under 212 (PR208_1C_MANUAL_ROW; AP211_5_CURRENT_DATE).
#   209 suite three deviations: (P2) the 209 move entry point is re-granted to authenticated and the reference trigger
#             disabled, because the suite records moves through it; (Q4) rpc_decide_stage_period_count_209 is put back
#             to its pre-213 body (md5 da26a892…, the 209 file), because the suite corrects counts of approved months,
#             which 213 refuses (MFG_LATE_QTY_PERIOD_FROZEN); (Q1) STAGE_COST_LATE_PERIOD_UNDECIDED reads
#             STAGE_COST_LATE_LEGACY_ENTRY (its two late cases are rows approved without a costing period).
#   209 conc  the same P2 change; K1b (calculation approval first, then the late record's approval) now ends with the
#             record refused MFG_LATE_QTY_RECONCILIATION_REQUIRED and left submitted (E1-b), instead of approved and the
#             period's recalculation refused as undecided.
# Usage: PGDATABASE=<db through 213> bash acceptance_213_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
WORK=$(mktemp -d)
copy() { dropdb --if-exists "$1" >/dev/null 2>&1; createdb -T "$SRC" "$1"; }
run() { # $1 db, $2 file (relative to HERE or absolute)
  ( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$1" -f "$2" ) > "$WORK/$1.out" 2>&1
}
MOVE209='public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)'
p2() { psql -X -q -v ON_ERROR_STOP=1 -d "$1" -c "GRANT EXECUTE ON FUNCTION $MOVE209 TO authenticated" \
  -c 'ALTER TABLE wardah_internal.mfg_stage_moves_209 DISABLE TRIGGER zz_mfg_stage_moves_209_source_ref_213'; }

copy x213_204
psql -X -q -v ON_ERROR_STOP=1 -d x213_204 -c 'ALTER TABLE public.organizations DISABLE TRIGGER zz_org_timezone_freeze_212'
run x213_204 acceptance_204_manufacturing_cost_policies.sql || { tail -5 "$WORK/x213_204.out"; exit 1; }
echo "PASS acceptance_204_manufacturing_cost_policies.sql (212 freeze trigger disabled)"

copy x213_206
psql -X -q -v ON_ERROR_STOP=1 -d x213_206 -c 'ALTER TABLE public.organizations DISABLE TRIGGER zz_org_timezone_freeze_212'
test "$(grep -c 'SET id = gen_random_uuid(), idempotency_key = gen_random_uuid(),$' "$HERE/acceptance_206_production_recording.sql")" = 2
sed 's/SET id = gen_random_uuid(), idempotency_key = gen_random_uuid(),$/SET id = gen_random_uuid(), idempotency_key = gen_random_uuid(), costing_period_start = NULL, costing_period_basis = NULL, late_qty_reconciliation_id = NULL,/' \
  "$HERE/acceptance_206_production_recording.sql" > "$HERE/.x213_206.sql"
run x213_206 .x213_206.sql || { rm -f "$HERE/.x213_206.sql"; tail -5 "$WORK/x213_206.out"; exit 1; }
rm -f "$HERE/.x213_206.sql"
grep -q 'PRODUCTION_RECORDING_206_ACCEPTANCE_OK' "$WORK/x213_206.out"
echo "PASS acceptance_206_production_recording.sql (212 freeze trigger disabled; owner copies without a costing period)"

copy x213_207
psql -X -q -v ON_ERROR_STOP=1 -d x213_207 -c 'ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_stage_wip_month_bounds_211'
run x213_207 acceptance_207_material_backflush.sql || { tail -5 "$WORK/x213_207.out"; exit 1; }
grep -q 'MATERIAL_BACKFLUSH_207_ACCEPTANCE_OK' "$WORK/x213_207.out"
echo "PASS acceptance_207_material_backflush.sql (211 bounds trigger disabled)"

copy x213_208
psql -X -q -v ON_ERROR_STOP=1 -d x213_208 -c 'ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_stage_wip_month_bounds_211'
if run x213_208 acceptance_208_material_issue_local_period.sql; then echo "208 suite unexpectedly passed"; exit 1; fi
test "$(grep -c 'ERROR' "$WORK/x213_208.out")" = 1
grep -q 'ERROR:  PR208_1C_MANUAL_ROW' "$WORK/x213_208.out"
echo "EXPECTED acceptance_208_material_issue_local_period.sql stops at PR208_1C_MANUAL_ROW (as under 211 and 212)"

copy x213_211
if run x213_211 acceptance_211_material_issue_local_wip.sql; then echo "211 suite unexpectedly passed"; exit 1; fi
test "$(grep -c 'ERROR' "$WORK/x213_211.out")" = 1
grep -q 'ERROR:  AP211_5_CURRENT_DATE: public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)' "$WORK/x213_211.out"
echo "EXPECTED acceptance_211_material_issue_local_wip.sql stops at AP211_5_CURRENT_DATE (as under 212)"

copy x213_209
p2 x213_209
python3 -I - "$HERE/../../../sql/migrations/209_stage_cost_engine.sql" > "$WORK/decide_count_pre213.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
i = s.index('CREATE FUNCTION public.rpc_decide_stage_period_count_209(')
j = s.index('$fn$;', s.index('AS $fn$', i)) + 5
print(s[i:j].replace('CREATE FUNCTION', 'CREATE OR REPLACE FUNCTION', 1))
PY
psql -X -q -v ON_ERROR_STOP=1 -d x213_209 -f "$WORK/decide_count_pre213.sql"
test "$(psql -X -At -d x213_209 -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)'::regprocedure")" \
  = da26a892be1d05a96e0636c0e05f1e7c
test "$(grep -c 'STAGE_COST_LATE_PERIOD_UNDECIDED' "$HERE/acceptance_209_stage_cost_engine.sql")" = 2
sed 's/STAGE_COST_LATE_PERIOD_UNDECIDED/STAGE_COST_LATE_LEGACY_ENTRY/g' "$HERE/acceptance_209_stage_cost_engine.sql" > "$HERE/.x213_209.sql"
run x213_209 .x213_209.sql || { rm -f "$HERE/.x213_209.sql"; tail -5 "$WORK/x213_209.out"; exit 1; }
rm -f "$HERE/.x213_209.sql"
grep -q 'SC209_ACCEPTANCE_PASS' "$WORK/x213_209.out"
echo "PASS acceptance_209_stage_cost_engine.sql (P2 entry point re-granted; pre-213 count decision; UNDECIDED -> LEGACY_ENTRY)"

copy x213_209c
p2 x213_209c
python3 -I - "$HERE/acceptance_209_concurrency.sh" > "$HERE/.x213_209c.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = '''run_pair K1b "$(approve_calc_sql "$(id K1B.calc)")" "$(approve_record_sql "$R_K1B")" OK
expect_eq 'K1b calc approved' "$(calc_state "$(id K1B.calc)")" approved
set +e; psql -X -q -v ON_ERROR_STOP=1 -c "$(calc_sql K1B 1) COMMIT;" > "$OUT/K1b.recalc" 2>&1; rc=$?; set -e
{ [ $rc -ne 0 ] && grep -q STAGE_COST_LATE_PERIOD_UNDECIDED "$OUT/K1b.recalc"; } || { cat "$OUT/K1b.recalc"; echo 'SC209_CONC_K1b_EXPECTED_LATE'; exit 1; }
'''
new = '''run_pair K1b "$(approve_calc_sql "$(id K1B.calc)")" "$(approve_record_sql "$R_K1B")" 'MFG_LATE_QTY_RECONCILIATION_REQUIRED'
expect_eq 'K1b calc approved' "$(calc_state "$(id K1B.calc)")" approved
expect_eq 'K1b record left submitted (213, E1-b)' "$(status_of "$R_K1B")" submitted
'''
assert s.count(old) == 1
print(s.replace(old, new), end='')
PY
PGDATABASE=x213_209c bash "$HERE/.x213_209c.sh" > "$WORK/x213_209c.out" 2>&1 || { rm -f "$HERE/.x213_209c.sh"; tail -5 "$WORK/x213_209c.out"; exit 1; }
rm -f "$HERE/.x213_209c.sh"
grep -q 'STAGE_COST_ENGINE_209_CONCURRENCY_OK' "$WORK/x213_209c.out"
echo "PASS acceptance_209_concurrency.sh (P2 entry point re-granted; K1b: the late record needs a reconciliation)"

for d in x213_204 x213_206 x213_207 x213_208 x213_211 x213_209 x213_209c; do dropdb --if-exists "$d" >/dev/null 2>&1; done
echo LATE_COSTING_PERIOD_213_REGRESSION_EXCEPTIONS_OK
