#!/usr/bin/env bash
# Migration 215: real sessions and real COMMIT (design §4.6, §4.7.1, §4.13, §4.14, §9.1 SQL-U2b; owner authorization of
# 2026-12-07: "concurrency ... and real COMMIT tests on PostgreSQL 17").
#   K1   two sessions post the SAME calculation with different keys: the second waits, then STAGE_COST_ALREADY_POSTED;
#        one posting, one receipt, one SLE row.
#   K1s  the same with the SAME key and actor: the second waits, then replays the first result; nothing written twice.
#   K2   two sessions complete the same order (different keys): the second waits, then MFG_ORDER_ALREADY_DONE.
#   K2s  the same with the same key: the second replays.
#   K3   post (last calculation) holds its transaction; the completion waits, then sees the posting and completes.
#   K3r  completion holds its transaction; a post of the same order's last calculation (new key) waits, then is refused.
#   K4   (review 5, P1-2) the approval of a December labor input (50 h = 500.00, no December calculation) holds its
#        transaction; the completion waits on the order lock, then is refused MFG_COMPLETE_UNCOSTED_ENTRY.
#   K4r  the completion holds; a December labor input recorded, submitted and approved in one transaction waits, then is
#        either refused or listed as a closed-order late effect (open until 215 settles it): never lost.
#   C1   done without completion, the row guard disabled inside the transaction: the deferred check refuses the COMMIT
#        (MFG_DONE_REQUIRES_COMPLETION_215); nothing persists, the guard is back enabled ALWAYS.
#   C2   SQL-U2b at a real COMMIT: index dropped, writer writes a second row, the 215 one-row check off: the RPC returns,
#        the COMMIT is refused INVENTORY_GL_POSTING_MISSING; the index, the bodies and the data are as before.
#   C3   TRUNCATE (with CASCADE) of the orders, stage_costs and the 215 tables refused; counts unchanged.
#   C4   after all committed work: the p2 reconciliation is balanced and every 215 row is consistent.
# Every case commits for real (no SET CONSTRAINTS stand-in). Usage:
#   PGDATABASE=<db through 215> bash acceptance_215_sessions.sh   (creates and drops one database from it)
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_s215"
OUT=$(mktemp -d)
ORG=52150215-0000-0000-0000-0000000000a1
POSTER=52150215-0000-0000-0000-000000000a07
COUNTER=52150215-0000-0000-0000-000000000a03
CHECKER=52150215-0000-0000-0000-000000000a04
READER=52150215-0000-0000-0000-000000000a0a
FAILS=0
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true' EXIT

# Fixtures committed. Orders (same figures as acceptance_215_fg_receipt_match.sql): ROLL posted in every order.
#   K1, K1s: FORM calculations approved, unposted          K2, K2s, K3r: everything posted, not completed
#   K3: FORM P(2) posted, FORM P(1) approved unposted       D: in progress (done-bypass)   U: FORM P(2) unposted (U2b)
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction ) > "$OUT/fixture.out" 2>&1 <<'SQL' || { cat "$OUT/fixture.out"; exit 1; }
SET TimeZone = 'UTC';
\i acceptance_215_fixtures.sql
SELECT pg_temp.cutover();
CREATE FUNCTION pg_temp.build(k text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.mo(k, 'P', true, true, 100);
  PERFORM pg_temp.wip(k, 1, 2); PERFORM pg_temp.wip(k, 2, 2); PERFORM pg_temp.wip(k, 2, 1);
  PERFORM pg_temp.move(k, 'start', NULL, 1, 2, 100);
  v_r := pg_temp.rec(k, 1, 2, 100, 0); PERFORM pg_temp.mat(k, 1, 2, 1000, v_r, 100);
  PERFORM pg_temp.inp(k, 1, 2, 'labor_hours', 10); PERFORM pg_temp.count(k, 1, 2, 0, 0, 0);
  PERFORM pg_temp.costed(k || '.r', k, 1, 2);
  PERFORM pg_temp.move(k, 'transfer', 1, 2, 2, 100);
  v_r := pg_temp.rec(k, 2, 2, 80, 0); PERFORM pg_temp.mat(k, 2, 2, 0, v_r, 80);
  PERFORM pg_temp.inp(k, 2, 2, 'labor_hours', 9); PERFORM pg_temp.count(k, 2, 2, 20, 100, 50);
  PERFORM pg_temp.costed(k || '.f', k, 2, 2);
  v_r := pg_temp.rec(k, 2, 1, 20, 0); PERFORM pg_temp.mat(k, 2, 1, 0, v_r, 20);
  PERFORM pg_temp.inp(k, 2, 1, 'labor_hours', 1); PERFORM pg_temp.count(k, 2, 1, 0, 0, 0);
  PERFORM pg_temp.costed(k || '.f1', k, 2, 1);
  PERFORM pg_temp.post(k || ' rolling', pg_temp.id(k || '.r'), lower(k) || '-r');
END
$fn$;
SELECT pg_temp.build(k) FROM unnest(ARRAY['K1', 'K1s', 'K2', 'K2s', 'K3', 'K3r', 'D', 'U', 'K4', 'K4r']) k;
SELECT pg_temp.post(k || ' forming P(2)', pg_temp.id(k || '.f'), lower(k) || '-f') FROM unnest(ARRAY['K2', 'K2s', 'K3', 'K3r', 'K4', 'K4r']) k;
SELECT pg_temp.post(k || ' forming P(1)', pg_temp.id(k || '.f1'), lower(k) || '-f1') FROM unnest(ARRAY['K2', 'K2s', 'K3r', 'K4', 'K4r']) k;
-- K4: a December (current month) labor input on FORM, recorded and submitted; approved in the race.
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES ('52150215-0000-0000-0000-0000000000c1', 'manufacturing.production_inputs.record'),
                                          ('52150215-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve')) r(role_id, key)
JOIN public.permissions p ON p.permission_key = r.key ON CONFLICT DO NOTHING;
SELECT pg_temp.keep('K4.inp', (pg_temp.sc('counter', 'K4 labor record', format(
  'public.rpc_record_production_input_206(%L, %L, 20, ''labor_hours'', ''run'', 50, NULL, %L, %L, NULL, gen_random_uuid())',
  current_setting('mc.org'), pg_temp.id('K4'), now() - interval '20 minutes', now() - interval '10 minutes'))->>'id')::uuid);
SELECT pg_temp.sc('counter', 'K4 labor submit', format('public.rpc_transition_production_entry_206(%L, ''input'', %L, ''submit'', NULL)',
  current_setting('mc.org'), pg_temp.id('K4.inp')));
CREATE TABLE public.t215_ids AS SELECT k, id FROM mc_ids;
SQL
id() { psql -X -At -d "$DB" -c "SELECT id FROM public.t215_ids WHERE k = '$1'"; }
q() { psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
as_user() { # $1 uid, $2 application_name: session prefix
  printf "SET application_name = '%s'; BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true); SELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true); SET LOCAL ROLE authenticated; " "$2" "$1" "$1"
}
post_sql() { printf "SELECT public.rpc_post_stage_cost_215('%s', '%s', '%s', NULL)" "$ORG" "$(id "$1")" "$2"; }
complete_sql() { printf "SELECT public.rpc_complete_manufacturing_order_215('%s', '%s', '%s')" "$ORG" "$(id "$1")" "$2"; }
check() { # $1 label, $2 condition (0 = pass), $3 detail
  if [ "$2" = 0 ]; then echo "PASS $1"; else echo "FAIL $1: $3"; FAILS=$((FAILS + 1)); fi
}
# Session A runs $2 and holds its transaction 4 s; session B runs $3 one second later and must WAIT on a lock; then both
# finish. Leaves A's and B's output in $OUT/$1.a / .b.
race() { # $4 / $5: the users of A and B (default: the poster)
  { printf '%s' "$(as_user "${4:-$POSTER}" a215)$2; SELECT pg_sleep(4); COMMIT;"; } \
    | psql -X -q -At -d "$DB" > "$OUT/$1.a" 2>&1 &
  local a=$!
  sleep 1
  { printf '%s' "$(as_user "${5:-$POSTER}" b215)$3; COMMIT;"; } | psql -X -q -At -d "$DB" > "$OUT/$1.b" 2>&1 &
  local b=$!
  sleep 1.5
  local w
  w=$(q "SELECT COALESCE(max(wait_event_type), 'none') FROM pg_stat_activity WHERE application_name = 'b215' AND state = 'active'")
  wait "$a" || true
  wait "$b" || true
  check "$1 second session waited on a lock" "$([ "$w" = Lock ] && echo 0 || echo 1)" "wait_event_type=$w"
}
ok_out() { ! grep -q 'ERROR' "$1"; }

# K1: same calculation, different keys.
race K1 "$(post_sql K1.f k1-a)" "$(post_sql K1.f k1-b)"
check "K1 first posts" "$(ok_out "$OUT/K1.a" && echo 0 || echo 1)" "$(cat "$OUT/K1.a")"
check "K1 second refused STAGE_COST_ALREADY_POSTED" "$(grep -q 'STAGE_COST_ALREADY_POSTED' "$OUT/K1.b" && echo 0 || echo 1)" "$(cat "$OUT/K1.b")"
got=$(q "SELECT concat_ws('/', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_postings_215 WHERE calc_id = '$(id K1.f)'),
          (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = '$(id K1)'),
          (SELECT count(*) FROM public.stock_ledger_entries s JOIN wardah_internal.mfg_fg_receipts_215 r ON r.id = s.voucher_id WHERE r.mo_id = '$(id K1)'),
          (SELECT count(*) FROM wardah_internal.mfg_idempotency_keys_215 WHERE idempotency_key IN ('k1-a', 'k1-b')))")
check "K1 one posting, one receipt, one SLE, one key" "$([ "$got" = 1/1/1/1 ] && echo 0 || echo 1)" "$got"

# K1s: same key, same actor: the second replays (same receipt id), nothing written twice.
race K1s "$(post_sql K1s.f k1s)" "$(post_sql K1s.f k1s)"
ra=$(grep -o '"receipt_id": "[^"]*"' "$OUT/K1s.a" || true); rb=$(grep -o '"receipt_id": "[^"]*"' "$OUT/K1s.b" || true)
check "K1s both succeed, the second replays the first receipt" \
  "$(ok_out "$OUT/K1s.a" && ok_out "$OUT/K1s.b" && [ -n "$ra" ] && [ "$ra" = "$rb" ] && echo 0 || echo 1)" "$(cat "$OUT/K1s.a" "$OUT/K1s.b")"
got=$(q "SELECT concat_ws('/', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_postings_215 WHERE calc_id = '$(id K1s.f)'),
          (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = '$(id K1s)'),
          (SELECT count(*) FROM public.gl_entries WHERE org_id = '$ORG' AND reference_number = 'MC215-K1s'))")
check "K1s one posting, one receipt, three entries of the order (ROLL; FORM; receipt)" "$([ "$got" = 1/1/3 ] && echo 0 || echo 1)" "$got"

# K2: completion vs completion, different keys.
race K2 "$(complete_sql K2 k2-a)" "$(complete_sql K2 k2-b)"
check "K2 first completes" "$(ok_out "$OUT/K2.a" && echo 0 || echo 1)" "$(cat "$OUT/K2.a")"
check "K2 second refused MFG_ORDER_ALREADY_DONE" "$(grep -q 'MFG_ORDER_ALREADY_DONE' "$OUT/K2.b" && echo 0 || echo 1)" "$(cat "$OUT/K2.b")"
got=$(q "SELECT concat_ws('/', (SELECT count(*) FROM wardah_internal.mfg_completions_215 WHERE mo_id = '$(id K2)'),
          (SELECT status FROM public.manufacturing_orders WHERE id = '$(id K2)'),
          (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = '$(id K2)'))")
check "K2 one completion, done, receipts unchanged (2)" "$([ "$got" = 1/done/2 ] && echo 0 || echo 1)" "$got"

# K2s: same key.
race K2s "$(complete_sql K2s k2s)" "$(complete_sql K2s k2s)"
check "K2s both succeed (replay)" "$(ok_out "$OUT/K2s.a" && ok_out "$OUT/K2s.b" && echo 0 || echo 1)" "$(cat "$OUT/K2s.a" "$OUT/K2s.b")"
got=$(q "SELECT count(*) FROM wardah_internal.mfg_completions_215 WHERE mo_id = '$(id K2s)'")
check "K2s one completion" "$([ "$got" = 1 ] && echo 0 || echo 1)" "$got"

# K3: the post of the last calculation holds; the completion waits and then sees it.
race K3 "$(post_sql K3.f1 k3-f1)" "$(complete_sql K3 k3-done)"
check "K3 post then completion: both succeed" "$(ok_out "$OUT/K3.a" && ok_out "$OUT/K3.b" && echo 0 || echo 1)" "$(cat "$OUT/K3.a" "$OUT/K3.b")"
got=$(q "SELECT concat_ws('/', status, trim_scale(completed_quantity)) FROM public.manufacturing_orders WHERE id = '$(id K3)'")
check "K3 done with 100 units" "$([ "$got" = done/100 ] && echo 0 || echo 1)" "$got"

# K3r: the completion holds; a post of the last calculation with a new key waits, then is refused.
race K3r "$(complete_sql K3r k3r-done)" "$(post_sql K3r.f1 k3r-late)"
check "K3r completion succeeds" "$(ok_out "$OUT/K3r.a" && echo 0 || echo 1)" "$(cat "$OUT/K3r.a")"
check "K3r late post refused" "$(grep -Eq 'STAGE_COST_ALREADY_POSTED|MFG_ORDER_ALREADY_DONE' "$OUT/K3r.b" && echo 0 || echo 1)" "$(cat "$OUT/K3r.b")"
got=$(q "SELECT count(*) FROM wardah_internal.mfg_stage_cost_postings_215 WHERE calc_id = '$(id K3r.f1)'")
check "K3r one posting of the calculation" "$([ "$got" = 1 ] && echo 0 || echo 1)" "$got"

# K4: the approval of the December labor holds; the completion waits, then is refused.
race K4 "SELECT public.rpc_transition_production_entry_206('$ORG', 'input', '$(id K4.inp)', 'approve', NULL)" "$(complete_sql K4 k4-done)" "$CHECKER" "$POSTER"
check "K4 approval succeeds" "$(ok_out "$OUT/K4.a" && echo 0 || echo 1)" "$(cat "$OUT/K4.a")"
check "K4 completion refused MFG_COMPLETE_UNCOSTED_ENTRY" "$(grep -q 'MFG_COMPLETE_UNCOSTED_ENTRY: production_input FORM' "$OUT/K4.b" && echo 0 || echo 1)" "$(cat "$OUT/K4.b")"
got=$(q "SELECT concat_ws('/', (SELECT status FROM public.manufacturing_orders WHERE id = '$(id K4)'),
          (SELECT status FROM wardah_internal.mfg_production_inputs_206 WHERE id = '$(id K4.inp)'),
          (SELECT count(*) FROM wardah_internal.mfg_completions_215 WHERE mo_id = '$(id K4)'))")
check "K4 order in progress, input approved, no completion" "$([ "$got" = in_progress/approved/0 ] && echo 0 || echo 1)" "$got"

# K4r: the completion holds; the December labor (record, submit, approve in one transaction) waits, then is refused or
# listed as a late effect of the done order.
k4r_sql="SELECT (public.rpc_record_production_input_206('$ORG', '$(id K4r)', 20, 'labor_hours', 'run', 50, NULL, now() - interval '20 minutes', now() - interval '10 minutes', NULL, gen_random_uuid()))->>'id' AS iid \\gset
SELECT public.rpc_transition_production_entry_206('$ORG', 'input', :'iid', 'submit', NULL);
SELECT set_config('request.jwt.claim.sub', '$CHECKER', true);
SELECT set_config('request.jwt.claims', '{\"sub\":\"$CHECKER\",\"role\":\"authenticated\"}', true);
SELECT public.rpc_transition_production_entry_206('$ORG', 'input', :'iid', 'approve', NULL)"
race K4r "$(complete_sql K4r k4r-done)" "$k4r_sql" "$POSTER" "$COUNTER"
check "K4r completion succeeds" "$(ok_out "$OUT/K4r.a" && echo 0 || echo 1)" "$(cat "$OUT/K4r.a")"
got=$(q "SELECT concat_ws('/', (SELECT status FROM public.manufacturing_orders WHERE id = '$(id K4r)'),
          (SELECT count(*) FROM wardah_internal.mfg_production_inputs_206 WHERE mo_id = '$(id K4r)' AND status = 'approved' AND costing_period_start >= date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date),
          (SELECT count(*) FROM wardah_internal.mfg_closed_order_late_effects_213 WHERE mo_id = '$(id K4r)' AND status = 'open' AND hours = 50))")
check "K4r the late labor is refused (0/0) or listed open (1/1), never lost" \
  "$(echo "$got" | grep -Eqx 'done/0/0|done/1/1' && echo 0 || echo 1)" "$got $(cat "$OUT/K4r.b")"

# C1: done without completion, row guard disabled in the transaction: the deferred check refuses the real COMMIT.
psql -X -q -At -d "$DB" > "$OUT/C1" 2>&1 <<SQL || true
BEGIN;
ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_guard_215;
UPDATE public.manufacturing_orders SET status = 'done' WHERE id = '$(id D)';
COMMIT;
SQL
check "C1 COMMIT refused MFG_DONE_REQUIRES_COMPLETION_215" "$(grep -q 'MFG_DONE_REQUIRES_COMPLETION_215' "$OUT/C1" && echo 0 || echo 1)" "$(cat "$OUT/C1")"
got=$(q "SELECT (SELECT status FROM public.manufacturing_orders WHERE id = '$(id D)') || '/' ||
          (SELECT tgenabled::text FROM pg_trigger WHERE tgname = 'zz_manufacturing_orders_done_guard_215')")
check "C1 nothing persisted, guard enabled ALWAYS" "$([ "$got" = in_progress/A ] && echo 0 || echo 1)" "$got"

# C2: SQL-U2b at a real COMMIT.
before=$(q "SELECT md5(string_agg(md5(prosrc), ',' ORDER BY oid::regprocedure::text)) FROM pg_proc WHERE proname ~ '^mfg_fg_.*_215$'")
cnt_before=$(q "SELECT concat_ws('/', (SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$ORG'), (SELECT count(*) FROM public.gl_entries WHERE org_id = '$ORG'), (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215))")
psql -X -q -At -d "$DB" > "$OUT/C2" 2>&1 <<SQL || true
BEGIN;
DROP INDEX public.stock_ledger_entries_fg_receipt_215;
DO \$p\$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('wardah_internal.mfg_fg_receipt_write_sle_215(uuid,uuid,uuid,uuid,numeric,numeric,date,text)'::regprocedure);
  n := replace(d, E'  v_res := public.wardah_apply_stock_incoming_value_214(',
    E'  PERFORM public.wardah_apply_stock_incoming_value_214(p_org, p_product, p_warehouse, 1, 0, ''Manufacturing FG Receipt 215'', p_doc, p_number, p_date, NULL::uuid);\n  v_res := public.wardah_apply_stock_incoming_value_214(');
  IF n = d THEN RAISE EXCEPTION 'C2_ANCHOR_WRITER'; END IF;
  EXECUTE n;
  d := pg_get_functiondef('wardah_internal.mfg_fg_receipt_check_215(uuid,uuid,uuid,uuid,uuid,numeric,uuid[],uuid)'::regprocedure);
  n := replace(d, E'  IF v_n <> 1 THEN', E'  IF false THEN');
  IF n = d THEN RAISE EXCEPTION 'C2_ANCHOR_CHECK'; END IF;
  EXECUTE n;
END
\$p\$;
SELECT set_config('request.jwt.claim.sub', '$POSTER', true);
SELECT set_config('request.jwt.claims', '{"sub":"$POSTER","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT 'RPC_RETURNED' FROM public.rpc_post_stage_cost_215('$ORG', '$(id U.f)', 'u-f', NULL);
RESET ROLE;
COMMIT;
SQL
check "C2 the RPC returned (check and index off)" "$(grep -q 'RPC_RETURNED' "$OUT/C2" && echo 0 || echo 1)" "$(cat "$OUT/C2")"
check "C2 COMMIT refused INVENTORY_GL_POSTING_MISSING" "$(grep -q 'INVENTORY_GL_POSTING_MISSING' "$OUT/C2" && echo 0 || echo 1)" "$(cat "$OUT/C2")"
after=$(q "SELECT md5(string_agg(md5(prosrc), ',' ORDER BY oid::regprocedure::text)) FROM pg_proc WHERE proname ~ '^mfg_fg_.*_215$'")
cnt_after=$(q "SELECT concat_ws('/', (SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$ORG'), (SELECT count(*) FROM public.gl_entries WHERE org_id = '$ORG'), (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215))")
idx=$(q "SELECT to_regclass('public.stock_ledger_entries_fg_receipt_215') IS NOT NULL")
check "C2 bodies, index and data as before" "$([ "$before" = "$after" ] && [ "$cnt_before" = "$cnt_after" ] && [ "$idx" = t ] && echo 0 || echo 1)" \
  "$before/$after $cnt_before/$cnt_after idx=$idx"
# ... and the honest posting of the same calculation commits.
{ printf '%s' "$(as_user "$POSTER" u215)$(post_sql U.f u-f); COMMIT;"; } | psql -X -q -At -d "$DB" > "$OUT/C2g" 2>&1
check "C2 GREEN: the same posting commits" "$(ok_out "$OUT/C2g" && echo 0 || echo 1)" "$(cat "$OUT/C2g")"

# C3: TRUNCATE refused.
counts() { q "SELECT concat_ws('/', (SELECT count(*) FROM public.manufacturing_orders), (SELECT count(*) FROM public.stage_costs),
                (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215), (SELECT count(*) FROM wardah_internal.mfg_stage_cost_postings_215))"; }
c0=$(counts)
for t in 'public.manufacturing_orders CASCADE' 'public.stage_costs' 'public.stage_costs CASCADE' \
         'wardah_internal.mfg_fg_receipts_215 CASCADE' 'wardah_internal.mfg_wip_stage_ledger_215'; do
  if psql -X -q -d "$DB" -c "TRUNCATE $t" > "$OUT/C3" 2>&1; then
    check "C3 TRUNCATE $t refused" 1 "succeeded"
  else
    check "C3 TRUNCATE $t refused" 0 ""
  fi
done
check "C3 counts unchanged" "$([ "$(counts)" = "$c0" ] && echo 0 || echo 1)" "$c0 -> $(counts)"

# C4: everything committed: the p2 reconciliation is balanced; stage and FG figures consistent.
today=$(q "SELECT wardah_internal.org_local_date_212('$ORG', now())")
got=$(psql -X -At -d "$DB" <<SQL
BEGIN;
SELECT set_config('request.jwt.claim.sub', '$READER', true) \g /dev/null
SELECT set_config('request.jwt.claims', '{"sub":"$READER","role":"authenticated"}', true) \g /dev/null
SET LOCAL ROLE authenticated;
SELECT (r->>'method') || '/' || (r->>'all_balanced') FROM public.rpc_subledger_gl_reconciliation(
  '$today'::date, '$ORG') r;
COMMIT;
SQL
)
check "C4 committed p2 reconciliation balanced" "$(echo "$got" | grep -qx 'p2/true' && echo 0 || echo 1)" "$got"
got=$(q "SELECT concat_ws('/', count(*) FILTER (WHERE status = 'done'), sum(completed_quantity) FILTER (WHERE status = 'done'))
         FROM public.manufacturing_orders WHERE org_id = '$ORG'")
check "C4 five orders done (K2, K2s, K3, K3r, K4r), 500 units" "$(echo "$got" | grep -Eq '^5/500(\.0+)?$' && echo 0 || echo 1)" "$got"
got=$(q "SELECT count(*) FROM (SELECT r.id FROM wardah_internal.mfg_fg_receipts_215 r
          JOIN public.stock_ledger_entries s ON s.id = r.sle_id
          WHERE s.actual_qty <> r.units OR s.voucher_id <> r.id
             OR (SELECT count(*) FROM public.stock_ledger_entries x WHERE x.voucher_type = 'Manufacturing FG Receipt 215' AND x.voucher_id = r.id) <> 1) z")
check "C4 every receipt has exactly its one matching SLE row" "$([ "$got" = 0 ] && echo 0 || echo 1)" "$got"
got=$(q "SELECT count(*) FROM wardah_internal.inventory_gl_pending_214")
check "C4 no pending row committed" "$([ "$got" = 0 ] && echo 0 || echo 1)" "$got"

if [ "$FAILS" -gt 0 ]; then
  echo "MFG_COMPLETION_215_SESSIONS_FAIL ($FAILS checks)"
  exit 1
fi
echo "MFG_COMPLETION_215_SESSIONS_OK"
