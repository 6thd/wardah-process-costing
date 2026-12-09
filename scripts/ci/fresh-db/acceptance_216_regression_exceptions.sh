#!/usr/bin/env bash
# Migration 216: the earlier suites whose outcome 216 changes on purpose (runbook 216 §7). Runs the 215 exceptions script
# (itself the 214 and 213 ones) on a database through 216, with one suite replaced by a copy where six checks of the
# 214 cutover report suite (acceptance_214_cutover_report.sql) assert the 216 behavior instead of the 214 one:
#   R2  no writer is left unconverted: the report no longer blocks CUTOVER_WRITERS_NOT_CONVERTED (still not ready).
#   R3c the -0.0050 residual of the fixture's opening stock is no longer an account residual: the rows are a manual group
#       (svd 11.0050, amount 11.01; see R4) that blocks, and the account shows -11.0100 until it is classified.
#   R4  the fixture's 'Opening Stock' rows have no replayed source (no writer of the repository wrote them); 216 puts
#       such rows in the manual group of their control account (design §4.3أ as implemented, finding reported to the
#       owner): the transfer ±7.6717 and the openings are unchanged, but the group (11.0050, amount 11.01) blocks
#       CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED until it is classified, so the two accounts' unexplained sum is -11.0100
#       instead of -0.0050 (the suite's manual journal of 11.01 stays in the ledger column).
#   X3  with the explicit key the execution is no longer CUTOVER_WRITERS_NOT_CONVERTED (the five writers are converted):
#       it is refused with the first blocking reason of the report (CUTOVER_EARLIER_PERIOD_OPEN), with no effect.
#   X4  the refusal still carries every blocking reason, and an empty list of writers left.
#   X6  the gate FOR UPDATE is still the first lock, in the 216 execution body: after the explicit-key check, before the
#       state read (the two public signatures delegate to it).
# Each replaced text must occur exactly once. Every other suite runs unchanged. Then the 214 A4 ten-session stress runs
# on a P2-patched copy (215 runbook §7) of the database through 216.
# Usage: PGDATABASE=<db through 216> bash acceptance_216_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
: "${PGDATABASE:?PGDATABASE is required}"
trap 'rm -f "$HERE/.x216_214cr.sql" "$HERE/.x216_exc.sh" "$HERE/.x216_exc.out" "$HERE/.x216_a4.out"' EXIT
python3 -I - "$HERE/acceptance_214_cutover_report.sql" > "$HERE/.x216_214cr.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
def sub(old, new):
    global s
    assert s.count(old) == 1, old[:80]
    s = s.replace(old, new)
sub("""                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_WRITERS_NOT_CONVERTED')
                  AND current_setting('f.r')::jsonb->'unconverted_writers' = jsonb_build_array(
                        'public.rpc_cancel_stock_adjustment(uuid,text)', 'public.rpc_manual_stock_movement_v2(jsonb)',
                        'public.rpc_post_delivery_note(jsonb)', 'public.rpc_post_goods_receipt(jsonb)', 'public.rpc_submit_stock_adjustment(uuid)'),
                  'R2 s2: not ready; the five writers left for ت10-ب are listed (CUTOVER_WRITERS_NOT_CONVERTED)',""",
"""                  AND NOT pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_WRITERS_NOT_CONVERTED')
                  AND current_setting('f.r')::jsonb->'unconverted_writers' = '[]'::jsonb,
                  'R2 (216) s2: not ready (other reasons); no writer left unconverted',""")
sub("""SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'unexplained')::numeric = -0.0050
                  AND pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_UNEXPLAINED_DIFFERENCE'),
                  'R3c the residual -0.0050 is reported and blocks (never buried in the rounding account)');""",
"""SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'unexplained')::numeric = -11.0100
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->'items'->>'manual_movements')::numeric = 11.0050
                  AND pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_UNEXPLAINED_DIFFERENCE')
                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED')
                  AND (current_setting('f.r')::jsonb->'manual_movements'->0->>'svd_sum')::numeric = 11.0050
                  AND (current_setting('f.r')::jsonb->'manual_movements'->0->>'amount')::numeric = 11.01,
                  'R3c (216) the opening-stock rows (11.0050) are a manual group of 11.01; its -0.0050 and the account both block (never buried)');""")
sub("""                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->>'unexplained')::numeric
                      + (pg_temp.acc(current_setting('f.r4')::jsonb, '1320')->>'unexplained')::numeric = -0.0050,
                  'R4 pre-cutover remap: the rows stay with 1310 (account in force), the bins with 1320; transfer ±7.6717, same residual');""",
"""                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->'items'->>'manual_movements')::numeric = 11.0050
                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->>'unexplained')::numeric
                      + (pg_temp.acc(current_setting('f.r4')::jsonb, '1320')->>'unexplained')::numeric = -11.0100
                  AND current_setting('f.r4')::jsonb->'manual_movements'->0->>'status' = 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED'
                  AND (current_setting('f.r4')::jsonb->'manual_movements'->0->>'amount')::numeric = 11.01
                  AND current_setting('f.r4')::jsonb->'manual_movements'->0->'voucher_types' = '["Opening Stock"]'::jsonb
                  AND current_setting('f.r4')::jsonb->'blocking' ? 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED',
                  'R4 (216) pre-cutover remap: transfer ±7.6717, openings unchanged; the opening-stock rows are a manual group of 11.0050 (11.01) that blocks until classified');""")
sub("""                       'CUTOVER_WRITERS_NOT_CONVERTED', 'X3 with the explicit key: CUTOVER_WRITERS_NOT_CONVERTED, no cutover row, opening, entry or marker'), ''), false);""",
"""                       'CUTOVER_EARLIER_PERIOD_OPEN', 'X3 (216) with the explicit key: the first blocking reason, no cutover row, opening, entry or marker'), ''), false);""")
sub("""SELECT pg_temp.ok(current_setting('f.x3') LIKE '%CUTOVER_UNEXPLAINED_DIFFERENCE%' AND current_setting('f.x3') LIKE '%rpc_post_goods_receipt(jsonb)%',
                  'X4 the refusal carries every blocking reason of the report and the writers left', current_setting('f.x3'));""",
"""SELECT pg_temp.ok(current_setting('f.x3')::jsonb->'blocking' ? 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                  AND current_setting('f.x3')::jsonb->'blocking' ? 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED'
                  AND current_setting('f.x3')::jsonb->'unconverted_writers' = '[]'::jsonb,
                  'X4 (216) the refusal carries every blocking reason of the report; no writer left', current_setting('f.x3'));""")
sub("""SELECT pg_temp.ok((SELECT position('inventory_gl_gates_214' IN prosrc) > 0
                          AND position('inventory_gl_gates_214' IN prosrc) < position('inventory_gl_cutover_report_core_214' IN prosrc)
                          AND position('FOR UPDATE' IN prosrc) < position('inventory_gl_cutover_report_core_214' IN prosrc)
                          AND position('require_explicit_grant_214' IN prosrc) < position('inventory_gl_gates_214' IN prosrc)
                   FROM pg_proc WHERE oid = 'public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)'::regprocedure),
                  'X6 §4.7.1: the gate FOR UPDATE is the first lock, before any read of the sources');""",
"""SELECT pg_temp.ok((SELECT position('inventory_gl_gates_214' IN prosrc) > 0
                          AND position('inventory_gl_gates_214' IN prosrc) < position('inventory_cutover_state_216' IN prosrc)
                          AND position('FOR UPDATE' IN prosrc) < position('inventory_cutover_state_216' IN prosrc)
                          AND position('require_explicit_grant_214' IN prosrc) < position('inventory_gl_gates_214' IN prosrc)
                   FROM pg_proc WHERE oid = 'wardah_internal.inventory_gl_cutover_execute_216(uuid,date,jsonb,jsonb,text,integer)'::regprocedure)
                  AND (SELECT bool_and(prosrc ~ 'inventory_gl_cutover_execute_216|rpc_execute_inventory_gl_cutover_214')
                       FROM pg_proc WHERE proname = 'rpc_execute_inventory_gl_cutover_214'),
                  'X6 (216) the gate FOR UPDATE is the first lock of the execution body, before any read of the sources');""")
print(s, end='')
PY
python3 -I - "$HERE/acceptance_215_regression_exceptions.sh" > "$HERE/.x216_exc.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = 'acceptance_214_cutover_report.sql acceptance_214_rounding_close_review.sql'
assert s.count(old) == 1
s = s.replace(old, '.x216_214cr.sql acceptance_214_rounding_close_review.sql')
old = 'echo MFG_COMPLETION_215_REGRESSION_EXCEPTIONS_OK'
assert s.count(old) == 1
s = s.replace(old, 'echo "  PASS acceptance_214_cutover_report.sql as .x216_214cr.sql (216: R2, R3c, R4, X3, X4, X6)"\necho INVENTORY_WRITERS_216_REGRESSION_EXCEPTIONS_OK')
print(s, end='')
PY
bash "$HERE/.x216_exc.sh" | tee "$HERE/.x216_exc.out"
tail -n 1 "$HERE/.x216_exc.out" | grep -qx 'INVENTORY_WRITERS_216_REGRESSION_EXCEPTIONS_OK'
rm -f "$HERE/.x216_exc.out"
# The 214 A4 stress (ten writers around a cutover that holds the gate) on 216, with the same P2 patch (review 5 of 215):
# the 216 writers keep the gate contract under saturation.
A4="${PGDATABASE}_a4x"
dropdb --if-exists "$A4" >/dev/null 2>&1
createdb -T "$PGDATABASE" "$A4"
. <(sed -n '/^p2_patch() {/,/^}/p' "$HERE/acceptance_215_regression_exceptions.sh")
p2_patch "$A4"
PGDATABASE="$A4" bash "$HERE/acceptance_214_a4_stress.sh" > "$HERE/.x216_a4.out" 2>&1 || { tail -20 "$HERE/.x216_a4.out"; dropdb --if-exists "$A4"; exit 1; }
tail -n 1 "$HERE/.x216_a4.out" | grep -qx 'ISSUE_GL_POSTING_214_A4_STRESS_OK'
rm -f "$HERE/.x216_a4.out"
dropdb --if-exists "$A4" >/dev/null 2>&1
echo "  PASS acceptance_214_a4_stress.sh (P2 patch)"
echo INVENTORY_WRITERS_216_REGRESSION_EXCEPTIONS_OK
