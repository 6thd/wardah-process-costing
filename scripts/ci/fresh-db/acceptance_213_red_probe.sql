-- Migration 213: behaviour probe that runs on 212 (RED) and on 213 (GREEN) alike (design §8 item 8, and the RED half of
-- P2's single entry point). It uses only objects that exist before 213: the 209 fixtures, the 206 approval RPC, the 207
-- automatic issue and the 209 engine. Every observation is collected and compared with the value 213 must give; the run
-- ends with LC213_PROBE_FAILED and the list of differences, or prints LATE_COSTING_PERIOD_213_PROBE_OK.
--   case 1 (E1-1): November approved; 60 h of November labor approved in December.
--   case 2 (E1-2): November not approved; a November record with an automatic issue approved in December.
--   case 4 (E1-4): November approved with 200 in ending WIP; a late November record of 100 approved without reconciliation.
--   P2: the 209 move entry point is open to an authenticated user.
-- On 212 the workflow requires exactly these findings: case 1 Dec, case 1 Nov recalc, case 2 log, case 2 Nov calc,
-- case 4 approval, case 4 Nov recalc, P2 move 209. (The RED halves of R4/P2's second shift and of P1 are rules of the
-- design head 56a0c29a, which has no SQL: the reference model shows them, rev=1 RED.) Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null
SET LOCAL client_min_messages = warning;
\ir acceptance_209_fixtures.sql
CREATE TEMP TABLE probe (label text, got text, want text);
CREATE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO probe SELECT p_label, p_got, p_want WHERE p_got IS DISTINCT FROM p_want $fn$;
-- The outcome of a call as p_user: 'OK' or the error message (no SQLSTATE), never raised.
CREATE FUNCTION pg_temp.try(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_got text;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', (SELECT id::text FROM sc_users WHERE k = p_user), true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', (SELECT id FROM sc_users WHERE k = p_user), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb';
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  RETURN v_got;
END
$fn$;
-- 'refused late' when the engine refuses the calculation as a late-period case, else 'not refused late'.
CREATE FUNCTION pg_temp.late(p_mo text, p_n integer) RETURNS text LANGUAGE sql AS $fn$
  SELECT CASE WHEN pg_temp.try('calc', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), pg_temp.p(p_n))) LIKE 'STAGE_COST_LATE_%'
    THEN 'refused late' ELSE 'not refused late' END $fn$;
-- Moves through whichever entry point the database offers (213: the single 213 RPC with a reference).
CREATE OR REPLACE FUNCTION pg_temp.move(p_mo text, p_kind text, p_from integer, p_to integer, p_n integer, p_units numeric,
                                        p_approve boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  IF to_regprocedure('public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid)') IS NOT NULL THEN
    v := pg_temp.sc('counter', 'move', format(
      'public.rpc_record_stage_move_213(%L, %L, %L, %L, %L, %L, %s, %L, %L, NULL, NULL, gen_random_uuid())',
      '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
      pg_temp.st(p_to), pg_temp.p(p_n), p_units, pg_temp.p(p_n), 'PROBE-' || gen_random_uuid()));
  ELSE
    v := pg_temp.sc('counter', 'move', format(
      'public.rpc_record_stage_move_209(%L, %L, %L, %L, %L, %L, %s, %L, NULL, gen_random_uuid())',
      '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
      pg_temp.st(p_to), pg_temp.p(p_n), p_units, pg_temp.p(p_n)));
  END IF;
  IF p_approve THEN
    PERFORM pg_temp.sc('checker', 'move approve', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
      '52090209-0000-0000-0000-0000000000a1', v->>'id'));
  END IF;
  RETURN (v->>'id')::uuid;
END
$fn$;
-- Keys that exist before 213 (the late_quantity keys join nothing on 212).
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.production_inputs.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_records.approve_late'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_costs.create')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key
ON CONFLICT DO NOTHING;
-- A SUBMITTED record or labor input executed on the 1st of P(n).
CREATE FUNCTION pg_temp.srec(p_mo text, p_n integer, p_good numeric) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, 0,
         (pg_temp.p(p_n) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n), pg_temp.p(p_n),
         0, false, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn')
  RETURNING id $fn$;
CREATE FUNCTION pg_temp.sinp(p_mo text, p_n integer, p_wc text, p_qty numeric) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, pg_temp.wc(p_wc), 'labor_hours', 'run', p_qty,
         (pg_temp.p(p_n) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n), pg_temp.p(p_n),
         0, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn')
  RETURNING id $fn$;
CREATE FUNCTION pg_temp.approve206(p_kind text, p_id uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.try('checker', format('public.rpc_transition_production_entry_206(%L, %L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', p_kind, p_id)) $fn$;
-- November = P(1) approved: 1,000 started, 800 complete (approved before the case), 200 in WIP; material 10,000.00, labor
-- 540 h at M3, machine 60 h at E1 (the EH1 month).
CREATE FUNCTION pg_temp.nov_approved(p_k text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.move(p_k, 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.rec(p_k, 1, 1, 800, 0, now() - interval '2 hours');
  PERFORM pg_temp.mv(p_k, 1, 1, 'backflush', 800, 10000.00, v_r);
  PERFORM pg_temp.inp(p_k, 1, 1, 'WC-M3', 'labor_hours', 540, now() - interval '2 hours');
  PERFORM pg_temp.inp(p_k, 1, 1, 'WC-E1', 'machine_hours', 60, now() - interval '2 hours');
  PERFORM pg_temp.count(p_k, 1, 1, 200, 100, 50);
  PERFORM pg_temp.approve(p_k || ' Nov approve', (pg_temp.calc(p_k || ' Nov', p_k, 1, 1)->>'id')::uuid);
  -- The whole probe is one transaction (now() never moves): the approval is placed an hour earlier (owner fixture), so
  -- that an entry approved afterwards is "approved after the calculation" for the 209 rule as well.
  ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 DISABLE TRIGGER USER;
  UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET approved_at = approved_at - interval '1 hour'
  WHERE mo_id = pg_temp.id(p_k) AND period_start = pg_temp.p(1) AND approved_at IS NOT NULL;
  ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 ENABLE TRIGGER USER;
END
$fn$;

-- An order whose snapshot line is RESIN (0.5 kg per unit) at stage 1, with 460 kg reserved.
CREATE FUNCTION pg_temp.mo_bf(p_k text, p_bom integer DEFAULT 1) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_mo uuid := gen_random_uuid(); v_sn uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status)
  VALUES (v_mo, '52090209-0000-0000-0000-0000000000a1', 'LC213-' || p_k, '52090209-0000-0000-0000-0000000001a1', 1000, 'in_progress');
  INSERT INTO wardah_internal.mo_bom_snapshots_206 (id, org_id, mo_id, snapshot_no, source_bom_id, bom_number, bom_version, bom_status,
    bom_item_id, header_quantity, determination_date, effective_from_at, created_by, idempotency_key)
  VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', v_mo, 1, ('52090209-0000-0000-0000-00000000010' || p_bom)::uuid, 'BOM-' || p_bom,
          p_bom, 'APPROVED', '52090209-0000-0000-0000-0000000001a1', 1, '2025-01-01', '-infinity', pg_temp.uid('admin'), gen_random_uuid());
  INSERT INTO wardah_internal.mo_bom_snapshot_operations_206 (snapshot_id, org_id, bom_operation_id, operation_sequence, operation_code,
    operation_name, work_center_id, stage_id)
  VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', gen_random_uuid(), 10, 'OP10', 'Op 10', pg_temp.wc('WC-E1'), pg_temp.st(1));
  INSERT INTO wardah_internal.mo_bom_snapshot_lines_206 (snapshot_id, org_id, bom_line_id, line_sequence, item_id, product_id, line_type,
    quantity, scrap_factor_percent, operation_sequence, qty_per_unit)
  VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', gen_random_uuid(), 1, '52090209-0000-0000-0000-0000000002f2',
          '52090209-0000-0000-0000-0000000002f2', 'COMPONENT', 0.5, 0, 10, 0.5);
  UPDATE wardah_internal.mo_bom_snapshots_206 SET status = 'approved', approved_by = pg_temp.uid('admin2'), approved_at = now() WHERE id = v_sn;
  INSERT INTO public.material_reservations (org_id, mo_id, item_id, product_id, quantity_reserved, status)
  VALUES ('52090209-0000-0000-0000-0000000000a1', v_mo, '52090209-0000-0000-0000-0000000002f2', '52090209-0000-0000-0000-0000000002f2', 460, 'reserved');
  PERFORM pg_temp.keep(p_k || '.sn', v_sn);
  RETURN pg_temp.keep(p_k, v_mo);
END
$fn$;

DO $probe$
DECLARE
  v jsonb;
  v_r uuid;
  v_late uuid;
BEGIN
  -- Case 1 (E1-1): December is EH1's (600 started, 700 complete, 100 in WIP; 6,000.00; 381 h M3; 36 h E1; 10 h M1).
  PERFORM pg_temp.mo('H', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('H', 1, 1);
  PERFORM pg_temp.wip('H', 1, 0);
  PERFORM pg_temp.nov_approved('H');
  PERFORM pg_temp.move('H', 'start', NULL, 1, 0, 600);
  v_r := pg_temp.rec('H', 1, 0, 700, 0);
  PERFORM pg_temp.mv('H', 1, 0, 'backflush', 700, 6000.00, v_r);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-M3', 'labor_hours', 381);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-E1', 'machine_hours', 36);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-M1', 'machine_hours', 10);
  PERFORM pg_temp.count('H', 1, 0, 100, 100, 50);
  v_late := pg_temp.sinp('H', 1, 'WC-M3', 60);
  PERFORM pg_temp.chk('case 1 approval', pg_temp.approve206('input', v_late), 'OK');
  v := pg_temp.calc('case 1 Dec', 'H', 1, 0);
  PERFORM pg_temp.chk('case 1 Dec', (v->'outputs'->>'to') || '/' || (v->'outputs'->>'ewip'), '1071000/126500');
  PERFORM pg_temp.chk('case 1 Nov recalc', pg_temp.late('H', 1), 'not refused late');

  -- Case 2 (E1-2): RESIN backflush at 0.5 kg per unit; November not approved; the record is approved now (December).
  PERFORM set_config('request.jwt.claim.sub', pg_temp.uid('admin')::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.uid('admin'), 'role', 'authenticated')::text, true);
  INSERT INTO public.items (id, org_id, code, name) VALUES
    ('52090209-0000-0000-0000-0000000002f2', '52090209-0000-0000-0000-0000000000a1', 'RESIN', 'Resin');
  INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
  SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
  FROM public.items i WHERE i.id = '52090209-0000-0000-0000-0000000002f2';
  PERFORM public.wardah_apply_stock_incoming('52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-0000000002f2',
    '52090209-0000-0000-0000-0000000000f1', 1000, 10, 'Opening Stock', gen_random_uuid(), 'LC213-PROBE-OPEN',
    wardah_internal.org_local_date_212('52090209-0000-0000-0000-0000000000a1', now()), NULL);
  PERFORM pg_temp.sc('admin', 'issue policy', format(
    'public.rpc_set_mfg_issue_policy_207(%L, ''manual'', ''cumulative'', %L, %L::jsonb, ''probe'')',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-0000000000f1',
    jsonb_build_object('52090209-0000-0000-0000-0000000002f2', 'backflush')));
  PERFORM pg_temp.mo_bf('B');
  PERFORM pg_temp.wip('B', 1, 1);
  PERFORM pg_temp.wip('B', 1, 0);
  v_late := pg_temp.srec('B', 1, 100);
  PERFORM pg_temp.chk('case 2 approval', pg_temp.approve206('record', v_late), 'OK');
  PERFORM pg_temp.chk('case 2 log', (SELECT string_agg(w.period_start::text, ',') FROM wardah_internal.mfg_issue_movements_207 m
    JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id WHERE m.record_id = v_late AND m.kind = 'backflush'), pg_temp.p(1)::text);
  PERFORM pg_temp.chk('case 2 Nov calc', pg_temp.late('B', 1), 'not refused late');

  -- Case 4 (E1-4): a late November record of 100 with no reconciliation.
  PERFORM pg_temp.mo('Q', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('Q', 1, 1);
  PERFORM pg_temp.wip('Q', 1, 0);
  PERFORM pg_temp.nov_approved('Q');
  v_late := pg_temp.srec('Q', 1, 100);
  PERFORM pg_temp.chk('case 4 approval', split_part(pg_temp.approve206('record', v_late), ':', 1), 'MFG_LATE_QTY_RECONCILIATION_REQUIRED');
  PERFORM pg_temp.chk('case 4 Nov recalc', pg_temp.late('Q', 1), 'not refused late');

  -- P2: one entry point; the 209 move RPC is closed to clients.
  PERFORM pg_temp.chk('P2 move 209', CASE WHEN pg_temp.try('counter', format(
    'public.rpc_record_stage_move_209(%L, %L, ''start'', NULL, %L, %L, 5, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('B'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0)))
    LIKE 'permission denied%' THEN 'closed' ELSE 'open' END, 'closed');
END
$probe$;
\o
SELECT CASE WHEN count(*) = 0 THEN 'LATE_COSTING_PERIOD_213_PROBE_OK'
            ELSE 'LC213_PROBE_FAILED: ' || string_agg(label, ', ' ORDER BY label) END FROM probe;
SELECT 'PROBE ' || label || ': got ' || COALESCE(got, '<null>') || ' want ' || want FROM probe ORDER BY label;
DO $end$
BEGIN
  IF EXISTS (SELECT 1 FROM probe) THEN
    RAISE EXCEPTION 'LC213_PROBE_FAILED';
  END IF;
END
$end$;
ROLLBACK;
