#!/usr/bin/env bash
# Migration 213: concurrency proof with two real sessions on PostgreSQL 17 (design §4.9, §8 items 7, 17, 19 and 21).
# The first session holds its transaction open (pg_sleep) after its call; the second starts while the first holds its
# locks and must WAIT (proved from pg_locks / pg_stat_activity, and by its elapsed time), then act on the first
# session's committed state. Every session runs with lock_timeout = 20s; any deadlock / 40P01 / lock-timeout text fails.
#
#   M3   (item 17, R3)  two reconciliations of 150 against 200 of November's ending WIP, approved concurrently, in both
#        orders (one order per key): the second waits on the 206 order lock, then refuses CAP_EXCEEDED; 150 held.
#   P1   (item 21, design §4.4.4 table, verbatim)
#        P1a record approval, then its rejection     -> rejection waits, refused MFG_PRODUCTION_STATUS_INVALID; 150 held
#        P1b rejection, then the record approval     -> approval waits, refused MFG_PRODUCTION_STATUS_INVALID; 0 held
#        P1c record approval, then its withdrawal    -> withdrawal waits, refused MFG_PRODUCTION_STATUS_INVALID; 150 held
#        P1d withdrawal, then the record approval    -> approval waits, refused MFG_PRODUCTION_STATUS_INVALID; 0 held
#        P1e rejection of A, then approval of a reconciliation of 100 for B -> waits, approved; 100 held
#        P1f approval of B's reconciliation before A's rejection -> CAP_EXCEEDED, stays recorded; after it, approved
#        Never a reconciliation both consumed and released.
#   E17  (item 7, E1-7)  a late input's approval and the approval of its month's calculation, both orders: the input is
#        in November and November is not approved on the old inputs, or November is approved without it and the input
#        is in December. No third state.
#   REF  (item 19, P2)  two orders record a move with the same reference at once: one succeeds, the other waits on the
#        organization-wide index and is refused MFG_MOVE_SOURCE_REF_DUPLICATE (both orders of commit).
#
# Usage: PGDATABASE=<db through 213> bash acceptance_213_concurrency.sh   (the database is changed: use a disposable copy).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ORG=52090209-0000-0000-0000-0000000000a1
OUT=$(mktemp -d)

q() { psql -X -At -v ON_ERROR_STOP=1 -c "$1"; }
uid() { q "SELECT id FROM public.lc213_conc_users WHERE k = '$1'"; }
id() { q "SELECT id FROM public.lc213_conc_ids WHERE k = '$1'"; }
as_user() { # $1 user key -> SQL prefix acting as that authenticated user inside the transaction
  local u; u=$(uid "$1")
  printf "SET lock_timeout = '20s'; SELECT set_config('request.jwt.claim.sub', '%s', true), set_config('request.jwt.claims', json_build_object('sub', '%s', 'role', 'authenticated')::text, true); SET LOCAL ROLE authenticated;" "$u" "$u"
}

# ---- Fixtures (committed): the 209 fixtures, the 213 keys, and one order per case with November = P(1) approved.
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 > "$OUT/fixture.out" ) <<'SQL'
BEGIN;
\ir acceptance_209_fixtures.sql
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES
  ('52090209-0000-0000-0000-0000000000ca', '52090209-0000-0000-0000-0000000000a1', 'LC213 late approver', 'معتمد التسويات', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.late_quantity.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve'),
  ('52090209-0000-0000-0000-0000000000ca', 'manufacturing.late_quantity.approve')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT id, '52090209-0000-0000-0000-0000000000ca', '52090209-0000-0000-0000-0000000000a1' FROM sc_users WHERE k = 'pva';
-- 209 moves go through the 213 entry point (P2).
CREATE OR REPLACE FUNCTION pg_temp.move(p_mo text, p_kind text, p_from integer, p_to integer, p_n integer, p_units numeric,
                                        p_approve boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'move', format(
    'public.rpc_record_stage_move_213(%L, %L, %L, %L, %L, %L, %s, %L, %L, NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
    pg_temp.st(p_to), pg_temp.p(p_n), p_units, pg_temp.p(p_n), 'AUTO-' || gen_random_uuid()));
  IF p_approve THEN
    PERFORM pg_temp.sc('checker', 'move approve', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
      '52090209-0000-0000-0000-0000000000a1', v->>'id'));
  END IF;
  RETURN (v->>'id')::uuid;
END
$fn$;
CREATE FUNCTION pg_temp.srec(p_k text, p_mo text, p_good numeric) RETURNS uuid LANGUAGE sql AS $fn$
  WITH r AS (
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, 0,
         (pg_temp.p(1) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(1) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(1), pg_temp.p(1),
         0, false, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') RETURNING id)
  SELECT pg_temp.keep(p_k, r.id) FROM r $fn$;
CREATE FUNCTION pg_temp.recon(p_k text, p_record text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT pg_temp.keep(p_k, (pg_temp.sc('counter', 'recon ' || p_k, format('public.rpc_record_late_qty_reconciliation_213(%L, %L, ''conc'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_record)))->>'id')::uuid) $fn$;
CREATE FUNCTION pg_temp.rapprove(p_k text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc('pva', 'approve ' || p_k, format('public.rpc_decide_late_qty_reconciliation_213(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_k))) $fn$;
-- An order with November approved: 1,000 started, 800 complete, 200 in WIP.
CREATE FUNCTION pg_temp.nov(p_k text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM pg_temp.mo(p_k, 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip(p_k, 1, 1);
  PERFORM pg_temp.wip(p_k, 1, 0);
  PERFORM pg_temp.move(p_k, 'start', NULL, 1, 1, 1000);
  PERFORM pg_temp.rec(p_k, 1, 1, 800, 0, now() - interval '1 hour');
  PERFORM pg_temp.count(p_k, 1, 1, 200, 100, 50);
  PERFORM pg_temp.approve(p_k || ' Nov', (pg_temp.calc(p_k || ' Nov', p_k, 1, 1)->>'id')::uuid);
END
$fn$;
DO $fx$
DECLARE v_k text; v_id uuid;
BEGIN
  -- M3: QA and QB (150 each) recorded on M3X and on M3Y.
  FOREACH v_k IN ARRAY ARRAY['M3X', 'M3Y'] LOOP
    PERFORM pg_temp.nov(v_k);
    PERFORM pg_temp.srec(v_k || '.RA', v_k, 150);
    PERFORM pg_temp.srec(v_k || '.RB', v_k, 150);
    PERFORM pg_temp.recon(v_k || '.QA', v_k || '.RA');
    PERFORM pg_temp.recon(v_k || '.QB', v_k || '.RB');
  END LOOP;
  -- P1a-P1d: RA (150) with an approved reconciliation QA, on four orders.
  FOREACH v_k IN ARRAY ARRAY['P1A', 'P1B', 'P1C', 'P1D'] LOOP
    PERFORM pg_temp.nov(v_k);
    PERFORM pg_temp.srec(v_k || '.RA', v_k, 150);
    PERFORM pg_temp.recon(v_k || '.QA', v_k || '.RA');
    PERFORM pg_temp.rapprove(v_k || '.QA');
  END LOOP;
  -- P1e, P1f: RA (150, QA approved) and RB (100, QB recorded only when it fits: recorded after RA's release in P1f).
  FOREACH v_k IN ARRAY ARRAY['P1E', 'P1F'] LOOP
    PERFORM pg_temp.nov(v_k);
    PERFORM pg_temp.srec(v_k || '.RA', v_k, 150);
    PERFORM pg_temp.srec(v_k || '.RB', v_k, 100);
    PERFORM pg_temp.recon(v_k || '.QB', v_k || '.RB');
    PERFORM pg_temp.recon(v_k || '.QA', v_k || '.RA');
    PERFORM pg_temp.rapprove(v_k || '.QA');
  END LOOP;
  -- E1-7: November calculated (not approved) and a submitted November labor input, on two orders.
  FOREACH v_k IN ARRAY ARRAY['E7X', 'E7Y'] LOOP
    PERFORM pg_temp.mo(v_k, 1, '[[10,1,"WC-E1"]]');
    PERFORM pg_temp.wip(v_k, 1, 1);
    PERFORM pg_temp.wip(v_k, 1, 0);
    PERFORM pg_temp.move(v_k, 'start', NULL, 1, 1, 1000);
    PERFORM pg_temp.rec(v_k, 1, 1, 800, 0, now() - interval '1 hour');
    PERFORM pg_temp.count(v_k, 1, 1, 200, 100, 50);
    PERFORM pg_temp.keep(v_k || '.calc', (pg_temp.calc(v_k || ' Nov', v_k, 1, 1)->>'id')::uuid);
    WITH i AS (
      INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
        input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
        late_by_days, is_late, status, recorded_by, submitted_at, idempotency_key)
      SELECT o.org_id, pg_temp.id(v_k), o.snapshot_id, o.operation_sequence, o.stage_id, pg_temp.wc('WC-M3'), 'labor_hours', 'run', 60,
             (pg_temp.p(1) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(1) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
             (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(1), pg_temp.p(1),
             0, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
      FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id(v_k || '.sn') RETURNING id)
    SELECT pg_temp.keep(v_k || '.inp', i.id) INTO STRICT v_id FROM i;
  END LOOP;
  -- REF: two orders with a December log each.
  FOREACH v_k IN ARRAY ARRAY['RF1', 'RF2'] LOOP
    PERFORM pg_temp.mo(v_k, 1, '[[10,1,"WC-E1"]]');
    PERFORM pg_temp.wip(v_k, 1, 0);
  END LOOP;
END
$fx$;
CREATE TABLE public.lc213_conc_ids AS SELECT * FROM sc_ids;
CREATE TABLE public.lc213_conc_users AS SELECT k, id FROM sc_users;
CREATE TABLE public.lc213_conc_base AS SELECT date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date AS dec,
  (date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') - interval '1 month')::date AS nov;
COMMIT;
SQL
echo 'LC213_CONC_FIXTURES_OK'
DEC=$(q "SELECT dec FROM public.lc213_conc_base"); NOV=$(q "SELECT nov FROM public.lc213_conc_base")

tr_sql() { # $1 user, $2 kind, $3 entry id, $4 action, $5 reason
  printf "BEGIN; %s SELECT public.rpc_transition_production_entry_206('%s', '%s', '%s', '%s', %s); " "$(as_user "$1")" "$ORG" "$2" "$3" "$4" "${5:-NULL}"
}
rdec_sql() { printf "BEGIN; %s SELECT public.rpc_decide_late_qty_reconciliation_213('%s', '%s', 'approve', NULL); " "$(as_user pva)" "$ORG" "$1"; }
calc_approve_sql() { printf "BEGIN; %s SELECT public.rpc_approve_stage_cost_209('%s', '%s', gen_random_uuid()); " "$(as_user appr)" "$ORG" "$1"; }
move_sql() { # $1 order key, $2 reference, $3 units (a different count per case keeps the look-alike warning out of the race)
  printf "BEGIN; %s SELECT public.rpc_record_stage_move_213('%s', '%s', 'start', NULL, '52090209-0000-0000-0000-0000000000e1', '%s', %s, '%s', '%s', NULL, NULL, gen_random_uuid()); " \
    "$(as_user counter)" "$ORG" "$(id "$1")" "$DEC" "$3" "$DEC" "$2"
}
held() { # units held by the live reconciliations of an order
  q "SELECT COALESCE(sum(units), 0) FROM wardah_internal.mfg_late_qty_reconciliations_213 x WHERE x.mo_id = '$(id "$1")' AND x.status = 'approved'
     AND (x.consumed_at IS NOT NULL OR NOT wardah_internal.mfg_costing_frozen_213(x.mo_id, x.stage_id, x.target_period_start))"
}
rstate() { q "SELECT status || CASE WHEN consumed_at IS NOT NULL THEN '+consumed' ELSE '' END FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE id = '$1'"; }
row206() { q "SELECT status || '/' || COALESCE(costing_period_start::text, '-') FROM wardah_internal.mfg_production_records_206 WHERE id = '$1'
              UNION ALL SELECT status || '/' || COALESCE(costing_period_start::text, '-') FROM wardah_internal.mfg_production_inputs_206 WHERE id = '$1'"; }
calc_state() { q "SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = '$1'"; }
expect_eq() { [ "$2" = "$3" ] || { echo "LC213_CONC_MISMATCH [$1]: expected $3 got $2"; exit 1; }; }

# run_pair LABEL FIRST_SQL SECOND_SQL EXPECT_SECOND(OK|<text in the error>)  (the 207/209 harness)
run_pair() {
  local label=$1 first=$2 second=$3 expect=$4 a_rc b_rc t0 t1 waited probe
  ( PGAPPNAME="lc213-$label-first" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.first" 2>&1 <<SQL
$first
SELECT pg_sleep(3);
COMMIT;
SQL
  ) &
  local A=$!
  sleep 1
  t0=$(date +%s.%N)
  ( set +e; PGAPPNAME="lc213-$label-second" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.second" 2>&1 <<SQL
$second
COMMIT;
SQL
    echo $? > "$OUT/$label.second.rc"; date +%s.%N > "$OUT/$label.second.t1" ) &
  local B=$!
  sleep 1
  probe=$(q "SELECT COALESCE(string_agg(DISTINCT a.wait_event_type || ':' || COALESCE(l.locktype, '?'), ','), 'none')
             FROM pg_stat_activity a LEFT JOIN pg_locks l ON l.pid = a.pid AND NOT l.granted
             WHERE a.application_name = 'lc213-$label-second' AND a.wait_event_type = 'Lock'")
  set +e
  wait $A; a_rc=$?
  wait $B
  set -e
  b_rc=$(cat "$OUT/$label.second.rc"); t1=$(cat "$OUT/$label.second.t1")
  waited=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
  if grep -qiE 'deadlock|40P01|lock timeout|55P03' "$OUT/$label.first" "$OUT/$label.second"; then
    cat "$OUT/$label.first" "$OUT/$label.second"; echo "LC213_CONC_${label}_DEADLOCK_OR_TIMEOUT"; exit 1
  fi
  [ "$a_rc" -eq 0 ] || { cat "$OUT/$label.first"; echo "LC213_CONC_${label}_FIRST_FAILED"; exit 1; }
  [ "$probe" != "none" ] || { cat "$OUT/$label.first" "$OUT/$label.second"; echo "LC213_CONC_${label}_SECOND_DID_NOT_WAIT"; exit 1; }
  awk -v w="$waited" 'BEGIN { exit !(w >= 1.5) }' || { echo "LC213_CONC_${label}_SECOND_TOO_FAST ($waited s)"; exit 1; }
  if [ "$expect" = OK ]; then
    [ "$b_rc" -eq 0 ] || { cat "$OUT/$label.second"; echo "LC213_CONC_${label}_SECOND_FAILED"; exit 1; }
  else
    if [ "$b_rc" -eq 0 ] || ! grep -qF "$expect" "$OUT/$label.second"; then
      cat "$OUT/$label.second"; echo "LC213_CONC_${label}_EXPECTED_$expect"; exit 1
    fi
  fi
  echo "LC213_CONC_${label}_PAIR_OK (second waited ${waited} s on $probe)"
}

# ---- M3 (item 17): 150 + 150 against 200, both orders.
run_pair M3x "$(rdec_sql "$(id M3X.QA)")" "$(rdec_sql "$(id M3X.QB)")" "MFG_LATE_RECONCILIATION_CAP_EXCEEDED: $NOV"
expect_eq 'M3x QA' "$(rstate "$(id M3X.QA)")" approved
expect_eq 'M3x QB' "$(rstate "$(id M3X.QB)")" recorded
expect_eq 'M3x held' "$(held M3X)" 150
run_pair M3y "$(rdec_sql "$(id M3Y.QB)")" "$(rdec_sql "$(id M3Y.QA)")" "MFG_LATE_RECONCILIATION_CAP_EXCEEDED: $NOV"
expect_eq 'M3y QB' "$(rstate "$(id M3Y.QB)")" approved
expect_eq 'M3y QA' "$(rstate "$(id M3Y.QA)")" recorded
expect_eq 'M3y held' "$(held M3Y)" 150
echo 'LC213_CONC_M3_OK (two approvals against one ending WIP, both orders: never above 200)'

# ---- P1 (item 21): the design §4.4.4 table.
run_pair P1a "$(tr_sql checker record "$(id P1A.RA)" approve)" "$(tr_sql checker record "$(id P1A.RA)" reject "'not produced'")" \
  'MFG_PRODUCTION_STATUS_INVALID: approved'
expect_eq 'P1a QA' "$(rstate "$(id P1A.QA)")" approved+consumed
expect_eq 'P1a RA' "$(row206 "$(id P1A.RA)")" "approved/$DEC"
expect_eq 'P1a held' "$(held P1A)" 150
run_pair P1b "$(tr_sql checker record "$(id P1B.RA)" reject "'not produced'")" "$(tr_sql checker record "$(id P1B.RA)" approve)" \
  'MFG_PRODUCTION_STATUS_INVALID: rejected'
expect_eq 'P1b QA' "$(rstate "$(id P1B.QA)")" released
expect_eq 'P1b held' "$(held P1B)" 0
run_pair P1c "$(tr_sql checker record "$(id P1C.RA)" approve)" "$(tr_sql counter record "$(id P1C.RA)" withdraw "'entered twice'")" \
  'MFG_PRODUCTION_STATUS_INVALID: approved'
expect_eq 'P1c QA' "$(rstate "$(id P1C.QA)")" approved+consumed
expect_eq 'P1c held' "$(held P1C)" 150
run_pair P1d "$(tr_sql counter record "$(id P1D.RA)" withdraw "'entered twice'")" "$(tr_sql checker record "$(id P1D.RA)" approve)" \
  'MFG_PRODUCTION_STATUS_INVALID: withdrawn'
expect_eq 'P1d QA' "$(rstate "$(id P1D.QA)")" released
expect_eq 'P1d held' "$(held P1D)" 0
run_pair P1e "$(tr_sql checker record "$(id P1E.RA)" reject "'not produced'")" "$(rdec_sql "$(id P1E.QB)")" OK
expect_eq 'P1e QA' "$(rstate "$(id P1E.QA)")" released
expect_eq 'P1e QB' "$(rstate "$(id P1E.QB)")" approved
expect_eq 'P1e held' "$(held P1E)" 100
echo 'LC213_CONC_P1e_STATE_OK (A released, B approved, 100 held)'
set +e; psql -X -q -v ON_ERROR_STOP=1 -c "$(rdec_sql "$(id P1F.QB)") COMMIT;" > "$OUT/P1f.1" 2>&1; rc=$?; set -e
{ [ $rc -ne 0 ] && grep -q "MFG_LATE_RECONCILIATION_CAP_EXCEEDED: $NOV" "$OUT/P1f.1"; } || { cat "$OUT/P1f.1"; echo 'LC213_CONC_P1f_EXPECTED_CAP'; exit 1; }
expect_eq 'P1f QB recorded' "$(rstate "$(id P1F.QB)")" recorded
psql -X -q -v ON_ERROR_STOP=1 -c "$(tr_sql checker record "$(id P1F.RA)" reject "'not produced'") COMMIT;" > /dev/null
psql -X -q -v ON_ERROR_STOP=1 -c "$(rdec_sql "$(id P1F.QB)") COMMIT;" > /dev/null
expect_eq 'P1f QB approved' "$(rstate "$(id P1F.QB)")" approved
expect_eq 'P1f held' "$(held P1F)" 100
expect_eq 'never consumed and released' "$(q "SELECT count(*) FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE consumed_at IS NOT NULL AND status = 'released'")" 0
echo 'LC213_CONC_P1_OK (approve <-> reject, approve <-> withdraw, reject A <-> approve B: the design table, no third state)'

# ---- E1-7 (item 7): the late input and its month's calculation, both orders.
run_pair E7x "$(tr_sql checker input "$(id E7X.inp)" approve)" "$(calc_approve_sql "$(id E7X.calc)")" 'STAGE_COST_DEPENDENCY_STALE'
expect_eq 'E7x input in November' "$(row206 "$(id E7X.inp)")" "approved/$NOV"
expect_eq 'E7x calculation not approved' "$(calc_state "$(id E7X.calc)")" calculated
run_pair E7y "$(calc_approve_sql "$(id E7Y.calc)")" "$(tr_sql checker input "$(id E7Y.inp)" approve)" OK
expect_eq 'E7y calculation approved' "$(calc_state "$(id E7Y.calc)")" approved
expect_eq 'E7y input routed to December' "$(row206 "$(id E7Y.inp)")" "approved/$DEC"
expect_eq 'E7 no third state' "$(q "SELECT count(*) FROM wardah_internal.mfg_production_inputs_206 i
  WHERE i.id IN ('$(id E7X.inp)', '$(id E7Y.inp)') AND i.costing_period_start = '$NOV'
    AND wardah_internal.mfg_costing_frozen_213(i.mo_id, i.stage_id, '$NOV')
    AND EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.mo_id = i.mo_id AND c.period_start = '$NOV' AND c.state = 'approved'
                    AND c.approved_at < i.decided_at)")" 0
echo 'LC213_CONC_E17_OK (late input <-> its month approval, both orders: two outcomes only)'

# ---- REF (item 19): two orders, one reference, at once.
run_pair REFa "$(move_sql RF1 'GRN-77' 5)" "$(move_sql RF2 'grn-77 ' 5)" 'MFG_MOVE_SOURCE_REF_DUPLICATE: grn-77'
run_pair REFb "$(move_sql RF2 'GRN-78' 6)" "$(move_sql RF1 'GRN-78' 6)" 'MFG_MOVE_SOURCE_REF_DUPLICATE: GRN-78'
expect_eq 'REF one row per reference' "$(q "SELECT string_agg(upper(btrim(source_ref)) || '=' || n, ',' ORDER BY 1) FROM (SELECT source_ref, count(*) OVER (PARTITION BY upper(btrim(source_ref))) n
  FROM wardah_internal.mfg_stage_moves_209 WHERE upper(btrim(source_ref)) IN ('GRN-77', 'GRN-78')) x")" 'GRN-77=1,GRN-78=1'
echo 'LC213_CONC_REF_OK (same reference on two orders at once: one move)'
echo 'LATE_COSTING_PERIOD_213_CONCURRENCY_OK'
