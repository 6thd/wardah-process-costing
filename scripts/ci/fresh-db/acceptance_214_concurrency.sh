#!/usr/bin/env bash
# Migration 214: the organization inventory GL gate is the FIRST lock of every writer (design §4.7.1; review of
# 2026-12-06, item 4), proven with real sessions, plus a negative control that shows the probe catches a violation.
#   Session A holds the gate row FOR UPDATE (as the cutover does) for a few seconds.
#   Session B starts a writer (manual issue, return) as an ordinary member: it must wait on the gate.
#   Session C, while B waits, checks that B is blocked by A and that B holds nothing else: the order, work order,
#   reservation, bin and WIP rows can be locked FOR UPDATE NOWAIT, and B holds no advisory lock. Then A commits and
#   B must complete.
#   Negative control: a test-only function that locks the order row before the gate. The same probe must report
#   the violation (the order row cannot be locked NOWAIT), so a writer that took any lock before the gate would fail.
# The approval path (rpc_transition_production_entry_206 -> backflush) is checked by body order in the acceptance
# file (L2), where the gate call must precede every lock statement.
# Usage: PGDATABASE=<db through 214> bash acceptance_214_concurrency.sh   (creates and drops one database from it).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_c214"
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1
U1=52140214-0000-0000-0000-000000000a01
MO=52140214-0000-0000-0000-0000000003a1
WO=52140214-0000-0000-0000-0000000004a1
WA=52140214-0000-0000-0000-0000000000f1
P1=52140214-0000-0000-0000-0000000002f1
R1=52140214-0000-0000-0000-0000000007a1
L1=52140214-0000-0000-0000-0000000006a1
STAGE=52140214-0000-0000-0000-0000000000e1
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
# Fixtures committed; one issue of P1 (0.5 kg) to return later; a test-only writer that breaks the lock order.
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction ) > "$OUT/fixture.out" 2>&1 <<SQL
\i acceptance_214_fixtures.sql
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000c0e1', '[{"p":"$P1","q":0.5}]');
CREATE FUNCTION public.t214_bad_writer() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS \$fn\$
BEGIN
  PERFORM 1 FROM public.manufacturing_orders WHERE id = '$MO' FOR UPDATE;
  PERFORM wardah_internal.inventory_gl_gate_take_214('$G');
END
\$fn\$;
GRANT EXECUTE ON FUNCTION public.t214_bad_writer() TO authenticated;
SQL
CONS=$(psql -X -At -d "$DB" -c "SELECT id FROM public.material_consumption WHERE org_id = '$G' ORDER BY created_at LIMIT 1")
test -n "$CONS"

as_member() { # SQL prefix: an ordinary member session (the issuer)
  printf "SET application_name = 'b214'; BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true); SELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true); SET LOCAL ROLE authenticated; " "$U1" "$U1"
}
probe() { # session C: prints HELD_NOTHING_ELSE or the first violation
  psql -X -At -v ON_ERROR_STOP=1 -d "$DB" <<SQL
DO \$p\$
DECLARE v_b int; v_a int; v_what text := NULL;
BEGIN
  SELECT pid INTO v_b FROM pg_stat_activity WHERE application_name = 'b214' AND state = 'active' LIMIT 1;
  SELECT pid INTO v_a FROM pg_stat_activity WHERE application_name = 'a214' LIMIT 1;
  IF v_b IS NULL THEN RAISE EXCEPTION 'C214_PROBE_NO_WRITER'; END IF;
  IF NOT (v_a = ANY (pg_blocking_pids(v_b))) THEN RAISE EXCEPTION 'C214_PROBE_WRITER_NOT_BLOCKED_BY_GATE'; END IF;
  IF EXISTS (SELECT 1 FROM pg_locks WHERE pid = v_b AND locktype = 'advisory') THEN v_what := 'advisory lock'; END IF;
  BEGIN
    PERFORM 1 FROM public.manufacturing_orders WHERE id = '$MO' FOR UPDATE NOWAIT;
    PERFORM 1 FROM public.work_orders WHERE id = '$WO' FOR UPDATE NOWAIT;
    PERFORM 1 FROM public.material_reservations WHERE id = '$R1' FOR UPDATE NOWAIT;
    PERFORM 1 FROM public.bins WHERE product_id = '$P1' AND warehouse_id = '$WA' FOR UPDATE NOWAIT;
    PERFORM 1 FROM public.stage_wip_log WHERE id = '$L1' FOR UPDATE NOWAIT;
    PERFORM 1 FROM public.products WHERE id = '$P1' FOR UPDATE NOWAIT;
  EXCEPTION WHEN lock_not_available THEN
    v_what := COALESCE(v_what, 'row lock: ' || SQLERRM);
  END;
  RAISE NOTICE 'C214_PROBE %', COALESCE('VIOLATION ' || v_what, 'HELD_NOTHING_ELSE');
END
\$p\$;
SQL
}
run_case() { # $1 label, $2 writer SQL (as member), $3 expected probe result (HELD_NOTHING_ELSE | VIOLATION)
  psql -X -q -At -d "$DB" -c "SET application_name = 'a214'" \
    -c "BEGIN; SELECT 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = '$G' FOR UPDATE; SELECT pg_sleep(6); COMMIT;" \
    > "$OUT/$1.a" 2>&1 &
  local a=$!
  sleep 1
  { printf '%s' "$(as_member)$2; COMMIT;"; } | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/$1.b" 2>&1 &
  local b=$!
  sleep 2
  probe > "$OUT/$1.c" 2>&1 || { cat "$OUT/$1.c"; echo "C214_$1_PROBE_FAILED"; exit 1; }
  wait "$a"
  local rc=0; wait "$b" || rc=$?
  grep -q "C214_PROBE $3" "$OUT/$1.c" || { cat "$OUT/$1.c"; echo "C214_$1_EXPECTED_$3"; exit 1; }
  [ $rc -eq 0 ] || { cat "$OUT/$1.b"; echo "C214_$1_WRITER_FAILED_AFTER_GATE"; exit 1; }
  echo "PASS C214 $1: $(grep -o 'C214_PROBE .*' "$OUT/$1.c")"
}

ISSUE_LINES="[{\"item_id\":\"$P1\",\"reservation_id\":\"$R1\",\"warehouse_id\":\"$WA\",\"work_order_id\":\"$WO\",\"uom_id\":\"$(psql -X -At -d "$DB" -c "SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL")\",\"quantity\":0.25,\"consumption_type\":\"MANUAL\"}]"
run_case A1_ISSUE "SELECT public.rpc_consume_material_event('$MO', '$STAGE', gen_random_uuid(), '$ISSUE_LINES'::jsonb)" HELD_NOTHING_ELSE
run_case A2_RETURN "SELECT public.rpc_return_material_issue_207('$G', '$CONS', 0.1, 'back', gen_random_uuid())" HELD_NOTHING_ELSE
run_case N1_BAD_ORDER "SELECT public.t214_bad_writer()" VIOLATION

# G8/G9 (review item 1) across real transactions, mode p2 by fixture (as in the acceptance file): a system entry
# committed by the issue cannot be extended or edited by a later transaction, even by the owner with the 184 and
# posted-entry triggers disabled in this test database only (corrupt-data preparation, not an operational path).
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction > "$OUT/p2.out" 2>&1 <<SQL
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before)
SELECT '$G', a, r, 0, 0 FROM (VALUES ('52140214-0000-0000-0000-000000001310'::uuid, 'inventory'),
                                     ('52140214-0000-0000-0000-000000001340'::uuid, 'wip')) v(a, r);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq)
SELECT '$G', (now() AT TIME ZONE 'Asia/Riyadh')::date, max(entry_seq) FROM public.stock_ledger_entries;
SQL
printf '%s' "$(as_member)SELECT public.rpc_consume_material_event('$MO', '$STAGE', gen_random_uuid(), '$ISSUE_LINES'::jsonb); COMMIT;" \
  | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/g8issue.out" 2>&1 || { cat "$OUT/g8issue.out"; echo C214_G8_ISSUE_FAILED; exit 1; }
SYS=$(psql -X -At -d "$DB" -c "SELECT entry_id FROM wardah_internal.inventory_gl_system_entries_214 WHERE org_id = '$G' LIMIT 1")
test -n "$SYS" || { echo C214_G8_NO_SYSTEM_ENTRY; exit 1; }
if psql -X -q -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/g8.out" 2>&1 <<SQL
BEGIN;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER trg_wardah_184_posted_entry_integrity_lines;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER USER;
ALTER TABLE public.gl_entry_lines ENABLE TRIGGER zz_inventory_gl_control_account_guard_214;
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
VALUES ('$G', '$G', '$SYS', 9, '52140214-0000-0000-0000-000000001310', 1, 0),
       ('$G', '$G', '$SYS', 10, '52140214-0000-0000-0000-000000005991', 0, 1);
COMMIT;
SQL
then echo C214_G8_LINE_ADDED_LATER_ACCEPTED; exit 1; fi
grep -q 'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY' "$OUT/g8.out" || { cat "$OUT/g8.out"; echo C214_G8_WRONG_REFUSAL; exit 1; }
echo "PASS C214 G8 a later transaction cannot add a control-account line to a committed system entry (owner, other guards off)"
if psql -X -q -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/g9.out" 2>&1 <<SQL
BEGIN;
ALTER TABLE public.gl_entries DISABLE TRIGGER USER;
ALTER TABLE public.gl_entries ENABLE TRIGGER zz_inventory_gl_control_account_guard_214;
UPDATE public.gl_entries SET description = 'edited later' WHERE id = '$SYS';
COMMIT;
SQL
then echo C214_G9_LATER_EDIT_ACCEPTED; exit 1; fi
grep -q 'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY' "$OUT/g9.out" || { cat "$OUT/g9.out"; echo C214_G9_WRONG_REFUSAL; exit 1; }
echo "PASS C214 G9 a later transaction cannot edit a committed system entry (owner, other guards off)"

dropdb "$DB"
echo ISSUE_GL_POSTING_214_CONCURRENCY_OK
