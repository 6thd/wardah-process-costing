#!/usr/bin/env bash
# Migration 209: concurrency proof (design §8 and §10, "التزامن"). Two real sessions per case; the first holds its
# transaction open (pg_sleep) after its call, the second starts while the first holds its locks and must WAIT (not
# fail, not deadlock), then act on the first session's committed state. Every session runs with lock_timeout = 20s;
# any deadlock / 40P01 / lock-timeout text fails the script.
#
#   K1  calculation approval  <->  production-record approval (206/207) on the same order and period
#       K1a record approval first -> the calculation approval refuses on the changed inputs (units no longer balance;
#           the FILM issue variance is now unclassified); nothing approved.
#       K1b calculation approval first -> the record approval waits and succeeds; the period's next calculation is
#           refused STAGE_COST_LATE_PERIOD_UNDECIDED (an entry approved after the period's approval is group E).
#   K2  period classification (§7.6)  <->  record approval on the same M207 key (A3)
#       K2a record approval first -> the classification of the reviewed pair 40/43 refuses PAIR_CHANGED: 50/43; no row.
#       K2b classification first -> written for 40/43; after the record approval the key stands at 50/43, unclassified.
#   K3  two receivers drawing on the same completed-output layer (R3): stage 2 and stage 3 each take 500 of 800.
#       The second calculation waits, then refuses STAGE_COST_TRANSFER_EXCEEDS_COMPLETED (live lines of the first count).
#   K4  period-variance approval first, calculation approval second -> waits, then approves (sees the variance approved).
#
# Lock order shared by every writer here: 206 shared calendar lock -> 206 order advisory lock -> order row FOR UPDATE
# -> stage WIP log -> 209 rows / 207 keys.
# Usage: PGDATABASE=<db through 209> bash acceptance_209_concurrency.sh   (the database is changed: use a disposable copy).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ORG=52090209-0000-0000-0000-0000000000a1
OUT=$(mktemp -d)

uid() { q "SELECT id FROM public.sc209_conc_users WHERE k = '$1'"; }
as_user() { # $1 user key -> SQL prefix acting as that authenticated user inside the transaction
  local u; u=$(uid "$1")
  printf "SET lock_timeout = '20s'; SELECT set_config('request.jwt.claim.sub', '%s', true), set_config('request.jwt.claims', json_build_object('sub', '%s', 'role', 'authenticated')::text, true); SET LOCAL ROLE authenticated;" "$u" "$u"
}
q() { psql -X -At -v ON_ERROR_STOP=1 -c "$1"; }
id() { q "SELECT id FROM public.sc209_conc_ids WHERE k = '$1'"; }

# The fixtures fix P(0) at the current org month, and the calculations below recompute it from now(). A run that crossed
# the org's local month end would split the two, so a run that starts within 10 minutes of it waits until it has passed.
WAIT=$(q "SELECT CASE WHEN s < 600 THEN ceil(s)::int + 5 ELSE 0 END FROM (SELECT extract(epoch FROM
  ((date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') + interval '1 month') AT TIME ZONE 'Asia/Riyadh') - now()) AS s) x")
if [ "$WAIT" -gt 0 ]; then echo "SC209_CONC waiting ${WAIT}s for the org month to roll over"; sleep "$WAIT"; fi

# ---- Fixtures (committed): the shared fixtures, then six orders in the current org month (P(0)).
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 > "$OUT/fixture.out" ) <<'SQL'
BEGIN;
\ir acceptance_209_fixtures.sql
CREATE FUNCTION pg_temp.e_order(p_k text, p_good numeric, p_ewip numeric, p_issue numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.mo(p_k, 1, '[[10,1,"WC-E1"],[20,2,"WC-E1"],[30,3,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip(p_k, 1, 0);
  PERFORM pg_temp.move(p_k, 'start', NULL, 1, 0, p_good + p_ewip);
  v_r := pg_temp.rec(p_k, 1, 0, p_good, 0, now() - interval '1 hour');
  PERFORM pg_temp.mv(p_k, 1, 0, 'backflush', p_issue, p_issue * 10, v_r);
  PERFORM pg_temp.inp(p_k, 1, 0, 'WC-E1', 'labor_hours', 10, now() - interval '1 hour');
  PERFORM pg_temp.count(p_k, 1, 0, p_ewip, 100, 50);
END
$fn$;
-- K1a, K1b: 50 completed, 50 in WIP, 50 kg issued (no variance); a draft by calc.
SELECT pg_temp.e_order('K1A', 50, 50, 50), pg_temp.e_order('K1B', 50, 50, 50);
SELECT pg_temp.keep('K1A.calc', (pg_temp.calc('K1A draft', 'K1A', 1, 0)->>'id')::uuid);
SELECT pg_temp.keep('K1B.calc', (pg_temp.calc('K1B draft', 'K1B', 1, 0)->>'id')::uuid);
-- K2a, K2b: 40 completed, 43 kg issued: the key stands at 40/43.
SELECT pg_temp.e_order('K2A', 40, 60, 43), pg_temp.e_order('K2B', 40, 60, 43);
-- K3: 800 completed in stage 1 and approved; transfers 1->2 and 1->3 of 500 each, approved; counts 500 at 0%.
SELECT pg_temp.e_order('K3', 800, 200, 800);
SELECT pg_temp.wip('K3', 2, 0), pg_temp.wip('K3', 3, 0);
SELECT pg_temp.keep('K3.c1', (pg_temp.calc('K3 stage 1', 'K3', 1, 0)->>'id')::uuid);
SELECT pg_temp.approve('K3 stage 1 approve', pg_temp.id('K3.c1'));
SELECT pg_temp.move('K3', 'transfer', 1, 2, 0, 500), pg_temp.move('K3', 'transfer', 1, 3, 0, 500);
SELECT pg_temp.count('K3', 2, 0, 500, 0, 0), pg_temp.count('K3', 3, 0, 500, 0, 0);
-- K4: an empty stage with 0.01 SAR of labor (A1), the variance classified, the account mapped.
SELECT pg_temp.mo('K4', 6, '[[10,1,"WC-D4"]]');
SELECT pg_temp.wip('K4', 1, 0);
SELECT pg_temp.inp('K4', 1, 0, 'WC-D4', 'labor_hours', 1, now() - interval '1 hour');
SELECT pg_temp.count('K4', 1, 0, 0, 0, 0);
SELECT pg_temp.keep('K4.calc', (pg_temp.calc('K4 draft', 'K4', 1, 0)->>'id')::uuid);
INSERT INTO public.gl_event_mappings (org_id, event_code, work_center_code, debit_account_code, credit_account_code, description)
VALUES ('52090209-0000-0000-0000-0000000000a1', 'MFG_PERIOD_VARIANCE', NULL, '5901', '1401', 'SC209 conc');
SELECT pg_temp.keep('K4.reason', (pg_temp.sc('admin', 'reason', format('public.rpc_add_stage_period_variance_reason_209(%L, ''T'', ''t'')',
  '52090209-0000-0000-0000-0000000000a1'))->>'id')::uuid);
SELECT pg_temp.keep('K4.var', id) FROM wardah_internal.mfg_stage_period_variances_209 WHERE calc_id = pg_temp.id('K4.calc');
SELECT pg_temp.sc('pvc', 'classify', format('public.rpc_classify_stage_period_variance_209(%L, %L, %L, ''late labor'', gen_random_uuid())',
  '52090209-0000-0000-0000-0000000000a1', pg_temp.id('K4.var'), pg_temp.id('K4.reason')));
CREATE TABLE public.sc209_conc_ids AS SELECT * FROM sc_ids;
CREATE TABLE public.sc209_conc_users AS SELECT k, id FROM sc_users;
COMMIT;
SQL
echo 'SC209_CONC_FIXTURES_OK'

# Submitted production records (206 RPCs), one per case, executed earlier TODAY (org local date, Asia/Riyadh).
# The orders' cost policy is pinned on the local date they were created (204, pin_event mo_created), and 206 refuses an
# execution whose local date is before that pin (MFG_PRODUCTION_EXECUTION_BEFORE_ORDER). A fixed "50 to 40 minutes ago"
# fell on the previous local day for any run between 00:00 and 00:50 Riyadh (#351), and on day 1 of a month also in the
# previous period. So the window starts at the later of (now - 50 min) and local midnight today, and ends halfway to now
# at most 10 minutes later: always today, always in the current period P(0), never in the future. The pins and the 206
# guard are left as they are.
submit_record() { # $1 order key, $2 good
  psql -X -q -At -v ON_ERROR_STOP=1 <<SQL | tail -1
BEGIN; $(as_user counter)
SELECT GREATEST(now() - interval '50 minutes', date_trunc('day', now() AT TIME ZONE 'Asia/Riyadh') AT TIME ZONE 'Asia/Riyadh') AS t_from \gset
SELECT (public.rpc_record_production_206('$ORG', '$(id "$1")', 10, NULL, $2, 0, :'t_from'::timestamptz,
  :'t_from'::timestamptz + LEAST(interval '10 minutes', (now() - :'t_from'::timestamptz) / 2),
  'conc $1', gen_random_uuid()))->>'id' AS id \gset
SELECT public.rpc_transition_production_entry_206('$ORG', 'record', :'id', 'submit', NULL);
COMMIT;
SELECT :'id';
SQL
}
R_K1A=$(submit_record K1A 10); R_K1B=$(submit_record K1B 10); R_K2A=$(submit_record K2A 10); R_K2B=$(submit_record K2B 10)

approve_record_sql() { printf "BEGIN; %s SELECT public.rpc_transition_production_entry_206('%s', 'record', '%s', 'approve', 'shift sheet'); " "$(as_user checker)" "$ORG" "$1"; }
approve_calc_sql() { printf "BEGIN; %s SELECT public.rpc_approve_stage_cost_209('%s', '%s', gen_random_uuid()); " "$(as_user "${2:-appr}")" "$ORG" "$1"; }
calc_sql() { # $1 order key, $2 stage number
  printf "BEGIN; %s SELECT public.rpc_calculate_stage_cost_209('%s', '%s', '52090209-0000-0000-0000-0000000000e%s', date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date, gen_random_uuid()); " \
    "$(as_user calc)" "$ORG" "$(id "$1")" "$2"
}
classify_sql() { # $1 order key, $2 expected, $3 net
  printf "BEGIN; %s SELECT public.rpc_classify_issue_variance_period_209('%s', '%s', '52090209-0000-0000-0000-0000000000e1', '52090209-0000-0000-0000-0000000002f1', date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date, %s, %s, '%s', NULL, gen_random_uuid()); " \
    "$(as_user mvc)" "$ORG" "$(id "$1")" "$2" "$3" "$(q "SELECT id FROM wardah_internal.mfg_issue_variance_reasons_207 WHERE org_id = '$ORG' AND code = 'TEST-SURPLUS'")"
}
c7() { # $1 order key -> expected/net:state at the end of the current period
  q "SELECT string_agg(format('%s/%s:%s', trim_scale(x.expected), trim_scale(x.net), x.state), ',') FROM wardah_internal.mfg_sc_issue_period_209('$ORG', '$(id "$1")', '52090209-0000-0000-0000-0000000000e1', date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date) x"
}
calc_state() { q "SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = '$1'"; }
status_of() { q "SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = '$1'"; }

# run_pair LABEL FIRST_SQL SECOND_SQL EXPECT_SECOND(OK|<text in the error>)  (the 207 harness)
run_pair() {
  local label=$1 first=$2 second=$3 expect=$4 a_rc b_rc t0 t1 waited probe
  ( PGAPPNAME="sc209-$label-first" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.first" 2>&1 <<SQL
$first
SELECT pg_sleep(3);
COMMIT;
SQL
  ) &
  local A=$!
  sleep 1
  t0=$(date +%s.%N)
  ( set +e; PGAPPNAME="sc209-$label-second" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.second" 2>&1 <<SQL
$second
COMMIT;
SQL
    echo $? > "$OUT/$label.second.rc"; date +%s.%N > "$OUT/$label.second.t1" ) &
  local B=$!
  sleep 1
  probe=$(q "SELECT COALESCE(string_agg(DISTINCT a.wait_event_type || ':' || COALESCE(l.locktype, '?'), ','), 'none')
             FROM pg_stat_activity a LEFT JOIN pg_locks l ON l.pid = a.pid AND NOT l.granted
             WHERE a.application_name = 'sc209-$label-second' AND a.wait_event_type = 'Lock'")
  set +e
  wait $A; a_rc=$?
  wait $B
  set -e
  b_rc=$(cat "$OUT/$label.second.rc"); t1=$(cat "$OUT/$label.second.t1")
  waited=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
  if grep -qiE 'deadlock|40P01|lock timeout|55P03' "$OUT/$label.first" "$OUT/$label.second"; then
    cat "$OUT/$label.first" "$OUT/$label.second"; echo "SC209_CONC_${label}_DEADLOCK_OR_TIMEOUT"; exit 1
  fi
  [ "$a_rc" -eq 0 ] || { cat "$OUT/$label.first"; echo "SC209_CONC_${label}_FIRST_FAILED"; exit 1; }
  [ "$probe" != "none" ] || { cat "$OUT/$label.first" "$OUT/$label.second"; echo "SC209_CONC_${label}_SECOND_DID_NOT_WAIT"; exit 1; }
  awk -v w="$waited" 'BEGIN { exit !(w >= 1.5) }' || { echo "SC209_CONC_${label}_SECOND_TOO_FAST ($waited s)"; exit 1; }
  if [ "$expect" = OK ]; then
    [ "$b_rc" -eq 0 ] || { cat "$OUT/$label.second"; echo "SC209_CONC_${label}_SECOND_FAILED"; exit 1; }
  else
    if [ "$b_rc" -eq 0 ] || ! grep -qF "$expect" "$OUT/$label.second"; then
      cat "$OUT/$label.second"; echo "SC209_CONC_${label}_EXPECTED_$expect"; exit 1
    fi
  fi
  echo "SC209_CONC_${label}_PAIR_OK (second waited ${waited} s on $probe)"
}
expect_eq() { [ "$2" = "$3" ] || { echo "SC209_CONC_MISMATCH [$1]: expected $3 got $2"; exit 1; }; }

# ---- K1a: record approval first; the calculation approval refuses on the inputs it now sees.
run_pair K1a "$(approve_record_sql "$R_K1A")" "$(approve_calc_sql "$(id K1A.calc)")" 'STAGE_COST_UNITS_UNBALANCED | STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED: FILM'
expect_eq 'K1a record' "$(status_of "$R_K1A")" approved
expect_eq 'K1a calc not approved' "$(calc_state "$(id K1A.calc)")" calculated
# ---- K1b: calculation approval first; the record approval waits and succeeds; the period is then group E.
run_pair K1b "$(approve_calc_sql "$(id K1B.calc)")" "$(approve_record_sql "$R_K1B")" OK
expect_eq 'K1b calc approved' "$(calc_state "$(id K1B.calc)")" approved
set +e; psql -X -q -v ON_ERROR_STOP=1 -c "$(calc_sql K1B 1) COMMIT;" > "$OUT/K1b.recalc" 2>&1; rc=$?; set -e
{ [ $rc -ne 0 ] && grep -q STAGE_COST_LATE_PERIOD_UNDECIDED "$OUT/K1b.recalc"; } || { cat "$OUT/K1b.recalc"; echo 'SC209_CONC_K1b_EXPECTED_LATE'; exit 1; }
expect_eq 'K1b calc kept' "$(calc_state "$(id K1B.calc)")" approved
echo 'SC209_CONC_K1_OK (calculation approval <-> production-record approval, both orders)'

# ---- K2a: record approval first; the classification of the stale pair writes nothing.
expect_eq 'K2a before' "$(c7 K2A)" '40/43:unclassified'
run_pair K2a "$(approve_record_sql "$R_K2A")" "$(classify_sql K2A 40 43)" 'STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED: 50/43'
expect_eq 'K2a no row' "$(q "SELECT count(*) FROM wardah_internal.mfg_issue_period_classifications_209 c JOIN wardah_internal.mfg_issue_keys_207 k ON k.id = c.key_id WHERE k.mo_id = '$(id K2A)'")" 0
expect_eq 'K2a after' "$(c7 K2A)" '50/43:unclassified'
# ---- K2b: classification first, then the record approval: the classified pair no longer stands.
run_pair K2b "$(classify_sql K2B 40 43)" "$(approve_record_sql "$R_K2B")" OK
expect_eq 'K2b row for 40/43' "$(q "SELECT string_agg(trim_scale(c.expected_qty) || '/' || trim_scale(c.net_qty), ',') FROM wardah_internal.mfg_issue_period_classifications_209 c JOIN wardah_internal.mfg_issue_keys_207 k ON k.id = c.key_id WHERE k.mo_id = '$(id K2B)'")" '40/43'
expect_eq 'K2b after' "$(c7 K2B)" '50/43:unclassified'
echo 'SC209_CONC_K2_OK (period classification <-> record approval on the same key, both orders)'

# ---- K3: two receivers of the same layer; the second waits, then cannot overdraw.
run_pair K3a "$(calc_sql K3 2)" "$(calc_sql K3 3)" 'STAGE_COST_TRANSFER_EXCEEDS_COMPLETED'
expect_eq 'K3a drawn' "$(q "SELECT sum(units) FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE source_calc_id = '$(id K3.c1)'")" 500
echo 'SC209_CONC_K3_OK (two receivers on one layer: no overdraw)'

# ---- K4: period-variance approval first, calculation approval second.
run_pair K4 "BEGIN; $(as_user pva) SELECT public.rpc_approve_stage_period_variance_209('$ORG', '$(id K4.var)', 0.01, gen_random_uuid()); " \
            "$(approve_calc_sql "$(id K4.calc)")" OK
expect_eq 'K4 calc approved' "$(calc_state "$(id K4.calc)")" approved
echo 'SC209_CONC_K4_OK (variance approval <-> calculation approval)'
echo 'STAGE_COST_ENGINE_209_CONCURRENCY_OK'
