#!/usr/bin/env bash
# Migration 207: lock-order proof for the owner's ج4 condition (2026-11-30). Two real sessions, each case
# in both start orders. The first session holds its transaction open (pg_sleep) after its call; the second
# starts while the first holds its locks, must WAIT (not fail, not deadlock), and must then act on the
# first session's committed state.
#
#   C1  production-record approval (M207 backflush)  <->  work-order status update
#       (rpc_manage_material_issue_setup 'set_work_order_status', which fires the work-order triggers
#       zz_issue_maintenance_version and trigger_work_order_load_update -> update_work_center_load)
#       C1a approval first, status update second; C1b status update (ON_HOLD -> IN_PROGRESS) first,
#       approval second -> issues; C1c status update (IN_PROGRESS -> ON_HOLD) first, approval second ->
#       refuses on the status it waited for (WORK_ORDER_NOT_ELIGIBLE_FOR_MATERIAL_ISSUE), nothing written.
#   C2  approval (M207)  <->  manual issue (M192 rpc_consume_material_event) on the same material key
#       C2a approval first; C2b manual issue first -> the approval issues only expected - net.
#   C3  two approvals on the same key, in both orders -> net = expected after each pair.
#
# The unified order is: [206 advisory locks, approval only] -> manufacturing order row FOR UPDATE ->
# work-order policy / work orders -> open stage WIP -> 207 material keys -> reservations -> products -> bins.
# Every client-reachable writer of work_orders (only rpc_manage_material_issue_setup after the G9
# containment) and M192 take the order row first, so no cycle is possible; this script shows it live.
# Every session runs with lock_timeout = 20s; any 40P01 / deadlock text fails the script.
# Usage: PGDATABASE=<db through 207> bash acceptance_207_concurrency.sh   (the database is changed:
# use a disposable copy).
set -Eeuo pipefail

ORG=52070207-0000-0000-0000-0000000c00a1
MO=52070207-0000-0000-0000-0000000c03a1
WO=52070207-0000-0000-0000-0000000c04a1
STAGE=52070207-0000-0000-0000-0000000c00e1
WH=52070207-0000-0000-0000-0000000c00f1
FILM=52070207-0000-0000-0000-0000000c02f1
PLANNER=52070207-0000-0000-0000-0000000c0a01
SNAPAPPR=52070207-0000-0000-0000-0000000c0a02
RECORDER=52070207-0000-0000-0000-0000000c0a03
APPROVER=52070207-0000-0000-0000-0000000c0a04
ISSUER=52070207-0000-0000-0000-0000000c0a05
SETUP=52070207-0000-0000-0000-0000000c0a06
SETTINGS=52070207-0000-0000-0000-0000000c0a07
OUT=$(mktemp -d)

as_user() { # $1 user id -> SQL prefix that acts as that authenticated user inside the transaction
  printf "SET lock_timeout = '20s'; SELECT set_config('request.jwt.claim.sub', '%s', true), set_config('request.jwt.claims', json_build_object('sub', '%s', 'role', 'authenticated')::text, true); SET LOCAL ROLE authenticated;" "$1" "$1"
}
q() { psql -X -At -v ON_ERROR_STOP=1 -c "$1"; }

psql -X -q -v ON_ERROR_STOP=1 > "$OUT/fixture.out" <<SQL
INSERT INTO public.organizations (id, name, code, timezone) VALUES ('$ORG', 'PR207 conc', 'PR207-C', 'Asia/Riyadh');
INSERT INTO auth.users (id, email)
SELECT u, 'u' || n || '@pr207c.example.test'
FROM unnest(ARRAY['$PLANNER','$SNAPAPPR','$RECORDER','$APPROVER','$ISSUER','$SETUP','$SETTINGS']::uuid[]) WITH ORDINALITY x(u, n);
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT u, '$ORG', 'user', true, false
FROM unnest(ARRAY['$PLANNER','$SNAPAPPR','$RECORDER','$APPROVER','$ISSUER','$SETUP','$SETTINGS']::uuid[]) u;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52070207-0000-0000-0000-0000000c00c' || n)::uuid, '$ORG', 'PR207C r' || n, 'د' || n, true FROM generate_series(1, 7) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52070207-0000-0000-0000-0000000c00c1', 'manufacturing.bom_snapshots.create'),
  ('52070207-0000-0000-0000-0000000c00c2', 'manufacturing.bom_snapshots.approve'),
  ('52070207-0000-0000-0000-0000000c00c3', 'manufacturing.production_records.record'),
  ('52070207-0000-0000-0000-0000000c00c4', 'manufacturing.production_records.approve'),
  ('52070207-0000-0000-0000-0000000c00c4', 'manufacturing.production_records.approve_late'),
  ('52070207-0000-0000-0000-0000000c00c5', 'manufacturing.material_consumption.consume'),
  ('52070207-0000-0000-0000-0000000c00c6', 'manufacturing.material_issue_setup.prepare'),
  ('52070207-0000-0000-0000-0000000c00c7', 'manufacturing.settings.update')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id) VALUES
  ('$PLANNER', '52070207-0000-0000-0000-0000000c00c1', '$ORG'), ('$SNAPAPPR', '52070207-0000-0000-0000-0000000c00c2', '$ORG'),
  ('$RECORDER', '52070207-0000-0000-0000-0000000c00c3', '$ORG'), ('$APPROVER', '52070207-0000-0000-0000-0000000c00c4', '$ORG'),
  ('$ISSUER', '52070207-0000-0000-0000-0000000c00c5', '$ORG'), ('$SETUP', '52070207-0000-0000-0000-0000000c00c6', '$ORG'),
  ('$SETTINGS', '52070207-0000-0000-0000-0000000c00c7', '$ORG');
INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES ('52070207-0000-0000-0000-0000000c00d1', '$ORG', 'WC', 'WC', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active)
VALUES ('$STAGE', '$ORG', 'ST', 'ST', 10, '52070207-0000-0000-0000-0000000c00d1', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES ('$WH', '$ORG', 'PR207C-WH', 'Raw');
INSERT INTO wardah_internal.mfg_cost_policy_versions (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('$ORG', 1, wardah_internal.mfg_cost_policy_org_today_204('$ORG', true) - 60, 'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'c');
UPDATE wardah_internal.material_issue_wo_policies SET allowed_statuses = ARRAY['IN_PROGRESS'] WHERE org_id = '$ORG';
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('$FILM', '$ORG', 'FILM', 'Film'), ('52070207-0000-0000-0000-0000000c01a1', '$ORG', 'FG', 'Bag');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
VALUES ('$FILM', '$ORG', 'FILM', 'Film', (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true);
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active)
VALUES ('52070207-0000-0000-0000-0000000c01aa', '$ORG', 'C-A', '52070207-0000-0000-0000-0000000c01a1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id)
VALUES ('$ORG', '52070207-0000-0000-0000-0000000c01aa', 10, 'EXT', 'Extrude', '52070207-0000-0000-0000-0000000c00d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type)
VALUES ('$ORG', '52070207-0000-0000-0000-0000000c01aa', 1, '$FILM', '$FILM', 0.05, 0.05, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status)
VALUES ('$MO', '$ORG', 'PR207C-MO', '52070207-0000-0000-0000-0000000c01a1', 5000, 'in_progress');
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') - interval '2 months')::date + 1 WHERE mo_id = '$MO';
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
VALUES ('$WO', '$ORG', '$MO', '52070207-0000-0000-0000-0000000c00d1', 'PR207C-WO10', 10, 'Extrude', 5000, 'IN_PROGRESS');
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end) VALUES ('$ORG', '$MO', '$STAGE', CURRENT_DATE - 1, CURRENT_DATE + 1);
INSERT INTO public.material_reservations (org_id, mo_id, item_id, product_id, quantity_reserved, status)
VALUES ('$ORG', '$MO', '$FILM', '$FILM', 500, 'reserved');
SELECT public.wardah_apply_stock_incoming('$ORG', '$FILM', '$WH', 1000, 2, 'Opening Stock', gen_random_uuid(), 'PR207C-OPEN', CURRENT_DATE, NULL);
BEGIN; $(as_user "$SETTINGS")
SELECT public.rpc_add_mfg_period_calendar_206('$ORG', (date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') - interval '2 months')::date, 'conc');
SELECT public.rpc_set_mfg_issue_policy_207('$ORG', 'backflush', 'cumulative', '$WH', NULL, 'concurrency proof');
COMMIT;
BEGIN; $(as_user "$PLANNER")
SELECT public.rpc_create_mo_bom_snapshot_206('$ORG', '$MO', NULL, NULL, NULL, '52070207-0000-0000-0000-0000000c0aa1');
COMMIT;
SELECT id AS snap1 FROM wardah_internal.mo_bom_snapshots_206 WHERE idempotency_key = '52070207-0000-0000-0000-0000000c0aa1' \\gset
BEGIN; $(as_user "$SNAPAPPR")
SELECT public.rpc_approve_mo_bom_snapshot_206('$ORG', :'snap1');
COMMIT;
SQL

# Records R1..R9 (good quantities below), recorded and submitted up front while the work order is
# IN_PROGRESS; each 10 minutes long, in distinct intervals.
declare -A GOOD=([1]=100 [2]=100 [3]=100 [4]=100 [5]=200 [6]=100 [7]=100 [8]=100 [9]=100)
declare -A REC
for i in 1 2 3 4 5 6 7 8 9; do
  start=$((400 - i * 30))
  REC[$i]=$(psql -X -q -At -v ON_ERROR_STOP=1 <<SQL | tail -1
BEGIN; $(as_user "$RECORDER")
SELECT (public.rpc_record_production_206('$ORG', '$MO', 10, '$WO', ${GOOD[$i]}, 0,
  now() - interval '$start minutes', now() - interval '$((start - 10)) minutes', 'conc R$i', gen_random_uuid()))->>'id' AS id \\gset
SELECT public.rpc_transition_production_entry_206('$ORG', 'record', :'id', 'submit', NULL);
COMMIT;
SELECT :'id';
SQL
)
done

approve_sql() { # $1 record id
  printf "BEGIN; %s SELECT (public.rpc_transition_production_entry_206('%s', 'record', '%s', 'approve', 'shift sheet'))->'backflush'; " \
    "$(as_user "$APPROVER")" "$ORG" "$1"
}
wo_status_sql() { # $1 status, $2 expected work-order version
  printf "BEGIN; %s SELECT public.rpc_manage_material_issue_setup('%s', gen_random_uuid(), jsonb_build_object('operation', 'set_work_order_status', 'mo_id', '%s', 'work_order_id', '%s', 'status', '%s', 'expected_version', %s), '%s'); " \
    "$(as_user "$SETUP")" "$ORG" "$MO" "$WO" "$1" "$2" "$SETUP"
}
manual_sql() { # $1 quantity
  printf "BEGIN; %s SELECT public.rpc_consume_material_event('%s', '%s', gen_random_uuid(), jsonb_build_array(jsonb_build_object('item_id', '%s', 'reservation_id', (SELECT id FROM public.material_reservations WHERE mo_id = '%s'), 'warehouse_id', '%s', 'work_order_id', '%s', 'uom_id', (SELECT base_uom_id FROM public.products WHERE id = '%s'), 'quantity', %s, 'consumption_type', 'MANUAL'))); " \
    "$(as_user "$ISSUER")" "$MO" "$STAGE" "$FILM" "$MO" "$WH" "$WO" "$FILM" "$1"
}
wo_version() { q "SELECT maintenance_version FROM public.work_orders WHERE id = '$WO'"; }
net() { q "SELECT round(wardah_internal.mfg_issue_net_207(wardah_internal.mfg_issue_key_id_207('$MO', '$STAGE', '$FILM')), 6)::numeric(18,2)"; }
status_of() { q "SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = '$1'"; }

# run_pair LABEL FIRST_SQL SECOND_SQL EXPECT_SECOND(OK|<error code>)
# The first session runs its call, then holds for 3 s; the second starts 1 s later. While it waits, the
# probe records its wait event; afterwards the second must have waited >= 1.5 s, both must finish without a
# deadlock, and the second must succeed or fail with exactly the expected code.
run_pair() {
  local label=$1 first=$2 second=$3 expect=$4 a_rc b_rc t0 t1 waited probe
  ( PGAPPNAME="pr207-$label-first" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.first" 2>&1 <<SQL
$first
SELECT pg_sleep(3);
COMMIT;
SQL
  ) &
  local A=$!
  sleep 1
  t0=$(date +%s.%N)
  ( set +e; PGAPPNAME="pr207-$label-second" psql -X -q -v ON_ERROR_STOP=1 > "$OUT/$label.second" 2>&1 <<SQL
$second
COMMIT;
SQL
    echo $? > "$OUT/$label.second.rc"; date +%s.%N > "$OUT/$label.second.t1" ) &
  local B=$!
  sleep 1
  probe=$(q "SELECT COALESCE(string_agg(DISTINCT a.wait_event_type || ':' || COALESCE(l.locktype, '?'), ','), 'none')
             FROM pg_stat_activity a LEFT JOIN pg_locks l ON l.pid = a.pid AND NOT l.granted
             WHERE a.application_name = 'pr207-$label-second' AND a.wait_event_type = 'Lock'")
  set +e
  wait $A; a_rc=$?
  wait $B
  set -e
  b_rc=$(cat "$OUT/$label.second.rc"); t1=$(cat "$OUT/$label.second.t1")
  waited=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
  if grep -qiE 'deadlock|40P01|lock timeout|55P03' "$OUT/$label.first" "$OUT/$label.second"; then
    cat "$OUT/$label.first" "$OUT/$label.second"; echo "PR207_CONC_${label}_DEADLOCK_OR_TIMEOUT"; exit 1
  fi
  [ "$a_rc" -eq 0 ] || { cat "$OUT/$label.first"; echo "PR207_CONC_${label}_FIRST_FAILED"; exit 1; }
  [ "$probe" != "none" ] || { cat "$OUT/$label.first" "$OUT/$label.second"; echo "PR207_CONC_${label}_SECOND_DID_NOT_WAIT"; exit 1; }
  awk -v w="$waited" 'BEGIN { exit !(w >= 1.5) }' || { echo "PR207_CONC_${label}_SECOND_TOO_FAST ($waited s)"; exit 1; }
  if [ "$expect" = OK ]; then
    [ "$b_rc" -eq 0 ] || { cat "$OUT/$label.second"; echo "PR207_CONC_${label}_SECOND_FAILED"; exit 1; }
  else
    if [ "$b_rc" -eq 0 ] || ! grep -q "$expect" "$OUT/$label.second"; then
      cat "$OUT/$label.second"; echo "PR207_CONC_${label}_EXPECTED_$expect"; exit 1
    fi
  fi
  echo "PR207_CONC_${label}_PAIR_OK (second waited ${waited} s on $probe)"
}
expect_eq() { [ "$2" = "$3" ] || { echo "PR207_CONC_MISMATCH [$1]: expected $3 got $2"; exit 1; }; }

# ---- C1a: approval first, work-order status update (-> ON_HOLD) second.
V=$(wo_version)
run_pair C1a "$(approve_sql "${REC[1]}")" "$(wo_status_sql ON_HOLD "$V")" OK
expect_eq 'C1a record' "$(status_of "${REC[1]}")" approved
expect_eq 'C1a work order' "$(q "SELECT status FROM public.work_orders WHERE id = '$WO'")" ON_HOLD
expect_eq 'C1a net' "$(net)" 5.00

# ---- C1b: status update (ON_HOLD -> IN_PROGRESS) first, approval second -> issues on IN_PROGRESS.
V=$(wo_version)
run_pair C1b "$(wo_status_sql IN_PROGRESS "$V")" "$(approve_sql "${REC[2]}")" OK
expect_eq 'C1b record' "$(status_of "${REC[2]}")" approved
expect_eq 'C1b net' "$(net)" 10.00

# ---- C1c: status update (IN_PROGRESS -> ON_HOLD) first, approval second -> refuses on the new status;
# the record stays submitted and nothing is issued. Then the order resumes and the approval goes through.
V=$(wo_version); SLE_BEFORE=$(q "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$ORG'")
run_pair C1c "$(wo_status_sql ON_HOLD "$V")" "$(approve_sql "${REC[3]}")" WORK_ORDER_NOT_ELIGIBLE_FOR_MATERIAL_ISSUE
expect_eq 'C1c record unchanged' "$(status_of "${REC[3]}")" submitted
expect_eq 'C1c net unchanged' "$(net)" 10.00
expect_eq 'C1c no stock rows' "$(q "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$ORG'")" "$SLE_BEFORE"
V=$(wo_version)
psql -X -q -v ON_ERROR_STOP=1 -c "$(wo_status_sql IN_PROGRESS "$V") COMMIT;" > /dev/null
psql -X -q -v ON_ERROR_STOP=1 -c "$(approve_sql "${REC[3]}") COMMIT;" > /dev/null
expect_eq 'C1c net after resume' "$(net)" 15.00
echo 'PR207_CONC_C1_OK (approval <-> work-order status + triggers, both orders)'

# ---- C2a: approval first, M192 manual issue (3 kg) second -> net = expected + 3.
run_pair C2a "$(approve_sql "${REC[4]}")" "$(manual_sql 3)" OK
expect_eq 'C2a net' "$(net)" 23.00
# ---- C2b: manual issue (4 kg) first, approval of R5 (200 -> expected +10) second -> the approval sees
# net 27 against expected 30 and issues exactly 3.
run_pair C2b "$(manual_sql 4)" "$(approve_sql "${REC[5]}")" OK
expect_eq 'C2b net' "$(net)" 30.00
expect_eq 'C2b backflush quantity' "$(q "SELECT quantity::numeric(18,2) FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = '${REC[5]}' AND kind = 'backflush'")" 3.00
echo 'PR207_CONC_C2_OK (approval <-> M192 manual issue on the same key, both orders)'

# ---- C3: two approvals on the same key, both orders.
run_pair C3a "$(approve_sql "${REC[6]}")" "$(approve_sql "${REC[7]}")" OK
expect_eq 'C3a net' "$(net)" 40.00
run_pair C3b "$(approve_sql "${REC[9]}")" "$(approve_sql "${REC[8]}")" OK
expect_eq 'C3b net' "$(net)" 50.00
echo 'PR207_CONC_C3_OK (two approvals on the same key, both orders)'

# ---- Final balances: expected 50 (1000 good units x 0.05), net 50 = 43 backflush + 7 manual.
expect_eq 'expected' "$(q "SELECT wardah_internal.mfg_issue_expected_207('$MO', '$STAGE', '$FILM')::numeric(18,2)")" 50.00
expect_eq 'film bin' "$(q "SELECT actual_qty::numeric(18,2) FROM public.bins WHERE product_id = '$FILM' AND warehouse_id = '$WH'")" 950.00
expect_eq 'reservation consumed' "$(q "SELECT quantity_consumed::numeric(18,2) FROM public.material_reservations WHERE mo_id = '$MO'")" 50.00
expect_eq 'WIP = ledger value' "$(q "SELECT (SELECT cost_material FROM public.stage_wip_log WHERE mo_id = '$MO') = (SELECT sum(CASE WHEN kind IN ('manual','backflush') THEN value ELSE -value END) FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = '$MO')")" t
echo 'MATERIAL_BACKFLUSH_207_CONCURRENCY_OK'
