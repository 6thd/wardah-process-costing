#!/usr/bin/env bash
# Migration 214, design §9 A4 (runbook §8.1): no double counting and no loss across the cutover, under load.
#   Ten real member sessions issue and return material in separate transactions at random moments (random sleeps,
#   random quantities at 4dp, returns of the session's own earlier issues). While they run, the cutover fixture takes
#   the organization gate FOR UPDATE at a random moment (after at least 20 stress movements exist), reads the openings
#   under it, holds the gate for a random time, writes the opening entry and the cutover row (cutover_seq) and commits.
#   (The cutover RPC refuses CUTOVER_WRITERS_NOT_CONVERTED in 214, so the fixture does what the cutover will do about
#   locks and openings, as in acceptance_214_sessions.sh.)
# Proven afterwards, for every movement row of the stress (A4s1..A4s9):
#   s1 no session failed (no ERROR in any session output) and every planned transaction committed;
#   s2 at least one writer was seen waiting on the cutover (pg_blocking_pids), and both sides of the cutover are
#      non-empty (movements at or before cutover_seq, and after it);
#   s3 every row at or before cutover_seq has no GL fields and no system entry of its transaction (it is in the
#      opening, not posted);
#   s4 every row after cutover_seq has gl_amount and gl_account_id; its transaction has at most one system entry, whose
#      line on that account equals gl_amount; a row without an entry must have gl_amount = 0 (all-zero movement, A4c);
#   s5 no system entry of a writer belongs to a transaction without a movement after the cutover (no orphan / double);
#   s6 the inventory opening = sum over bins of round2(sum of stock_value_difference up to cutover_seq);
#   s7 the reconciliation is exactly zero (method p2) for inventory, WIP and the rounding identity;
#   s8 no pending row and no transaction marker is left behind;
#   s9 repeated with a second random seed (two independent runs; A4_RUNS overrides).
# Usage: PGDATABASE=<db through 214> bash acceptance_214_a4_stress.sh   (creates and drops databases from it).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
RUNS=${A4_RUNS:-2}
SESSIONS=${A4_SESSIONS:-10}
OPS=${A4_OPS:-24}
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1
U1=52140214-0000-0000-0000-000000000a01
MO=52140214-0000-0000-0000-0000000003a1
WO=52140214-0000-0000-0000-0000000004a1
WA=52140214-0000-0000-0000-0000000000f1
STAGE=52140214-0000-0000-0000-0000000000e1
P1=52140214-0000-0000-0000-0000000002f1
P2=52140214-0000-0000-0000-0000000002f2
R1=52140214-0000-0000-0000-0000000007a1
R2=52140214-0000-0000-0000-0000000007a2
fail() { echo "A4_FAIL: $*"; echo "(session outputs in $OUT)"; exit 1; }

T="${SRC}_a4t"
dropdb --if-exists "$T" >/dev/null 2>&1
createdb -T "$SRC" "$T"
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$T" --single-transaction ) > "$OUT/fixture.out" 2>&1 <<SQL || { cat "$OUT/fixture.out"; fail fixture; }
\i acceptance_214_fixtures.sql
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code)
VALUES ('$G', 'ROUNDING_DIFFERENCE', '5990', '5990');
UPDATE public.material_reservations SET quantity_reserved = 1000 WHERE org_id = '$G';
-- More stock (mode none): P1 +200 kg at 3.3333333..., P2 +200 kg at 1.0070 (odd rates, so 4dp and 2dp rounding move).
SELECT public.wardah_apply_stock_incoming('$G', '$P1', '$WA', 200, 10.0 / 3, 'Opening Stock', gen_random_uuid(), 'A4-OPEN-1', NULL::date, NULL::uuid);
SELECT public.wardah_apply_stock_incoming('$G', '$P2', '$WA', 200, 1.007, 'Opening Stock', gen_random_uuid(), 'A4-OPEN-2', NULL::date, NULL::uuid);
SQL
UOM=$(psql -X -At -d "$T" -c "SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL")
BASE_SEQ=$(psql -X -At -d "$T" -c "SELECT COALESCE(max(entry_seq), 0) FROM public.stock_ledger_entries")

member() { # BEGIN + member claims (issuer U1)
  printf "BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true) \\\\g /dev/null\nSELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true) \\\\g /dev/null\nSET LOCAL ROLE authenticated;\n" "$U1" "$U1"
}
session_sql() { # $1 session number: OPS transactions (3 issues : 1 return of the session's last issue)
  local s=$1 k p r q
  echo "SET application_name = 'a4w$s';"
  printf '%s\n' "\\set c ''"
  for k in $(seq 1 "$OPS"); do
    echo "SELECT pg_sleep(random() * ${A4_GAP:-1.2}) \\g /dev/null"
    if [ $((k % 4)) -eq 0 ]; then
      member
      echo "SELECT public.rpc_return_material_issue_207('$G', NULLIF(:'c', '')::uuid, 0.0$((RANDOM % 300 + 100)), 'a4', gen_random_uuid()) \\g /dev/null"
      echo "COMMIT;"
      printf '%s\n' '\echo A4_TX_DONE'
    else
      if [ $((RANDOM % 2)) -eq 0 ]; then p=$P1; r=$R1; else p=$P2; r=$R2; fi
      q="0.$((RANDOM % 9000 + 1000))"
      member
      echo "SELECT (public.rpc_consume_material_event('$MO', '$STAGE', gen_random_uuid(), '[{\"item_id\":\"$p\",\"reservation_id\":\"$r\",\"warehouse_id\":\"$WA\",\"work_order_id\":\"$WO\",\"uom_id\":\"$UOM\",\"quantity\":$q,\"consumption_type\":\"MANUAL\"}]'::jsonb))->'consumption_ids'->>0 AS c \\gset"
      echo "COMMIT;"
      printf '%s\n' '\echo A4_TX_DONE'
    fi
  done
}
cutover_sql() { # $1 seconds the gate is held after the openings are read
  cat <<SQL
SET application_name = 'a4cut';
BEGIN;
SELECT 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = '$G' FOR UPDATE;
CREATE TEMP TABLE a4_open ON COMMIT DROP AS
SELECT a.acc, a.role, a.opening,
       COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries e ON e.id = l.entry_id
                 WHERE l.account_id = a.acc AND e.status = 'posted'), 0) AS ledger
FROM (SELECT w.inventory_account_id AS acc, 'inventory'::text AS role, COALESCE(sum(round(b.stock_value, 2)), 0) AS opening
      FROM public.warehouses w LEFT JOIN public.bins b ON b.warehouse_id = w.id
      WHERE w.org_id = '$G' AND w.inventory_account_id IS NOT NULL GROUP BY w.inventory_account_id
      UNION ALL
      SELECT '52140214-0000-0000-0000-000000001340'::uuid, 'wip', COALESCE(sum(round(cost_material, 2)), 0)
      FROM public.stage_wip_log WHERE org_id = '$G') a;
SELECT pg_sleep($1);
DO \$c\$
DECLARE v uuid := gen_random_uuid(); v_tot numeric; v_n int := 0; r record;
BEGIN
  SELECT sum(opening - ledger) INTO v_tot FROM a4_open;
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
  VALUES (v, '$G', 'A4-CUT', (now() AT TIME ZONE 'Asia/Riyadh')::date, 'adjustment', 'draft', v_tot, v_tot, 'INVENTORY_CUTOVER');
  FOR r IN SELECT * FROM a4_open WHERE opening <> ledger ORDER BY acc LOOP
    v_n := v_n + 1;
    INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
    VALUES ('$G', '$G', v, v_n, r.acc, greatest(r.opening - r.ledger, 0), greatest(r.ledger - r.opening, 0));
  END LOOP;
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  VALUES ('$G', '$G', v, v_n + 1, '52140214-0000-0000-0000-000000003200', 0, v_tot);
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
  INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before)
  SELECT '$G', acc, role, opening, ledger FROM a4_open;
  INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
  SELECT '$G', (now() AT TIME ZONE 'Asia/Riyadh')::date, max(entry_seq), v FROM public.stock_ledger_entries;
  INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
  VALUES (v, '$G', 'inventory_cutover', 'a4-fixture');
END
\$c\$;
COMMIT;
SQL
}

for run in $(seq 1 "$RUNS"); do
  DB="${SRC}_a4r$run"
  dropdb --if-exists "$DB" >/dev/null 2>&1
  createdb -T "$T" "$DB"
  pids=()
  for s in $(seq 1 "$SESSIONS"); do
    session_sql "$s" > "$OUT/r$run.s$s.sql"
    psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" -f "$OUT/r$run.s$s.sql" > "$OUT/r$run.s$s.out" 2>&1 &
    pids+=($!)
  done
  # The cutover at a random moment once at least 20 stress movements exist.
  for _ in $(seq 1 200); do
    n=$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.stock_ledger_entries WHERE entry_seq > $BASE_SEQ")
    [ "$n" -ge 20 ] && break; sleep 0.05
  done
  sleep "0.$((RANDOM % 4))"
  hold="0.$((RANDOM % 5 + 4))"
  cutover_sql "$hold" | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/r$run.cut" 2>&1 &
  cpid=$!
  waited=f
  while kill -0 "$cpid" 2>/dev/null; do
    w=$(psql -X -At -d "$DB" -c "SELECT EXISTS (SELECT 1 FROM pg_stat_activity w, pg_stat_activity h
          WHERE w.application_name LIKE 'a4w%' AND h.application_name = 'a4cut' AND h.pid = ANY (pg_blocking_pids(w.pid)))")
    [ "$w" = t ] && { waited=t; break; }
    sleep 0.02
  done
  rc=0; wait "$cpid" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/r$run.cut"; fail "run $run: the cutover fixture failed"; }
  for p in "${pids[@]}"; do rc=0; wait "$p" || rc=$?; [ $rc -eq 0 ] || fail "run $run: a session stopped on an error"; done

  # s1
  if grep -l "ERROR" "$OUT"/r$run.s*.out >/dev/null 2>&1; then grep -h "ERROR" "$OUT"/r$run.s*.out | head -5; fail "run $run s1 a session reported an error"; fi
  done_tx=$(cat "$OUT"/r$run.s*.out | grep -c A4_TX_DONE || true)
  [ "$done_tx" -eq $((SESSIONS * OPS)) ] || fail "run $run s1 committed $done_tx of $((SESSIONS * OPS)) transactions"
  echo "PASS A4 run $run s1 $SESSIONS sessions x $OPS transactions committed, no error"
  # s2
  [ "$waited" = t ] || fail "run $run s2 no writer was seen waiting on the cutover"
  read -r pre post < <(psql -X -At -F ' ' -d "$DB" -c "SELECT count(*) FILTER (WHERE s.entry_seq <= c.cutover_seq), count(*) FILTER (WHERE s.entry_seq > c.cutover_seq)
     FROM public.stock_ledger_entries s, wardah_internal.inventory_gl_cutover_214 c WHERE s.org_id = '$G' AND s.entry_seq > $BASE_SEQ")
  [ "$pre" -gt 0 ] && [ "$post" -gt 0 ] || fail "run $run s2 one side of the cutover is empty (before $pre, after $post)"
  echo "PASS A4 run $run s2 a writer waited on the cutover gate; movements before $pre, after $post"
  # s3..s8 in one read-only query set
  res=$(psql -X -At -v ON_ERROR_STOP=1 -d "$DB" <<SQL
CREATE TEMP VIEW mv AS
SELECT s.id, s.entry_seq, s.voucher_type, s.gl_amount, s.gl_account_id, s.product_id, s.warehouse_id, s.stock_value_difference,
       (s.xmin::text)::bigint AS x, c.cutover_seq, s.entry_seq <= c.cutover_seq AS before
FROM public.stock_ledger_entries s, wardah_internal.inventory_gl_cutover_214 c
WHERE s.org_id = '$G' AND s.entry_seq > $BASE_SEQ;
CREATE TEMP VIEW se AS
SELECT e.entry_id, ((e.xact::text)::bigint % 4294967296) AS x FROM wardah_internal.inventory_gl_system_entries_214 e
WHERE e.org_id = '$G' AND e.source = 'material_issue';
SELECT 's3 ' || count(*) FROM mv WHERE before AND (gl_amount IS NOT NULL OR gl_account_id IS NOT NULL OR EXISTS (SELECT 1 FROM se WHERE se.x = mv.x));
SELECT 's4 ' || count(*) FROM mv
WHERE NOT before AND (
  gl_amount IS NULL OR gl_account_id IS NULL
  OR (SELECT count(*) FROM se WHERE se.x = mv.x) > 1
  OR ((SELECT count(*) FROM se WHERE se.x = mv.x) = 0 AND gl_amount <> 0)
  OR ((SELECT count(*) FROM se WHERE se.x = mv.x) = 1 AND
      (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM se JOIN public.gl_entry_lines l ON l.entry_id = se.entry_id
       WHERE se.x = mv.x AND l.account_id = mv.gl_account_id) <> mv.gl_amount));
SELECT 's4z ' || count(*) FROM mv WHERE NOT before AND NOT EXISTS (SELECT 1 FROM se WHERE se.x = mv.x);
SELECT 's5 ' || count(*) FROM se WHERE NOT EXISTS (SELECT 1 FROM mv WHERE mv.x = se.x AND NOT mv.before);
SELECT 's6 ' || (SELECT opening FROM wardah_internal.inventory_gl_openings_214 WHERE org_id = '$G' AND account_id = '52140214-0000-0000-0000-000000001310')
       || ' ' || (SELECT sum(v) FROM (SELECT round(sum(s.stock_value_difference), 2) AS v FROM public.stock_ledger_entries s
                   JOIN public.warehouses w ON w.id = s.warehouse_id AND w.inventory_account_id = '52140214-0000-0000-0000-000000001310'
                   WHERE s.org_id = '$G' AND s.entry_seq <= (SELECT cutover_seq FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = '$G')
                   GROUP BY s.product_id, s.warehouse_id) b);
SELECT 's8 ' || ((SELECT count(*) FROM wardah_internal.inventory_gl_pending_214) + (SELECT count(*) FROM wardah_internal.inventory_gl_txn_markers_214));
BEGIN;
SELECT set_config('request.jwt.claim.sub', '52140214-0000-0000-0000-000000000a08', true) \g /dev/null
SELECT set_config('request.jwt.claims', '{"sub":"52140214-0000-0000-0000-000000000a08","role":"authenticated"}', true) \g /dev/null
SET LOCAL ROLE authenticated;
SELECT 's7 ' || (r->>'all_balanced') || ' ' || (r->>'method')
FROM (SELECT public.rpc_subledger_gl_reconciliation((now() AT TIME ZONE 'Asia/Riyadh')::date, '$G'::uuid) AS r) q;
ROLLBACK;
SQL
) || { echo "$res"; fail "run $run checks query failed"; }
  echo "$res" | grep -qx 's3 0' || { echo "$res"; fail "run $run s3 a row before the cutover was posted or carries GL fields"; }
  echo "PASS A4 run $run s3 every movement before the cutover is in the opening only (no GL fields, no entry)"
  echo "$res" | grep -qx 's4 0' || { echo "$res"; fail "run $run s4 a row after the cutover is missing, doubled or differs from its entry"; }
  echo "PASS A4 run $run s4 every movement after the cutover has exactly one entry equal to gl_amount ($(echo "$res" | grep '^s4z' | cut -d' ' -f2) all-zero without an entry)"
  echo "$res" | grep -qx 's5 0' || { echo "$res"; fail "run $run s5 an entry has no movement after the cutover"; }
  echo "PASS A4 run $run s5 no orphan or doubled writer entry"
  read -r _ o e < <(echo "$res" | grep '^s6 ')
  [ -n "$o" ] && [ "$o" = "$e" ] || { echo "$res"; fail "run $run s6 opening $o <> sum of round2(bins at cutover_seq) $e"; }
  echo "PASS A4 run $run s6 inventory opening $o = sum of round2(sum svd per bin up to cutover_seq)"
  echo "$res" | grep -qx 's7 true p2' || { echo "$res"; fail "run $run s7 reconciliation not zero"; }
  echo "PASS A4 run $run s7 reconciliation exactly zero (method p2)"
  echo "$res" | grep -qx 's8 0' || { echo "$res"; fail "run $run s8 pending rows or markers left behind"; }
  echo "PASS A4 run $run s8 no pending row or transaction marker left behind"
  dropdb "$DB"
done
dropdb "$T"
echo ISSUE_GL_POSTING_214_A4_STRESS_OK
