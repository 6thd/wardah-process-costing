#!/usr/bin/env bash
# Migration 211: the first manual and the first automatic issue of the month for the same order and stage, in two
# real sessions, open ONE stage WIP log and write ONE audit row, whichever commits first. The first session holds its
# transaction open (pg_sleep) after its call; the second starts while the first holds the order row and must WAIT
# (not fail, not deadlock), then use the log the first committed.
#
#   C1  manual issue first, automatic issue (production record approval) second
#   C2  automatic issue first, manual issue second
#
# Order K of acceptance_211_fixtures.sql: stage E1 has only a closed log of the previous local month.
# Usage: PGDATABASE=<db through 211> bash acceptance_211_concurrency.sh   (creates and drops two databases from it).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
OUT=$(mktemp -d)
ORG=52110211-0000-0000-0000-0000000000a1
MO=52110211-0000-0000-0000-0000000003a2
STAGE=52110211-0000-0000-0000-0000000000e1
WO=52110211-0000-0000-0000-0000000004a2
WH=52110211-0000-0000-0000-0000000000f1
FILM=52110211-0000-0000-0000-0000000002f1
U_RECORDER=52110211-0000-0000-0000-000000000a03
U_APPROVER=52110211-0000-0000-0000-000000000a04
U_ISSUER=52110211-0000-0000-0000-000000000a06

as_user() { # $1 user id -> SQL prefix acting as that authenticated user inside the transaction
  printf "SET lock_timeout = '20s'; SELECT set_config('request.jwt.claim.sub', '%s', true), set_config('request.jwt.claims', json_build_object('sub', '%s', 'role', 'authenticated')::text, true); SET LOCAL ROLE authenticated;" "$1" "$1"
}

# ---- Fixtures (committed) in a template database: fixtures, then one submitted production record on K.
TPL="${SRC}_c211_tpl"
dropdb --if-exists "$TPL" >/dev/null 2>&1
createdb -T "$SRC" "$TPL"
psql -X -q -v ON_ERROR_STOP=1 -d "$TPL" --single-transaction -f "$HERE/acceptance_211_fixtures.sql" > "$OUT/fixture.out"
psql -X -At -v ON_ERROR_STOP=1 -d "$TPL" > "$OUT/record.out" <<SQL
BEGIN; $(as_user "$U_RECORDER")
SELECT set_config('c.rec', (public.rpc_record_production_206('$ORG', '$MO', 10, '$WO', 100, 0, now() - interval '2 minutes',
  now() - interval '1 minute', 'C211', gen_random_uuid()))->>'id', true);
SELECT public.rpc_transition_production_entry_206('$ORG', 'record', current_setting('c.rec')::uuid, 'submit', NULL);
COMMIT;
SQL
REC=$(psql -X -At -v ON_ERROR_STOP=1 -d "$TPL" -c "SELECT id FROM wardah_internal.mfg_production_records_206 WHERE mo_id = '$MO'")
RES=$(psql -X -At -v ON_ERROR_STOP=1 -d "$TPL" -c "SELECT id FROM public.material_reservations WHERE mo_id = '$MO'")
UOM=$(psql -X -At -v ON_ERROR_STOP=1 -d "$TPL" -c "SELECT base_uom_id FROM public.products WHERE id = '$FILM'")
MS=$(psql -X -At -v ON_ERROR_STOP=1 -d "$TPL" -c "SELECT date_trunc('month', wardah_internal.mfg_issue_local_date_208('$ORG', now()))::date")

manual() { printf "SELECT public.rpc_consume_material_event('%s', '%s', gen_random_uuid(), jsonb_build_array(jsonb_build_object('item_id', '%s', 'reservation_id', '%s', 'warehouse_id', '%s', 'work_order_id', '%s', 'uom_id', '%s', 'quantity', 4, 'consumption_type', 'MANUAL')));" "$MO" "$STAGE" "$FILM" "$RES" "$WH" "$WO" "$UOM"; }
automatic() { printf "SELECT public.rpc_transition_production_entry_206('%s', 'record', '%s', 'approve', 'shift sheet');" "$ORG" "$REC"; }

# pair <case> <first user> <first call> <second user> <second call>
pair() {
  local c=$1 db="${SRC}_c211_$1"
  dropdb --if-exists "$db" >/dev/null 2>&1
  createdb -T "$TPL" "$db"
  ( psql -X -At -v ON_ERROR_STOP=1 -d "$db" > "$OUT/$c.first" 2>&1 <<SQL
BEGIN; $(as_user "$2") $3 SELECT pg_sleep(3); COMMIT;
SQL
  ) &
  local first=$!
  sleep 1
  local t0; t0=$(date +%s)
  psql -X -At -v ON_ERROR_STOP=1 -d "$db" > "$OUT/$c.second" 2>&1 <<SQL || true
BEGIN; $(as_user "$4") $5 COMMIT;
SQL
  local waited=$(( $(date +%s) - t0 ))
  wait "$first" || true
  if grep -Eq 'ERROR|deadlock|40P01|lock timeout|canceling statement' "$OUT/$c.first" "$OUT/$c.second"; then
    echo "$c: a session failed"; cat "$OUT/$c.first" "$OUT/$c.second"; exit 1
  fi
  if [ "$waited" -lt 1 ]; then echo "$c: the second session did not wait ($waited s)"; exit 1; fi
  q() { psql -X -At -v ON_ERROR_STOP=1 -d "$db" -c "$1"; }
  local logs audits manual_log auto_log
  logs=$(q "SELECT count(*) FROM public.stage_wip_log WHERE mo_id = '$MO' AND stage_id = '$STAGE' AND period_start = DATE '$MS'")
  audits=$(q "SELECT count(*) FROM public.audit_logs WHERE action = 'manufacturing.stage_wip.auto_open' AND new_data->>'mo_id' = '$MO'")
  manual_log=$(q "SELECT DISTINCT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = '$MO' AND kind = 'manual'")
  auto_log=$(q "SELECT DISTINCT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = '$MO' AND kind = 'backflush'")
  if [ "$logs" != 1 ] || [ "$audits" != 1 ] || [ -z "$manual_log" ] || [ "$manual_log" != "$auto_log" ]; then
    echo "$c: logs=$logs audits=$audits manual_log=$manual_log auto_log=$auto_log"; cat "$OUT/$c.first" "$OUT/$c.second"; exit 1
  fi
  echo "$c OK (second waited ${waited}s; one log, one audit row, both issues on $manual_log)"
  dropdb "$db"
}

pair C1 "$U_ISSUER" "$(manual)" "$U_APPROVER" "$(automatic)"
pair C2 "$U_APPROVER" "$(automatic)" "$U_ISSUER" "$(manual)"
dropdb "$TPL"
echo MATERIAL_ISSUE_LOCAL_WIP_211_CONCURRENCY_OK
