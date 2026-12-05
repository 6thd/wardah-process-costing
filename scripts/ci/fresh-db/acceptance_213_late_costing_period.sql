-- Acceptance for Migration 213 (late costing period, design docs/db/LATE_COSTING_PERIOD_213_DESIGN.md, owner decisions
-- E1-a=3, E1-b=2, E2=4, E4=1, Q1-Q7 option (a), amendments M1-M6, review 2 P1/P2; final approval at 1134342d) on a
-- fresh database through 213.
--
-- Fixtures are the 209 acceptance's (acceptance_209_fixtures.sql); entries under test are written as SUBMITTED rows (as
-- 206 would leave them) and approved through rpc_transition_production_entry_206 as an authenticated user, so the 213
-- placement runs in the approval itself. Rows "approved before 213" are written approved with no costing period (the
-- fixture helpers rec/inp), exactly as such rows exist. Months: P(n) = the organization month n months before the
-- current one. Expected amounts are the reference calculators' to the halala (docs/db/group-e-230/examples_e_230.py for
-- EH1, EH1Q, EH1b, EH1c, EH4; docs/db/late-costing-period-213/reference_213.py for R1-R5 and P1/P2).
-- Design §8 items covered here (the two-session items 7, 17, 19 and 21 are in acceptance_213_concurrency.sh; item 8 and
-- the RED halves of 19 and 21 in acceptance_213_red_probe.sql; item 22 by the earlier suites in the workflow):
--    0. catalog, ACL, template exclusion                                   (item 14)
--    1. EH1: late labor routed to December, November untouched             (items 1, 9 row 1, 18)
--    2. EH1c: no units in December, the 300.00 as a pending variance       (item 6)
--    3. Q-A: November closed in accounting only                            (items 3, 9 row 3)
--    4. Q-B: reconciliation, separation of duties, explicit grant          (items 4, 14)
--    5. backflush: EH1b both paths, EH4, WIP closed/missing, current month (items 2, 5, 6, 10, 12, 9 row 2)
--    6. immutability of the costing period                                 (item 7)
--    7. corrections, counts and moves in a frozen period                   (item 11)
--    8. legacy rows                                                        (item 13)
--    9. R1, R2, R3                                                         (items 15, 16, 17 in one session)
--   10. R4/P2 moves                                                        (item 19)
--   11. R5 closed-order effects                                            (item 20)
--   12. P1 release on reject/withdraw                                      (item 21 in one session)
--   13. isolation and permissions                                         (item 14)
--   14. E4 pin: late labor at the pinned version's rate                    (item 10)
--   15. reopening an accounting period                                     (item 9)
-- Rolled back at the end.
\set ON_ERROR_STOP on

BEGIN;

-- ---------------------------------------------------------------------
-- 0. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_fn text;
  v_t text;
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure);
BEGIN
  IF to_regclass('wardah_internal.mfg_late_qty_reconciliations_213') IS NULL THEN
    RAISE EXCEPTION 'LC213_NOT_APPLIED';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY[
    'public.rpc_record_late_qty_reconciliation_213(uuid,uuid,text,uuid)',
    'public.rpc_decide_late_qty_reconciliation_213(uuid,uuid,text,text)',
    'public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid)',
    'public.rpc_list_closed_order_late_effects_213(uuid,text)'] LOOP
    IF NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') OR has_function_privilege('anon', v_fn, 'EXECUTE')
       OR has_function_privilege('service_role', v_fn, 'EXECUTE')
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_fn::regprocedure) THEN
      RAISE EXCEPTION 'LC213_RPC_ACL_UNEXPECTED: %', v_fn;
    END IF;
  END LOOP;
  -- The 209 move entry point is closed to every client role (P2: one entry point).
  IF has_function_privilege('authenticated', 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'LC213_MOVE_209_OPEN';
  END IF;
  -- Internal helpers: no client role executes any of them.
  FOR v_fn IN SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_213' ESCAPE '\' LOOP
    IF has_function_privilege('authenticated', v_fn, 'EXECUTE') OR has_function_privilege('anon', v_fn, 'EXECUTE')
       OR has_function_privilege('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'LC213_INTERNAL_EXPOSED: %', v_fn;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_213' ESCAPE '\') <> 19 THEN
    RAISE EXCEPTION 'LC213_INTERNAL_COUNT: %', (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_213' ESCAPE '\');
  END IF;
  FOREACH v_t IN ARRAY ARRAY['wardah_internal.mfg_late_qty_reconciliations_213', 'wardah_internal.mfg_closed_order_late_effects_213'] LOOP
    IF has_table_privilege('authenticated', v_t, 'SELECT') OR has_table_privilege('authenticated', v_t, 'INSERT')
       OR has_table_privilege('authenticated', v_t, 'UPDATE') OR has_table_privilege('anon', v_t, 'SELECT')
       OR has_table_privilege('service_role', v_t, 'SELECT') OR has_table_privilege('service_role', v_t, 'UPDATE') THEN
      RAISE EXCEPTION 'LC213_TABLE_EXPOSED: %', v_t;
    END IF;
  END LOOP;
  -- The two keys exist once; the explicit one is excluded from template wildcard expansion, the normal one is not.
  IF (SELECT count(*) FROM public.permissions WHERE permission_key IN ('manufacturing.late_quantity.record', 'manufacturing.late_quantity.approve')) <> 2 THEN
    RAISE EXCEPTION 'LC213_PERMISSION_KEYS';
  END IF;
  IF position('''manufacturing.late_quantity.approve''' IN v_src) = 0 OR position('''manufacturing.late_quantity.record''' IN v_src) > 0
     OR position('''manufacturing.period_variances.approve''' IN v_src) = 0 THEN
    RAISE EXCEPTION 'LC213_TEMPLATE_EXCLUSION';
  END IF;
  -- Nothing seeded.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_late_qty_reconciliations_213) OR EXISTS (SELECT 1 FROM wardah_internal.mfg_closed_order_late_effects_213) THEN
    RAISE EXCEPTION 'LC213_SEEDED';
  END IF;
  RAISE NOTICE 'LC213_CATALOG_OK';
END
$catalog$;

\ir acceptance_209_fixtures.sql

-- ---------------------------------------------------------------------
-- 213 fixtures: keys on the 209 roles, two more roles, a backflush product, and helpers.
-- ---------------------------------------------------------------------
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES
  ('52090209-0000-0000-0000-0000000000ca', '52090209-0000-0000-0000-0000000000a1', 'LC213 late approver', 'معتمد التسويات', true),
  ('52090209-0000-0000-0000-0000000000cb', '52090209-0000-0000-0000-0000000000a1', 'LC213 period reopen', 'إعادة فتح', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.late_quantity.record'),
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.production_inputs.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_records.approve_late'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.late_quantity.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.late_quantity.approve'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_costs.create'),
  ('52090209-0000-0000-0000-0000000000c3', 'manufacturing.stage_costs.read'),
  ('52090209-0000-0000-0000-0000000000ca', 'manufacturing.late_quantity.approve'),
  ('52090209-0000-0000-0000-0000000000cb', 'accounting.periods.reopen')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT u.id, r.role_id::uuid, '52090209-0000-0000-0000-0000000000a1' FROM (VALUES
  ('pva', '52090209-0000-0000-0000-0000000000ca'), ('pvc', '52090209-0000-0000-0000-0000000000cb')
) r(k, role_id) JOIN sc_users u ON u.k = r.k;

-- RESIN: a backflush component (0.5 kg per good unit), 1,000 kg at 10.00 then 1,000 kg at 10.80 (AVCO 10.40: EH4).
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52090209-0000-0000-0000-0000000002f2', '52090209-0000-0000-0000-0000000000a1', 'RESIN', 'Resin');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id = '52090209-0000-0000-0000-0000000002f2';
DO $resin$
BEGIN
  PERFORM public.wardah_apply_stock_incoming('52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-0000000002f2',
    '52090209-0000-0000-0000-0000000000f1', 1000, 10, 'Opening Stock', gen_random_uuid(), 'LC213-OPEN-1',
    wardah_internal.org_local_date_212('52090209-0000-0000-0000-0000000000a1', now()), NULL);
  PERFORM public.wardah_apply_stock_incoming('52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-0000000002f2',
    '52090209-0000-0000-0000-0000000000f1', 1000, 10.80, 'Opening Stock', gen_random_uuid(), 'LC213-OPEN-2',
    wardah_internal.org_local_date_212('52090209-0000-0000-0000-0000000000a1', now()), NULL);
  PERFORM pg_temp.sc('admin', 'issue policy: RESIN backflush', format(
    'public.rpc_set_mfg_issue_policy_207(%L, ''manual'', ''cumulative'', %L, %L::jsonb, ''LC213 backflush component'')',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-0000000000f1',
    jsonb_build_object('52090209-0000-0000-0000-0000000002f2', 'backflush')));
END
$resin$;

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

-- A SUBMITTED production record (206) of the stage, executed on the 1st of month P(n), recorded by 'counter'.
CREATE FUNCTION pg_temp.srec(p_mo text, p_stage integer, p_n integer, p_good numeric, p_spoiled numeric DEFAULT 0,
                             p_after_close boolean DEFAULT false) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, p_spoiled,
         (pg_temp.p(p_n) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n), pg_temp.p(p_n),
         CASE WHEN p_after_close THEN 40 ELSE 0 END, p_after_close, p_after_close, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- A SUBMITTED labor or machine input (run hours) of the stage in P(n), at a work center.
CREATE FUNCTION pg_temp.sinp(p_mo text, p_stage integer, p_n integer, p_wc text, p_kind text, p_qty numeric) RETURNS uuid
LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, pg_temp.wc(p_wc), p_kind, 'run', p_qty,
         (pg_temp.p(p_n) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n), pg_temp.p(p_n),
         0, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- A 206 transition as p_user.
CREATE FUNCTION pg_temp.tr(p_label text, p_kind text, p_id uuid, p_action text DEFAULT 'approve', p_expect text DEFAULT 'OK',
                           p_user text DEFAULT 'checker', p_reason text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_transition_production_entry_206(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', p_kind, p_id, p_action, p_reason), p_expect) $fn$;
CREATE FUNCTION pg_temp.recon(p_label text, p_record uuid, p_expect text DEFAULT 'OK', p_user text DEFAULT 'counter',
                              p_org text DEFAULT '52090209-0000-0000-0000-0000000000a1') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_record_late_qty_reconciliation_213(%L, %L, %L, gen_random_uuid())',
    p_org, p_record, 'units counted as WIP were already complete'), p_expect) $fn$;
CREATE FUNCTION pg_temp.rdec(p_label text, p_recon uuid, p_action text DEFAULT 'approve', p_expect text DEFAULT 'OK',
                             p_user text DEFAULT 'pva', p_reason text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_decide_late_qty_reconciliation_213(%L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', p_recon, p_action, p_reason), p_expect) $fn$;
-- 209 moves now go through the single 213 entry point, with an operational reference (P2).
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
-- A move through the 213 RPC with every argument explicit.
CREATE FUNCTION pg_temp.mv213(p_label text, p_mo text, p_period integer, p_moved_on date, p_units numeric, p_ref text,
                              p_conf text DEFAULT NULL, p_expect text DEFAULT 'OK', p_kind text DEFAULT 'start',
                              p_from integer DEFAULT NULL, p_to integer DEFAULT 1) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc('counter', p_label, format(
    'public.rpc_record_stage_move_213(%L, %L, %L, %L, %L, %L, %s, %L, %L, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
    pg_temp.st(p_to), pg_temp.p(p_period), p_units, p_moved_on, p_ref, p_conf), p_expect) $fn$;
CREATE FUNCTION pg_temp.row206(p_id uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT COALESCE((SELECT status || '/' || COALESCE(costing_period_start::text, '-') || '/' || COALESCE(costing_period_basis, '-')
                   FROM wardah_internal.mfg_production_records_206 WHERE id = p_id),
                  (SELECT status || '/' || COALESCE(costing_period_start::text, '-') || '/' || COALESCE(costing_period_basis, '-')
                   FROM wardah_internal.mfg_production_inputs_206 WHERE id = p_id)) $fn$;
CREATE FUNCTION pg_temp.rc(p_id uuid) RETURNS wardah_internal.mfg_late_qty_reconciliations_213 LANGUAGE sql AS $fn$
  SELECT * FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE id = p_id $fn$;
-- The 209 C7 pair of RESIN for the key and month (cumulative expected / net / state), by the replaced reader.
CREATE FUNCTION pg_temp.pair(p_mo text, p_n integer) RETURNS text LANGUAGE sql AS $fn$
  SELECT expected::text || '/' || net::text || '/' || state FROM wardah_internal.mfg_sc_issue_period_209(
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), pg_temp.p(p_n))
  WHERE product_code = 'RESIN' $fn$;
-- Closes a stage WIP log as the 194 close would (owner fixture).
CREATE FUNCTION pg_temp.close_wip(p_id uuid) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
  UPDATE public.stage_wip_log SET is_closed = true, closed_at = now() WHERE id = p_id;
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;
END
$fn$;
-- A month whose stage-1 calculation is approved: start p_start, approved-before-213 records p_done, count p_ewip.
CREATE FUNCTION pg_temp.frozen_month(p_mo text, p_n integer, p_start numeric, p_done numeric, p_ewip numeric) RETURNS uuid
LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  IF pg_temp.wip_id(p_mo, 1, p_n) IS NULL THEN
    PERFORM pg_temp.wip(p_mo, 1, p_n);
  END IF;
  IF p_start > 0 THEN
    PERFORM pg_temp.move(p_mo, 'start', NULL, 1, p_n, p_start);
  END IF;
  IF p_done > 0 THEN
    PERFORM pg_temp.rec(p_mo, 1, p_n, p_done, 0);
  END IF;
  PERFORM pg_temp.count(p_mo, 1, p_n, p_ewip, 100, 50);
  v := pg_temp.calc(p_mo || ' P' || p_n, p_mo, 1, p_n);
  PERFORM pg_temp.approve(p_mo || ' P' || p_n || ' approve', (v->>'id')::uuid);
  RETURN (v->>'id')::uuid;
END
$fn$;

-- ---------------------------------------------------------------------
-- 1. EH1 (E1-1, E1-a = 3): November = P(1) approved; 300.00 of November labor (60 h at WC-M3, 5.00/h) is approved in
--    December = P(0): its costing period is December (routed_cost); November and its fingerprint are untouched; December
--    is 10,430.00 / 1,245.00 without it and 10,710.00 / 1,265.00 with it. No accounting period exists for December: the
--    approval is not refused (M4: that refusal belongs to 214/215).
-- ---------------------------------------------------------------------
DO $eh1$
DECLARE
  v jsonb;
  v_nov uuid;
  v_dec uuid;
  v_r uuid;
  v_late uuid;
  v_fp text;
BEGIN
  PERFORM pg_temp.mo('H', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('H', 1, 1);
  PERFORM pg_temp.wip('H', 1, 0);
  -- November: 1,000 started, 800 completed, 200 in WIP (100% / 50%); material 10,000.00; labor 2,700.00; machine OH 1,800.00.
  PERFORM pg_temp.move('H', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.rec('H', 1, 1, 800, 0);
  PERFORM pg_temp.mv('H', 1, 1, 'backflush', 800, 10000.00, v_r);
  PERFORM pg_temp.inp('H', 1, 1, 'WC-M3', 'labor_hours', 540);
  PERFORM pg_temp.inp('H', 1, 1, 'WC-E1', 'machine_hours', 60);
  PERFORM pg_temp.count('H', 1, 1, 200, 100, 50);
  v := pg_temp.calc('EH1 Nov', 'H', 1, 1);
  v_nov := (v->>'id')::uuid;
  PERFORM pg_temp.eq('EH1 Nov to', (v->'outputs'->>'to')::numeric, 1200000::numeric);
  PERFORM pg_temp.eq('EH1 Nov ewip', (v->'outputs'->>'ewip')::numeric, 250000::numeric);
  PERFORM pg_temp.approve('EH1 Nov approve', v_nov);
  v_fp := (SELECT md5(outputs::text) FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_nov);
  -- December inputs (without the late labor): 600 started, 700 completed, 100 in WIP; material 6,000.00; labor 1,905.00
  -- (381 h at M3); machine OH 1,270.00 (36 h at E1 x 30 + 10 h at M1 x 19).
  PERFORM pg_temp.move('H', 'start', NULL, 1, 0, 600);
  v_r := pg_temp.rec('H', 1, 0, 700, 0);
  PERFORM pg_temp.mv('H', 1, 0, 'backflush', 700, 6000.00, v_r);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-M3', 'labor_hours', 381);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-E1', 'machine_hours', 36);
  PERFORM pg_temp.inp('H', 1, 0, 'WC-M1', 'machine_hours', 10);
  PERFORM pg_temp.count('H', 1, 0, 100, 100, 50);
  v := pg_temp.calc('EH1 Dec without late', 'H', 1, 0);
  PERFORM pg_temp.eq('EH1 Dec to without late', (v->'outputs'->>'to')::numeric, 1043000::numeric);
  PERFORM pg_temp.eq('EH1 Dec ewip without late', (v->'outputs'->>'ewip')::numeric, 124500::numeric);
  -- The late labor: executed in November, submitted, approved now.
  v_late := pg_temp.sinp('H', 1, 1, 'WC-M3', 'labor_hours', 60);
  PERFORM pg_temp.keep('H.late', v_late);
  PERFORM pg_temp.tr('EH1 member approves', 'input', v_late, 'approve', 'MFG_PRODUCTION_PERMISSION_DENIED', 'member');
  PERFORM pg_temp.tr('EH1 recorder without the approve key', 'input', v_late, 'approve', 'MFG_PRODUCTION_PERMISSION_DENIED', 'counter');
  PERFORM pg_temp.eq('EH1 refused approvals leave no trace', pg_temp.row206(v_late), 'submitted/-/-');
  v := pg_temp.tr('EH1 approve late labor', 'input', v_late);
  PERFORM pg_temp.eq('EH1 routed to December', pg_temp.row206(v_late), 'approved/' || pg_temp.p(0) || '/routed_cost');
  PERFORM pg_temp.eq('EH1 audit carries the placement', (SELECT metadata->'costing'->>'costing_period_basis' FROM public.audit_logs
    WHERE entity_id = v_late::text AND action = 'manufacturing.production_input.approve'), 'routed_cost');
  PERFORM pg_temp.eq('EH1 no accounting period for December', EXISTS (SELECT 1 FROM public.accounting_periods
    WHERE org_id = '52090209-0000-0000-0000-0000000000a1' AND pg_temp.p(0) BETWEEN start_date AND end_date), false);
  -- November untouched: still the current approved version, same outputs, no gate (its fingerprint does not read the input).
  PERFORM pg_temp.eq('EH1 Nov current', (pg_temp.cur('H', 1, 1)).id, v_nov);
  PERFORM pg_temp.eq('EH1 Nov state', (pg_temp.cur('H', 1, 1)).state, 'approved');
  PERFORM pg_temp.eq('EH1 Nov outputs', (SELECT md5(outputs::text) FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_nov), v_fp);
  PERFORM pg_temp.eq('EH1 Nov gates', pg_temp.gates(v_nov), '');
  PERFORM pg_temp.calc('EH1 Nov recalculation is unchanged', 'H', 1, 1);
  PERFORM pg_temp.eq('EH1 Nov still one version', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_calcs_209
    WHERE mo_id = pg_temp.id('H') AND stage_id = pg_temp.st(1) AND period_start = pg_temp.p(1)), 1::bigint);
  -- December with the late labor.
  v := pg_temp.calc('EH1 Dec with late', 'H', 1, 0);
  v_dec := (v->>'id')::uuid;
  PERFORM pg_temp.eq('EH1 Dec to with late', (v->'outputs'->>'to')::numeric, 1071000::numeric);
  PERFORM pg_temp.eq('EH1 Dec ewip with late', (v->'outputs'->>'ewip')::numeric, 126500::numeric);
  PERFORM pg_temp.eq('EH1 Dec labor load', (SELECT sum(amount_cents) FROM wardah_internal.mfg_stage_cost_lines_209
    WHERE calc_id = v_dec AND line_kind = 'load' AND component = 'labor'), 220500::numeric);
  PERFORM pg_temp.keep('H.dec', v_dec);
  RAISE NOTICE 'LC213_EH1_OK';
END
$eh1$;

-- ---------------------------------------------------------------------
-- 2. EH1c (E1-6): the stage has no units in December: the routed 300.00 is a pending period variance there.
-- ---------------------------------------------------------------------
DO $eh1c$
DECLARE
  v jsonb;
  v_late uuid;
BEGIN
  PERFORM pg_temp.mo('HC', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('HC', 1, 1000, 1000, 0);
  PERFORM pg_temp.wip('HC', 1, 0);
  v_late := pg_temp.sinp('HC', 1, 1, 'WC-M3', 'labor_hours', 60);
  PERFORM pg_temp.tr('EH1c approve late labor', 'input', v_late);
  PERFORM pg_temp.eq('EH1c routed', pg_temp.row206(v_late), 'approved/' || pg_temp.p(0) || '/routed_cost');
  PERFORM pg_temp.count('HC', 1, 0, 0, 0, 0);
  v := pg_temp.calc('EH1c Dec', 'HC', 1, 0);
  PERFORM pg_temp.eq('EH1c variance', v->'variances'->0->>'amount_cents' || '/' || (v->'variances'->0->>'category') || '/'
                     || (v->'variances'->0->>'state'), '30000/conversion/pending');
  PERFORM pg_temp.eq('EH1c accounted', (v->'outputs'->>'accounted')::numeric, 0::numeric);
  RAISE NOTICE 'LC213_EH1C_OK';
END
$eh1c$;

-- ---------------------------------------------------------------------
-- 3. Q-A (E1-3): November is closed in accounting only (its calculation is not approved): the late record of 100 is
--    costed in November and November is 13,500.00 / 1,250.00. The accounting close freezes nothing in 213.
-- ---------------------------------------------------------------------
DO $qa$
DECLARE
  v jsonb;
  v_r uuid;
  v_late uuid;
BEGIN
  INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
  VALUES ('52090209-0000-0000-0000-0000000000a1', to_char(pg_temp.p(1), 'YYYY-MM'), 'LC213 November', 'month', pg_temp.p(1),
          pg_temp.pend(1), extract(year FROM pg_temp.p(1))::integer, 'closed');
  PERFORM pg_temp.mo('QA', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('QA', 1, 1);
  PERFORM pg_temp.move('QA', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.rec('QA', 1, 1, 800, 0);
  PERFORM pg_temp.mv('QA', 1, 1, 'backflush', 900, 10000.00, v_r);
  PERFORM pg_temp.inp('QA', 1, 1, 'WC-M3', 'labor_hours', 570);
  PERFORM pg_temp.inp('QA', 1, 1, 'WC-E1', 'machine_hours', 57);
  PERFORM pg_temp.inp('QA', 1, 1, 'WC-M1', 'machine_hours', 10);
  PERFORM pg_temp.count('QA', 1, 1, 100, 100, 50);
  -- Without the late record November cannot balance (1,000 <> 800 + 100).
  PERFORM pg_temp.calc('Q-A without the late record', 'QA', 1, 1, 'STAGE_COST_UNITS_UNBALANCED');
  v_late := pg_temp.srec('QA', 1, 1, 100);
  PERFORM pg_temp.tr('Q-A approve the late record', 'record', v_late);
  PERFORM pg_temp.eq('Q-A costed in November', pg_temp.row206(v_late), 'approved/' || pg_temp.p(1) || '/execution');
  v := pg_temp.calc('Q-A Nov', 'QA', 1, 1);
  PERFORM pg_temp.eq('Q-A to', (v->'outputs'->>'to')::numeric, 1350000::numeric);
  PERFORM pg_temp.eq('Q-A ewip', (v->'outputs'->>'ewip')::numeric, 125000::numeric);
  PERFORM pg_temp.keep('QA.late', v_late);
  RAISE NOTICE 'LC213_QA_OK';
END
$qa$;

-- ---------------------------------------------------------------------
-- 4. Q-B (E1-4): November approved with 200 in WIP; the late record of 100 needs an approved reconciliation; the
--    recorder cannot approve it, Org Admin cannot (explicit grant); with it December is 10,430.00 / 1,245.00; a
--    December count of 200 makes the route unprovable (STAGE_COST_UNITS_UNBALANCED, nothing written).
-- ---------------------------------------------------------------------
DO $qb$
DECLARE
  v jsonb;
  v_r uuid;
  v_late uuid;
  v_q1 uuid;
  v_q2 uuid;
  v_dec uuid;
  v_cnt uuid;
  v_n bigint;
BEGIN
  PERFORM pg_temp.mo('QB', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('QB', 1, 1);
  PERFORM pg_temp.wip('QB', 1, 0);
  PERFORM pg_temp.move('QB', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.rec('QB', 1, 1, 800, 0);
  PERFORM pg_temp.mv('QB', 1, 1, 'backflush', 800, 10000.00, v_r);
  PERFORM pg_temp.inp('QB', 1, 1, 'WC-M3', 'labor_hours', 540);
  PERFORM pg_temp.inp('QB', 1, 1, 'WC-E1', 'machine_hours', 60);
  PERFORM pg_temp.count('QB', 1, 1, 200, 100, 50);
  v := pg_temp.calc('Q-B Nov', 'QB', 1, 1);
  PERFORM pg_temp.approve('Q-B Nov approve', (v->>'id')::uuid);
  v_late := pg_temp.srec('QB', 1, 1, 100);
  PERFORM pg_temp.keep('QB.late', v_late);
  -- No reconciliation: refused, nothing written.
  PERFORM pg_temp.tr('Q-B without reconciliation', 'record', v_late, 'approve', 'MFG_LATE_QTY_RECONCILIATION_REQUIRED: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('Q-B still submitted', pg_temp.row206(v_late), 'submitted/-/-');
  -- Recording: the normal key (member refused); an idempotent replay; the reason is mandatory.
  PERFORM pg_temp.recon('Q-B member records', v_late, 'MFG_LATE_PERMISSION_DENIED: manufacturing.late_quantity.record', 'member');
  PERFORM pg_temp.sc('counter', 'Q-B no reason', format('public.rpc_record_late_qty_reconciliation_213(%L, %L, ''  '', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_late), 'MFG_LATE_RECONCILIATION_REASON_REQUIRED');
  PERFORM pg_temp.sc('counter', 'Q-B no key', format('public.rpc_record_late_qty_reconciliation_213(%L, %L, ''x'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_late), 'MFG_LATE_IDEMPOTENCY_KEY_REQUIRED');
  v := pg_temp.sc('counter', 'Q-B record', format('public.rpc_record_late_qty_reconciliation_213(%L, %L, ''counted as WIP'', %L)',
    '52090209-0000-0000-0000-0000000000a1', v_late, '00000000-0000-0000-0000-0000000213b1'));
  v_q1 := (v->>'id')::uuid;
  PERFORM pg_temp.eq('Q-B pinned', (v->>'source_period_start') || '>' || (v->>'target_period_start') || ' units ' || (v->>'units')
                     || ' chain ' || jsonb_array_length(v->'source_chain') || ' ewip ' || (v->'source_chain'->0->>'ewip_units'),
                     pg_temp.p(1) || '>' || pg_temp.p(0) || ' units 100 chain 1 ewip 200');
  PERFORM pg_temp.eq('Q-B replay', (pg_temp.sc('counter', 'Q-B replay', format(
    'public.rpc_record_late_qty_reconciliation_213(%L, %L, ''counted as WIP'', %L)', '52090209-0000-0000-0000-0000000000a1', v_late,
    '00000000-0000-0000-0000-0000000213b1'))->>'replayed')::boolean, true);
  PERFORM pg_temp.sc('counter', 'Q-B key reused', format('public.rpc_record_late_qty_reconciliation_213(%L, %L, ''other'', %L)',
    '52090209-0000-0000-0000-0000000000a1', v_late, '00000000-0000-0000-0000-0000000213b1'), 'MFG_LATE_IDEMPOTENCY_CONFLICT');
  -- A second reconciliation of the same record, recorded by the checker, who then tries to approve it.
  v_q2 := (pg_temp.recon('Q-B checker records', v_late, 'OK', 'checker')->>'id')::uuid;
  PERFORM pg_temp.rdec('Q-B self-approval', v_q2, 'approve', 'MFG_LATE_RECONCILIATION_INVALID: self-approval', 'checker');
  PERFORM pg_temp.rdec('Q-B Org Admin approves', v_q1, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED: manufacturing.late_quantity.approve', 'admin');
  PERFORM pg_temp.rdec('Q-B approver of another key', v_q1, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED', 'appr');
  PERFORM pg_temp.rdec('Q-B bad action', v_q1, 'accept', 'MFG_LATE_ACTION_INVALID');
  PERFORM pg_temp.rdec('Q-B reject without reason', v_q2, 'reject', 'MFG_LATE_RECONCILIATION_REASON_REQUIRED');
  PERFORM pg_temp.rdec('Q-B approve', v_q1);
  PERFORM pg_temp.eq('Q-B approved', (pg_temp.rc(v_q1)).status || '/' || ((pg_temp.rc(v_q1)).decided_by = pg_temp.uid('pva')), 'approved/true');
  PERFORM pg_temp.rdec('Q-B a second live one', v_q2, 'approve', 'MFG_LATE_RECONCILIATION_INVALID: live reconciliation exists');
  PERFORM pg_temp.rdec('Q-B reject the duplicate', v_q2, 'reject', 'OK', 'pva', 'duplicate');
  PERFORM pg_temp.rdec('Q-B decided twice', v_q1, 'approve', 'MFG_LATE_RECONCILIATION_INVALID: approved');
  PERFORM pg_temp.eq('Q-B audit rows', (SELECT string_agg(action, ',' ORDER BY action) FROM public.audit_logs
    WHERE entity_type = 'mfg_late_qty_reconciliation' AND entity_id IN (v_q1::text, v_q2::text)),
    'manufacturing.late_quantity.approve,manufacturing.late_quantity.record,manufacturing.late_quantity.record,manufacturing.late_quantity.reject');
  -- The record is approved through the reconciliation: costed in December; the reconciliation is consumed.
  v := pg_temp.tr('Q-B approve the record', 'record', v_late);
  PERFORM pg_temp.eq('Q-B costed in December', pg_temp.row206(v_late), 'approved/' || pg_temp.p(0) || '/reconciled_qty');
  PERFORM pg_temp.eq('Q-B linked', (SELECT late_qty_reconciliation_id FROM wardah_internal.mfg_production_records_206 WHERE id = v_late), v_q1);
  PERFORM pg_temp.eq('Q-B consumed', (pg_temp.rc(v_q1)).consumed_at IS NOT NULL, true);
  -- December: 200 + 600 = (600 + the late 100) + 100; material 6,000.00 (700 kg: the cumulative pair is 1,500 / 1,500).
  PERFORM pg_temp.move('QB', 'start', NULL, 1, 0, 600);
  v_r := pg_temp.rec('QB', 1, 0, 600, 0);
  PERFORM pg_temp.mv('QB', 1, 0, 'backflush', 700, 6000.00, v_r);
  PERFORM pg_temp.inp('QB', 1, 0, 'WC-M3', 'labor_hours', 381);
  PERFORM pg_temp.inp('QB', 1, 0, 'WC-E1', 'machine_hours', 36);
  PERFORM pg_temp.inp('QB', 1, 0, 'WC-M1', 'machine_hours', 10);
  v_cnt := pg_temp.count('QB', 1, 0, 100, 100, 50);
  v := pg_temp.calc('Q-B Dec', 'QB', 1, 0);
  v_dec := (v->>'id')::uuid;
  PERFORM pg_temp.eq('Q-B Dec to', (v->'outputs'->>'to')::numeric, 1043000::numeric);
  PERFORM pg_temp.eq('Q-B Dec ewip', (v->'outputs'->>'ewip')::numeric, 124500::numeric);
  PERFORM pg_temp.eq('Q-B Dec gates', pg_temp.gates(v_dec), '');
  -- December counted 200 instead: the route is not proven; no new version.
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE mo_id = pg_temp.id('QB');
  PERFORM pg_temp.count('QB', 1, 0, 200, 100, 50, v_cnt);
  PERFORM pg_temp.calc('Q-B Dec count 200', 'QB', 1, 0, 'STAGE_COST_UNITS_UNBALANCED');
  PERFORM pg_temp.eq('Q-B nothing written', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE mo_id = pg_temp.id('QB')), v_n);
  RAISE NOTICE 'LC213_QB_OK';
END
$qb$;

-- ---------------------------------------------------------------------
-- 5. Automatic issue on the costing period's WIP log (§4.6). RESIN is 0.5 kg per good unit, backflushed on approval.
--    5a E1-2 / EH1b path A / EH4: November not approved: the late record of 100 is costed in November and its 50 kg hit
--       November's log at the posting-time AVCO (10.40 -> 520.00); no stock entry is dated earlier and no earlier
--       valuation changes; the C7 pair of November is 450 / 450.
--    5b EH1b path B: November approved: through a reconciliation the record and its 50 kg are both in December (Nov
--       400 / 400, Dec 450 / 450: no variance in either period).
--    5c E1-5 / E2 row 2: November's log closed, calculation not approved: a record with an automatic issue is refused
--       MFG_LATE_QTY_WIP_ROW_CLOSED with no trace; a record without one and a labor input are costed in November.
--    5d §4.6 / Q5: an earlier month with no log: MFG_LATE_QTY_WIP_ROW_MISSING, no log created; the current month keeps
--       the 211 automatic open.
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.resin_sle(p_ids uuid[] DEFAULT NULL) RETURNS text LANGUAGE sql AS $fn$
  SELECT count(*)::text || ':' || md5(string_agg(id::text || '=' || valuation_rate::text || '@' || posting_date::text || '/'
                                                 || qty_after_transaction::text || '/' || stock_value::text, ',' ORDER BY id))
  FROM public.stock_ledger_entries WHERE product_id = '52090209-0000-0000-0000-0000000002f2' AND (p_ids IS NULL OR id = ANY (p_ids)) $fn$;
DO $bf$
DECLARE
  v jsonb;
  v_r uuid;
  v_late uuid;
  v_q uuid;
  v_sle text;
  v_ids uuid[];
  v_m wardah_internal.mfg_issue_movements_207;
  v_n bigint;
  v_today date := wardah_internal.org_local_date_212('52090209-0000-0000-0000-0000000000a1', now());
BEGIN
  -- 5a: path A.
  PERFORM pg_temp.mo_bf('BA');
  PERFORM pg_temp.wip('BA', 1, 1);
  PERFORM pg_temp.wip('BA', 1, 0);
  v_r := pg_temp.srec('BA', 1, 1, 800);
  v := pg_temp.tr('BA approve 800', 'record', v_r);
  PERFORM pg_temp.eq('BA 800 costed in November', pg_temp.row206(v_r), 'approved/' || pg_temp.p(1) || '/execution');
  PERFORM pg_temp.eq('BA 800 issued to November', (v->'backflush'->>'stage_wip_log_id')::uuid, pg_temp.wip_id('BA', 1, 1));
  PERFORM pg_temp.eq('BA pair before', pg_temp.pair('BA', 1), '400.000000/400.000000/none');
  v_late := pg_temp.srec('BA', 1, 1, 100);
  v_ids := ARRAY(SELECT id FROM public.stock_ledger_entries WHERE product_id = '52090209-0000-0000-0000-0000000002f2');
  v_sle := pg_temp.resin_sle(v_ids);
  v := pg_temp.tr('BA approve the late 100', 'record', v_late);
  PERFORM pg_temp.eq('E1-2 costed in November', pg_temp.row206(v_late), 'approved/' || pg_temp.p(1) || '/execution');
  SELECT * INTO v_m FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = v_late AND kind = 'backflush';
  PERFORM pg_temp.eq('E1-2 issue on November''s log', v_m.stage_wip_log_id, pg_temp.wip_id('BA', 1, 1));
  PERFORM pg_temp.eq('E1-2 December''s log untouched', (SELECT cost_material FROM public.stage_wip_log WHERE id = pg_temp.wip_id('BA', 1, 0)), 0::numeric);
  PERFORM pg_temp.eq('EH4 50 kg at posting AVCO', v_m.quantity || ' kg = ' || round(v_m.value, 2), '50.000000 kg = 520.00');
  PERFORM pg_temp.eq('EH4 November log material', (SELECT cost_material FROM public.stage_wip_log WHERE id = pg_temp.wip_id('BA', 1, 1)), 4680::numeric);
  PERFORM pg_temp.eq('EH4 posting date is today', v_m.posting_date, v_today);
  PERFORM pg_temp.eq('EH4 no stock entry dated earlier', (SELECT count(*) FROM public.stock_ledger_entries
    WHERE product_id = '52090209-0000-0000-0000-0000000002f2' AND posting_date < v_today), 0::bigint);
  PERFORM pg_temp.eq('EH4 earlier entries unchanged', pg_temp.resin_sle(v_ids), v_sle);
  PERFORM pg_temp.eq('EH4 one new entry', (SELECT count(*) FROM public.stock_ledger_entries
    WHERE product_id = '52090209-0000-0000-0000-0000000002f2' AND id <> ALL (v_ids)), 1::bigint);
  PERFORM pg_temp.eq('EH1b path A November', pg_temp.pair('BA', 1), '450.000000/450.000000/none');

  -- 5b: path B.
  PERFORM pg_temp.mo_bf('BB');
  PERFORM pg_temp.wip('BB', 1, 1);
  PERFORM pg_temp.wip('BB', 1, 0);
  PERFORM pg_temp.move('BB', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.srec('BB', 1, 1, 800);
  PERFORM pg_temp.tr('BB approve 800', 'record', v_r);
  PERFORM pg_temp.count('BB', 1, 1, 200, 100, 50);
  v := pg_temp.calc('BB Nov', 'BB', 1, 1);
  PERFORM pg_temp.eq('BB Nov gates', pg_temp.gates((v->>'id')::uuid), '');
  PERFORM pg_temp.approve('BB Nov approve', (v->>'id')::uuid);
  v_late := pg_temp.srec('BB', 1, 1, 100);
  v_sle := pg_temp.resin_sle();
  PERFORM pg_temp.tr('BB without reconciliation', 'record', v_late, 'approve', 'MFG_LATE_QTY_RECONCILIATION_REQUIRED');
  PERFORM pg_temp.eq('BB refused: no stock entry', pg_temp.resin_sle(), v_sle);
  PERFORM pg_temp.eq('BB refused: no issue', (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = v_late), 0::bigint);
  v_q := (pg_temp.recon('BB reconciliation', v_late)->>'id')::uuid;
  PERFORM pg_temp.rdec('BB reconciliation approve', v_q);
  v := pg_temp.tr('BB approve the late 100', 'record', v_late);
  PERFORM pg_temp.eq('EH1b path B costed in December', pg_temp.row206(v_late), 'approved/' || pg_temp.p(0) || '/reconciled_qty');
  PERFORM pg_temp.eq('EH1b path B issue on December''s log', (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207
    WHERE record_id = v_late AND kind = 'backflush'), pg_temp.wip_id('BB', 1, 0));
  PERFORM pg_temp.eq('EH1b path B November', pg_temp.pair('BB', 1), '400.000000/400.000000/none');
  PERFORM pg_temp.eq('EH1b path B December', pg_temp.pair('BB', 0), '450.000000/450.000000/none');
  -- November's approved calculation and the 209 gather are consistent with it (no invariant refusal, no new version).
  PERFORM pg_temp.calc('BB Nov unchanged', 'BB', 1, 1);
  PERFORM pg_temp.eq('BB Nov one version', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_calcs_209
    WHERE mo_id = pg_temp.id('BB') AND period_start = pg_temp.p(1)), 1::bigint);

  -- 5c: November's log closed.
  PERFORM pg_temp.mo_bf('BC');
  PERFORM pg_temp.close_wip(pg_temp.wip('BC', 1, 1));
  v_late := pg_temp.srec('BC', 1, 1, 100);
  v_sle := pg_temp.resin_sle();
  PERFORM pg_temp.tr('E1-5 automatic issue into a closed log', 'record', v_late, 'approve', 'MFG_LATE_QTY_WIP_ROW_CLOSED: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('E1-5 no stock entry', pg_temp.resin_sle(), v_sle);
  PERFORM pg_temp.eq('E1-5 no issue', (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.id('BC')), 0::bigint);
  PERFORM pg_temp.eq('E1-5 still submitted', pg_temp.row206(v_late), 'submitted/-/-');
  PERFORM pg_temp.mo('HC5', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.close_wip(pg_temp.wip('HC5', 1, 1));
  v_r := pg_temp.srec('HC5', 1, 1, 100);
  v := pg_temp.tr('E1-5 record without an automatic issue', 'record', v_r);
  PERFORM pg_temp.eq('E1-5 costed in November', pg_temp.row206(v_r), 'approved/' || pg_temp.p(1) || '/execution');
  PERFORM pg_temp.eq('E1-5 manual: nothing issued', v->'backflush'->>'mode', 'manual');
  v_r := pg_temp.sinp('HC5', 1, 1, 'WC-M3', 'labor_hours', 8);
  PERFORM pg_temp.tr('E2 labor with the log closed', 'input', v_r);
  PERFORM pg_temp.eq('E2 labor costed in November', pg_temp.row206(v_r), 'approved/' || pg_temp.p(1) || '/execution');

  -- 5d: an earlier month with no log; the current month.
  PERFORM pg_temp.mo_bf('BM');
  PERFORM pg_temp.wip('BM', 1, 0);
  v_late := pg_temp.srec('BM', 1, 1, 100);
  SELECT count(*) INTO v_n FROM public.stage_wip_log WHERE mo_id = pg_temp.id('BM');
  PERFORM pg_temp.tr('Q5 no log for November', 'record', v_late, 'approve', 'MFG_LATE_QTY_WIP_ROW_MISSING: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('Q5 no log created', (SELECT count(*) FROM public.stage_wip_log WHERE mo_id = pg_temp.id('BM')), v_n);
  PERFORM pg_temp.mo_bf('BN');
  PERFORM pg_temp.close_wip(pg_temp.wip('BN', 1, 1));
  v_r := pg_temp.srec('BN', 1, 0, 100);
  v := pg_temp.tr('current month: 211 automatic open', 'record', v_r);
  PERFORM pg_temp.eq('current month costed', pg_temp.row206(v_r), 'approved/' || pg_temp.p(0) || '/execution');
  PERFORM pg_temp.eq('current month log opened', (SELECT period_start || '/' || is_closed FROM public.stage_wip_log
    WHERE id = (v->'backflush'->>'stage_wip_log_id')::uuid), pg_temp.p(0) || '/false');
  RAISE NOTICE 'LC213_BACKFLUSH_OK';
END
$bf$;

-- Runs p_sql as the owner and requires p_expected in SQLSTATE:message; nothing it did survives.
CREATE FUNCTION pg_temp.owner_fails(p_label text, p_sql text, p_expected text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_got text := 'OK';
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'LC213_OWNER_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
END
$fn$;

-- ---------------------------------------------------------------------
-- 6. E1-7: the costing period is written once, with the approval, and never changes, even for the owner.
-- ---------------------------------------------------------------------
DO $immutable$
DECLARE
  v_s uuid;
BEGIN
  PERFORM pg_temp.owner_fails('owner moves a costing period', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET costing_period_start = %L WHERE id = %L', pg_temp.p(1), pg_temp.id('H.late')),
    '55000:MFG_COSTING_PERIOD_IMMUTABLE');
  PERFORM pg_temp.owner_fails('owner changes a basis', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET costing_period_basis = ''execution'' WHERE id = %L', pg_temp.id('H.late')),
    'MFG_COSTING_PERIOD_IMMUTABLE');
  PERFORM pg_temp.owner_fails('owner unlinks a reconciliation', format(
    'UPDATE wardah_internal.mfg_production_records_206 SET late_qty_reconciliation_id = NULL, costing_period_basis = ''execution'' WHERE id = %L',
    pg_temp.id('QB.late')), 'MFG_COSTING_PERIOD_IMMUTABLE');
  PERFORM pg_temp.owner_fails('owner clears a costing period', format(
    'UPDATE wardah_internal.mfg_production_records_206 SET costing_period_start = NULL, costing_period_basis = NULL, late_qty_reconciliation_id = NULL WHERE id = %L',
    pg_temp.id('QB.late')), 'MFG_COSTING_PERIOD_IMMUTABLE');
  PERFORM pg_temp.owner_fails('owner inserts a placed row', format(
    'INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
       input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start, late_by_days,
       is_late, status, recorded_by, idempotency_key, costing_period_start, costing_period_basis)
     SELECT org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id, input_kind, activity, 1, executed_from, executed_to,
       calendar_id, execution_local_date, execution_period_start, 0, false, ''draft'', recorded_by, gen_random_uuid(), %L, ''routed_cost''
     FROM wardah_internal.mfg_production_inputs_206 WHERE id = %L', pg_temp.p(0), pg_temp.id('H.late')), 'MFG_COSTING_PERIOD_IMMUTABLE');
  v_s := pg_temp.sinp('H', 1, 0, 'WC-M3', 'labor_hours', 1);
  PERFORM pg_temp.owner_fails('owner places a submitted row', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET costing_period_start = %L, costing_period_basis = ''execution'' WHERE id = %L',
    pg_temp.p(0), v_s), 'MFG_COSTING_PERIOD_IMMUTABLE');
  PERFORM pg_temp.owner_fails('owner approves without a costing period', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET status = ''approved'', decided_by = %L, decided_at = now() WHERE id = %L',
    pg_temp.uid('checker'), v_s), 'MFG_COSTING_PERIOD_MISSING');
  PERFORM pg_temp.owner_fails('a costing period before the execution period', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET status = ''approved'', decided_by = %L, decided_at = now(),
       costing_period_start = %L, costing_period_basis = ''execution'' WHERE id = %L',
    pg_temp.uid('checker'), pg_temp.p(1), v_s), 'mfg_production_inputs_206_costing_213');
  PERFORM pg_temp.owner_fails('an input with a reconciliation basis', format(
    'UPDATE wardah_internal.mfg_production_inputs_206 SET status = ''approved'', decided_by = %L, decided_at = now(),
       costing_period_start = %L, costing_period_basis = ''reconciled_qty'' WHERE id = %L',
    pg_temp.uid('checker'), pg_temp.p(0), v_s), 'mfg_production_inputs_206_costing_213');
  PERFORM pg_temp.eq('placement unchanged', pg_temp.row206(pg_temp.id('H.late')), 'approved/' || pg_temp.p(0) || '/routed_cost');
  RAISE NOTICE 'LC213_IMMUTABLE_OK';
END
$immutable$;

-- ---------------------------------------------------------------------
-- 7. §4.5 (Q4, Q6): corrections stay in the original's costing period, refused when it is frozen; a correction of a
--    reconciled record keeps its reconciliation and cannot exceed it; 209 counts and moves never enter a frozen period.
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.correct(p_label text, p_record uuid, p_good numeric) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb; v_id uuid;
BEGIN
  -- The order existed before its records (206 refuses an execution before the order's cost-policy pin): owner fixture.
  ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
  UPDATE wardah_internal.mo_cost_policy_pins SET pinned_on = pg_temp.p(6)
   WHERE mo_id = (SELECT mo_id FROM wardah_internal.mfg_production_records_206 WHERE id = p_record) AND pinned_on > pg_temp.p(6);
  ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
  v := pg_temp.sc('counter', p_label || ' (record)', format('public.rpc_correct_production_record_207(%L, %L, %s, 0, ''miscount'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', p_record, p_good));
  v_id := COALESCE((v->>'correction_record_id')::uuid, (v->'correction'->>'id')::uuid, (v->>'id')::uuid);
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = v_id) = 'draft' THEN
    PERFORM pg_temp.tr(p_label || ' (submit)', 'record', v_id, 'submit', 'OK', 'counter');
  END IF;
  RETURN v_id;
END
$fn$;
DO $corrections$
DECLARE
  v jsonb;
  v_r uuid;
  v_c uuid;
  v_cnt jsonb;
BEGIN
  -- A correction of a record of a frozen period.
  PERFORM pg_temp.mo('CR', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('CR', 1, 1);
  PERFORM pg_temp.wip('CR', 1, 0);
  PERFORM pg_temp.move('CR', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.srec('CR', 1, 1, 800);
  PERFORM pg_temp.tr('CR approve 800', 'record', v_r);
  PERFORM pg_temp.count('CR', 1, 1, 200, 100, 50);
  v := pg_temp.calc('CR Nov', 'CR', 1, 1);
  PERFORM pg_temp.approve('CR Nov approve', (v->>'id')::uuid);
  v_c := pg_temp.correct('Q6 correction', v_r, 790);
  PERFORM pg_temp.tr('Q6 frozen period', 'record', v_c, 'approve', 'MFG_LATE_CORRECTION_PERIOD_FROZEN: ' || pg_temp.p(1), 'checker', 'late correction');
  PERFORM pg_temp.eq('Q6 correction still submitted', (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = v_c), 'submitted');
  PERFORM pg_temp.eq('Q6 original current', (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = v_r), 'approved');
  -- A correction of a record of an open period: costed in the original's period.
  PERFORM pg_temp.mo('CR2', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('CR2', 1, 1);
  v_r := pg_temp.srec('CR2', 1, 1, 800);
  PERFORM pg_temp.tr('CR2 approve 800', 'record', v_r);
  v_c := pg_temp.correct('CR2 correction', v_r, 790);
  PERFORM pg_temp.tr('CR2 approve the correction', 'record', v_c, 'approve', 'OK', 'checker', 'late correction');
  PERFORM pg_temp.eq('CR2 correction placed with its original', pg_temp.row206(v_c), 'approved/' || pg_temp.p(1) || '/execution');
  -- A correction of the reconciled Q-B record (100 units, costed in December through its reconciliation).
  v_c := pg_temp.correct('Q-B correction up', pg_temp.id('QB.late'), 110);
  PERFORM pg_temp.tr('Q-B correction above the reconciliation', 'record', v_c, 'approve', 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED: correction',
                     'checker', 'late correction');
  PERFORM pg_temp.tr('Q-B correction withdrawn', 'record', v_c, 'withdraw', 'OK', 'counter', 'typo');
  v_c := pg_temp.correct('Q-B correction down', pg_temp.id('QB.late'), 90);
  PERFORM pg_temp.tr('Q-B correction below', 'record', v_c, 'approve', 'OK', 'checker', 'late correction');
  PERFORM pg_temp.eq('Q-B correction keeps December and the reconciliation', pg_temp.row206(v_c) || '/'
    || ((SELECT late_qty_reconciliation_id FROM wardah_internal.mfg_production_records_206 WHERE id = v_c)
        = (SELECT late_qty_reconciliation_id FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('QB.late'))),
    'approved/' || pg_temp.p(0) || '/reconciled_qty/true');
  -- A 209 count of a frozen period cannot be approved; a move into it cannot be recorded.
  v_cnt := pg_temp.sc('counter', 'Q4 count in frozen November', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, 150, 100, 50, %L, %L, ''recount'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('CR'), pg_temp.st(1), pg_temp.p(1), pg_temp.pend(1), (pg_temp.cur('CR', 1, 1)).count_id));
  PERFORM pg_temp.sc('checker', 'Q4 count approval in frozen November', format('public.rpc_decide_stage_period_count_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_cnt->>'id'), 'MFG_LATE_QTY_PERIOD_FROZEN: ' || pg_temp.p(1));
  PERFORM pg_temp.mv213('Q4 move into frozen November', 'CR', 1, pg_temp.p(1), 10, 'LC213-Q4', NULL, 'MFG_LATE_QTY_PERIOD_FROZEN: ' || pg_temp.p(1));
  RAISE NOTICE 'LC213_CORRECTIONS_OK';
END
$corrections$;

-- ---------------------------------------------------------------------
-- 8. Q1: rows approved before 213 keep no costing period: one that is not late is read in its execution period; one
--    that is late by the 209 definition is refused STAGE_COST_LATE_LEGACY_ENTRY (never placed automatically).
-- ---------------------------------------------------------------------
DO $legacy$
DECLARE
  v_c uuid;
BEGIN
  PERFORM pg_temp.eq('legacy record read in its execution period', (SELECT costing_period_start IS NULL
    FROM wardah_internal.mfg_production_records_206 WHERE mo_id = pg_temp.id('H') AND execution_period_start = pg_temp.p(1) AND good_quantity = 800), true);
  PERFORM pg_temp.eq('legacy November completed', ((pg_temp.cur('H', 1, 1)).outputs->'units'->>'completed')::numeric, 800::numeric);
  PERFORM pg_temp.mo('LG', 1, '[[10,1,"WC-E1"]]');
  v_c := pg_temp.frozen_month('LG', 1, 1000, 800, 200);
  PERFORM pg_temp.inp('LG', 1, 1, 'WC-M1', 'labor_hours', 1, now() + interval '1 minute');
  PERFORM pg_temp.calc('legacy late input', 'LG', 1, 1, 'STAGE_COST_LATE_LEGACY_ENTRY');
  PERFORM pg_temp.eq('legacy keeps the approved version', (pg_temp.cur('LG', 1, 1)).id, v_c);
  PERFORM pg_temp.mo('LG2', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('LG2', 1, 1);
  PERFORM pg_temp.move('LG2', 'start', NULL, 1, 1, 10);
  PERFORM pg_temp.rec('LG2', 1, 1, 10, 0, now() - interval '1 day', true);
  PERFORM pg_temp.count('LG2', 1, 1, 0, 0, 0);
  PERFORM pg_temp.calc('legacy record on a closed order', 'LG2', 1, 1, 'STAGE_COST_LATE_LEGACY_ENTRY');
  RAISE NOTICE 'LC213_LEGACY_OK';
END
$legacy$;

-- ---------------------------------------------------------------------
-- 9. The reference model's R1, R2 and R3 (amendments M1-M3), months November = P(2), December = P(1), January = P(0).
-- ---------------------------------------------------------------------
-- Units held by the live reconciliations of an order (approved and consumed, or approved with a target not frozen).
CREATE FUNCTION pg_temp.claimed(p_mo text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(units), 0) FROM wardah_internal.mfg_late_qty_reconciliations_213 x
  WHERE x.mo_id = pg_temp.id(p_mo) AND x.status = 'approved'
    AND (x.consumed_at IS NOT NULL OR NOT wardah_internal.mfg_costing_frozen_213(x.mo_id, x.stage_id, x.target_period_start)) $fn$;
DO $r1$
DECLARE
  v jsonb;
  v_l uuid;
  v_q uuid;
BEGIN
  -- R1: November 200 in WIP, December 0: the units were consumed before January.
  PERFORM pg_temp.mo('R1', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R1', 2, 1000, 800, 200);
  PERFORM pg_temp.frozen_month('R1', 1, 0, 200, 0);
  v_l := pg_temp.srec('R1', 1, 2, 150);
  PERFORM pg_temp.recon('R1 December WIP 0', v_l, 'MFG_LATE_RECONCILIATION_SOURCE_DEPLETED: ' || pg_temp.p(1));
  PERFORM pg_temp.tr('R1 record without reconciliation', 'record', v_l, 'approve', 'MFG_LATE_QTY_RECONCILIATION_REQUIRED: ' || pg_temp.p(2));
  PERFORM pg_temp.eq('R1 nothing recorded', (SELECT count(*) FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE record_id = v_l), 0::bigint);
  -- January would balance numerically with the double-counted 150 (0 + 500 = 350 + 150): the reason M1 checks the chain.
  PERFORM pg_temp.wip('R1', 1, 0);
  PERFORM pg_temp.move('R1', 'start', NULL, 1, 0, 500);
  PERFORM pg_temp.rec('R1', 1, 0, 350, 0);
  PERFORM pg_temp.count('R1', 1, 0, 0, 0, 0);
  PERFORM pg_temp.calc('R1 January without the 150', 'R1', 1, 0, 'STAGE_COST_UNITS_UNBALANCED');
  BEGIN
    PERFORM pg_temp.rec('R1', 1, 0, 150, 0);
    PERFORM pg_temp.calc('R1 January with the 150 (probe)', 'R1', 1, 0);
    RAISE EXCEPTION 'LC213_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'LC213_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;

  -- R1c: December 120 in WIP: 150 refused (depleted), 100 accepted; January balances (120 + 500 = 520 + 100).
  PERFORM pg_temp.mo('R1C', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R1C', 2, 1000, 800, 200);
  PERFORM pg_temp.frozen_month('R1C', 1, 0, 80, 120);
  v_l := pg_temp.srec('R1C', 1, 2, 150);
  PERFORM pg_temp.recon('R1b December WIP 120 < 150', v_l, 'MFG_LATE_RECONCILIATION_SOURCE_DEPLETED: ' || pg_temp.p(1));
  v_l := pg_temp.srec('R1C', 1, 2, 100);
  v := pg_temp.recon('R1c December WIP 120 >= 100', v_l);
  v_q := (v->>'id')::uuid;
  PERFORM pg_temp.eq('R1c target and chain', (v->>'target_period_start') || ' ' || (SELECT string_agg((e->>'period') || '=' || (e->>'ewip_units'), ',')
    FROM jsonb_array_elements(v->'source_chain') e), pg_temp.p(0) || ' ' || pg_temp.p(2) || '=200,' || pg_temp.p(1) || '=120');
  PERFORM pg_temp.rdec('R1c approve', v_q);
  PERFORM pg_temp.tr('R1c approve the record', 'record', v_l);
  PERFORM pg_temp.eq('R1c costed in January', pg_temp.row206(v_l), 'approved/' || pg_temp.p(0) || '/reconciled_qty');
  PERFORM pg_temp.wip('R1C', 1, 0);
  PERFORM pg_temp.move('R1C', 'start', NULL, 1, 0, 500);
  PERFORM pg_temp.rec('R1C', 1, 0, 420, 0);
  PERFORM pg_temp.count('R1C', 1, 0, 100, 100, 50);
  v := pg_temp.calc('R1c January', 'R1C', 1, 0);
  PERFORM pg_temp.eq('R1c January units', (v->'outputs'->'units'->>'bwip') || '+' || (v->'outputs'->'units'->>'received') || '='
    || (v->'outputs'->'units'->>'completed') || '+' || (v->'outputs'->'units'->>'ewip'), '120+500=520+100');
  PERFORM pg_temp.approve('R1c January approve', (v->>'id')::uuid);
  RAISE NOTICE 'LC213_R1_OK';
END
$r1$;

DO $r2$
DECLARE
  v jsonb;
  v_l uuid;
  v_q1 uuid;
  v_q2 uuid;
BEGIN
  -- R2: the target is pinned; December froze in between: the record approval is refused TARGET_STALE with no trace.
  PERFORM pg_temp.mo('R2', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R2', 2, 1000, 800, 200);
  v_l := pg_temp.srec('R2', 1, 2, 100);
  v := pg_temp.recon('R2 reconciliation', v_l);
  v_q1 := (v->>'id')::uuid;
  PERFORM pg_temp.eq('R2 pinned target', (v->>'target_period_start')::date, pg_temp.p(1));
  PERFORM pg_temp.rdec('R2 approve Q1', v_q1);
  PERFORM pg_temp.eq('R2 Q1 holds 100', pg_temp.claimed('R2'), 100::numeric);
  PERFORM pg_temp.frozen_month('R2', 1, 0, 100, 100);
  PERFORM pg_temp.tr('R2 record after the target froze', 'record', v_l, 'approve', 'MFG_LATE_RECONCILIATION_TARGET_STALE: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('R2 record still submitted', pg_temp.row206(v_l), 'submitted/-/-');
  PERFORM pg_temp.eq('R2 Q1 not consumed', (pg_temp.rc(v_q1)).consumed_at IS NULL, true);
  PERFORM pg_temp.eq('R2 no issue result', (SELECT count(*) FROM wardah_internal.mfg_backflush_results_207 WHERE record_id = v_l), 0::bigint);
  PERFORM pg_temp.eq('R2 the dead reconciliation holds nothing', pg_temp.claimed('R2'), 0::numeric);
  -- A new reconciliation targets January through two months.
  v := pg_temp.recon('R2 new reconciliation', v_l);
  v_q2 := (v->>'id')::uuid;
  PERFORM pg_temp.eq('R2 Q2 target and chain', (v->>'target_period_start') || ' ' || jsonb_array_length(v->'source_chain'), pg_temp.p(0) || ' 2');
  PERFORM pg_temp.tr('R2 record before Q2 is approved', 'record', v_l, 'approve', 'MFG_LATE_RECONCILIATION_TARGET_STALE: ' || pg_temp.p(1));
  PERFORM pg_temp.rdec('R2 approve Q2', v_q2);
  PERFORM pg_temp.tr('R2 approve the record', 'record', v_l);
  PERFORM pg_temp.eq('R2 costed in January through Q2', pg_temp.row206(v_l) || '/'
    || ((SELECT late_qty_reconciliation_id FROM wardah_internal.mfg_production_records_206 WHERE id = v_l) = v_q2),
    'approved/' || pg_temp.p(0) || '/reconciled_qty/true');
  PERFORM pg_temp.eq('R2 Q2 holds 100', pg_temp.claimed('R2'), 100::numeric);
  -- The pinned values never change, even for the owner.
  PERFORM pg_temp.owner_fails('R2 owner moves a target', format(
    'UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET target_period_start = %L WHERE id = %L', pg_temp.p(1), v_q2),
    'MFG_LATE_RECONCILIATION_IMMUTABLE');
  PERFORM pg_temp.owner_fails('R2 owner edits a chain', format(
    'UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET source_chain = ''[]''::jsonb WHERE id = %L', v_q2),
    'MFG_LATE_RECONCILIATION_IMMUTABLE');
  PERFORM pg_temp.owner_fails('R2 owner un-consumes', format(
    'UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET consumed_at = NULL WHERE id = %L', v_q2), 'MFG_LATE_RECONCILIATION_IMMUTABLE');
  PERFORM pg_temp.owner_fails('R2 owner deletes', format('DELETE FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE id = %L', v_q1),
    'MFG_LATE_RECONCILIATION_IMMUTABLE');
  PERFORM set_config('client_min_messages', 'warning', true);
  PERFORM pg_temp.owner_fails('R2 owner truncates', 'TRUNCATE wardah_internal.mfg_late_qty_reconciliations_213 CASCADE',
    'MFG_LATE_RECONCILIATION_IMMUTABLE');
  PERFORM set_config('client_min_messages', 'notice', true);

  -- R2b: approving a reconciliation whose target froze.
  PERFORM pg_temp.mo('R2B', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R2B', 2, 1000, 800, 200);
  v_l := pg_temp.srec('R2B', 1, 2, 100);
  v_q1 := (pg_temp.recon('R2b reconciliation', v_l)->>'id')::uuid;
  PERFORM pg_temp.frozen_month('R2B', 1, 0, 100, 100);
  PERFORM pg_temp.rdec('R2b approve after the target froze', v_q1, 'approve', 'MFG_LATE_RECONCILIATION_TARGET_STALE: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('R2b still recorded', (pg_temp.rc(v_q1)).status, 'recorded');

  -- R2c (defensive): a pinned source calculation that is not the current one (owner injection with the guard off).
  PERFORM pg_temp.mo('R2C', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R2C', 2, 1000, 800, 200);
  v_l := pg_temp.srec('R2C', 1, 2, 100);
  v_q1 := (pg_temp.recon('R2c reconciliation', v_l)->>'id')::uuid;
  ALTER TABLE wardah_internal.mfg_late_qty_reconciliations_213 DISABLE TRIGGER mfg_late_qty_reconciliations_213_guard;
  UPDATE wardah_internal.mfg_late_qty_reconciliations_213
     SET source_chain = jsonb_set(source_chain, '{0,calc_id}', to_jsonb(gen_random_uuid()::text)) WHERE id = v_q1;
  ALTER TABLE wardah_internal.mfg_late_qty_reconciliations_213 ENABLE TRIGGER mfg_late_qty_reconciliations_213_guard;
  PERFORM pg_temp.rdec('R2c source changed', v_q1, 'approve', 'MFG_LATE_RECONCILIATION_SOURCE_CHANGED: ' || pg_temp.p(2));
  RAISE NOTICE 'LC213_R2_OK';
END
$r2$;

DO $r3$
DECLARE
  v_ra uuid; v_rb uuid; v_rc uuid; v_rd uuid;
  v_qa uuid; v_qb uuid; v_qc uuid;
BEGIN
  -- R3 (one session; the two-session race is in acceptance_213_concurrency.sh): 150 and 150 against 200.
  PERFORM pg_temp.mo('R3', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('R3', 1, 1000, 800, 200);
  v_ra := pg_temp.srec('R3', 1, 1, 150);
  v_rb := pg_temp.srec('R3', 1, 1, 150);
  v_rc := pg_temp.srec('R3', 1, 1, 50);
  v_rd := pg_temp.srec('R3', 1, 1, 1);
  v_qa := (pg_temp.recon('R3 QA', v_ra)->>'id')::uuid;
  v_qb := (pg_temp.recon('R3 QB (each fits alone)', v_rb)->>'id')::uuid;
  PERFORM pg_temp.rdec('R3 approve QA', v_qa);
  PERFORM pg_temp.rdec('R3 approve QB', v_qb, 'approve', 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED: ' || pg_temp.p(1));
  PERFORM pg_temp.eq('R3 claimed 150', pg_temp.claimed('R3'), 150::numeric);
  PERFORM pg_temp.rdec('R3 reject QB', v_qb, 'reject', 'OK', 'pva', 'over the ending WIP');
  v_qc := (pg_temp.recon('R3 QC 50', v_rc)->>'id')::uuid;
  PERFORM pg_temp.rdec('R3 approve QC', v_qc);
  PERFORM pg_temp.eq('R3 150 + 50 = 200', pg_temp.claimed('R3'), 200::numeric);
  PERFORM pg_temp.recon('R3 a third of 1 unit', v_rd, 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED: ' || pg_temp.p(1));
  PERFORM pg_temp.rdec('R3 a recorder without the explicit key', v_qb, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED', 'counter');
  -- The consumed ones keep holding: approving both records changes nothing in the cap.
  PERFORM pg_temp.tr('R3 approve RA', 'record', v_ra);
  PERFORM pg_temp.tr('R3 approve RC', 'record', v_rc);
  PERFORM pg_temp.eq('R3 still 200', pg_temp.claimed('R3'), 200::numeric);
  PERFORM pg_temp.tr('R3 RB has no approved reconciliation', 'record', v_rb, 'approve', 'MFG_LATE_QTY_RECONCILIATION_REQUIRED');
  RAISE NOTICE 'LC213_R3_OK';
END
$r3$;

-- ---------------------------------------------------------------------
-- 10. R4 / P2 (M5): one entry point for ordinary and late moves; the real date is kept; the reference is mandatory and
--     unique per organization among moves that are not rejected (case and spaces ignored); a look-alike needs a
--     documented confirmation; a move is never recorded or approved into a frozen period.
-- ---------------------------------------------------------------------
-- The SQLSTATE, message and DETAIL of a call as p_user (for the look-alike warning, whose DETAIL names the moves).
CREATE FUNCTION pg_temp.err(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_uid text := (SELECT id::text FROM sc_users WHERE k = p_user); v_state text; v_msg text; v_detail text;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb';
    v_msg := 'OK';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
  END;
  PERFORM set_config('role', 'none', true);
  RETURN COALESCE(v_state || ':', '') || v_msg || COALESCE(' | ' || NULLIF(v_detail, ''), '');
END
$fn$;
DO $moves$
DECLARE
  v jsonb;
  v_late uuid;
  v_120 uuid;
  v_130 uuid;
  v_got text;
  v_nov28 date := pg_temp.p(1) + 27;
BEGIN
  PERFORM pg_temp.mo('MV', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('MV', 1, 1000, 800, 200);
  PERFORM pg_temp.wip('MV', 1, 0);
  PERFORM pg_temp.mv213('R4 into frozen November', 'MV', 1, v_nov28, 40, 'TR-117', NULL, 'MFG_LATE_QTY_PERIOD_FROZEN: ' || pg_temp.p(1));
  PERFORM pg_temp.mv213('R4 late without a reference', 'MV', 0, v_nov28, 40, NULL, NULL, '22023:MFG_MOVE_SOURCE_REF_REQUIRED');
  PERFORM pg_temp.mv213('P2 ordinary without a reference', 'MV', 0, pg_temp.p(0), 40, NULL, NULL, 'MFG_MOVE_SOURCE_REF_REQUIRED');
  PERFORM pg_temp.mv213('P2 ordinary with a blank reference', 'MV', 0, pg_temp.p(0), 40, '   ', NULL, 'MFG_MOVE_SOURCE_REF_REQUIRED');
  v := pg_temp.mv213('R4 late move', 'MV', 0, v_nov28, 40, ' TR-117 ');
  v_late := (v->>'id')::uuid;
  PERFORM pg_temp.eq('R4 costed in December, real date kept', (v->>'period_start') || ' ' || (v->>'moved_on') || ' ' || (v->>'source_ref'),
                     pg_temp.p(0) || ' ' || v_nov28 || ' TR-117');
  PERFORM pg_temp.eq('R4 audit marks it late', (SELECT (metadata->>'late')::boolean FROM public.audit_logs
    WHERE entity_id = v_late::text AND action = 'manufacturing.stage_move.record'), true);
  PERFORM pg_temp.mv213('R4 same reference again (late)', 'MV', 0, v_nov28, 41, 'TR-117', 'shift B', '23505:MFG_MOVE_SOURCE_REF_DUPLICATE: TR-117');
  PERFORM pg_temp.mv213('P2 same reference on the ordinary path, case and spaces', 'MV', 0, pg_temp.p(0), 7, '  tr-117', NULL,
                        'MFG_MOVE_SOURCE_REF_DUPLICATE');
  PERFORM pg_temp.sc('checker', 'R4 approve the late move', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_late));
  PERFORM pg_temp.mv213('P2 the approved reference', 'MV', 0, pg_temp.p(0), 7, 'Tr-117', NULL, 'MFG_MOVE_SOURCE_REF_DUPLICATE');
  -- Ordinary then late with the same reference.
  PERFORM pg_temp.mv213('P2 ordinary TR-140', 'MV', 0, pg_temp.p(0), 3, 'TR-140');
  PERFORM pg_temp.mv213('P2 late TR-140', 'MV', 0, v_nov28, 4, 'tr-140', NULL, 'MFG_MOVE_SOURCE_REF_DUPLICATE');
  -- A rejected move frees its reference; the rejected record stays for audit.
  v_120 := (pg_temp.mv213('P2 TR-120', 'MV', 0, pg_temp.p(0), 40, 'TR-120')->>'id')::uuid;
  PERFORM pg_temp.sc('checker', 'P2 reject TR-120', format('public.rpc_decide_stage_move_209(%L, %L, ''reject'', ''wrong order'')',
    '52090209-0000-0000-0000-0000000000a1', v_120));
  PERFORM pg_temp.mv213('P2 TR-120 again', 'MV', 0, pg_temp.p(0), 41, 'TR-120');
  PERFORM pg_temp.eq('P2 both TR-120 rows kept', (SELECT string_agg(status, ',' ORDER BY recorded_at, status) FROM wardah_internal.mfg_stage_moves_209
    WHERE source_ref = 'TR-120'), 'recorded,rejected');
  -- Two shifts: same order, stage, date and units under different references.
  v_130 := (pg_temp.mv213('P2 shift A', 'MV', 0, pg_temp.p(0), 25, 'TR-130')->>'id')::uuid;
  v_got := pg_temp.err('counter', format('public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 25, %L, ''TR-131'', NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('MV'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0)));
  PERFORM pg_temp.eq('P2 look-alike warning', v_got, '55000:MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED | ' || v_130 || '=TR-130');
  v := pg_temp.mv213('P2 shift B confirmed', 'MV', 0, pg_temp.p(0), 25, 'TR-131', 'second shift, slip 2231');
  PERFORM pg_temp.eq('P2 confirmation kept', (v->>'similar_confirmation') || ' ' || (v->'similar_to_move_ids'->>0), 'second shift, slip 2231 ' || v_130);
  PERFORM pg_temp.eq('P2 confirmation audited', (SELECT new_data->>'confirmation' FROM public.audit_logs
    WHERE entity_id = v->>'id' AND action = 'manufacturing.stage_move.similar_confirmed'), 'second shift, slip 2231');
  -- The index refuses the owner's direct duplicate; the trigger refuses the owner's row without a reference.
  PERFORM pg_temp.owner_fails('P2 owner duplicate', format(
    'INSERT INTO wardah_internal.mfg_stage_moves_209 (org_id, mo_id, kind, to_stage_id, period_start, units, moved_on, recorded_by, idempotency_key, source_ref)
     VALUES (%L, %L, ''start'', %L, %L, 1, %L, %L, gen_random_uuid(), '' tr-130'')', '52090209-0000-0000-0000-0000000000a1', pg_temp.id('MV'),
    pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), pg_temp.uid('counter')), '23505');
  PERFORM pg_temp.owner_fails('P2 owner row without a reference', format(
    'INSERT INTO wardah_internal.mfg_stage_moves_209 (org_id, mo_id, kind, to_stage_id, period_start, units, moved_on, recorded_by, idempotency_key)
     VALUES (%L, %L, ''start'', %L, %L, 1, %L, %L, gen_random_uuid())', '52090209-0000-0000-0000-0000000000a1', pg_temp.id('MV'),
    pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), pg_temp.uid('counter')), 'MFG_MOVE_SOURCE_REF_REQUIRED');
  -- The 209 entry point is closed to clients.
  PERFORM pg_temp.sc('counter', 'P2 the 209 entry point', format(
    'public.rpc_record_stage_move_209(%L, %L, ''start'', NULL, %L, %L, 1, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('MV'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0)), '42501');
  -- A late move may not skip a month that is still open.
  PERFORM pg_temp.mo('MV2', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('MV2', 1, 1);
  PERFORM pg_temp.wip('MV2', 1, 0);
  PERFORM pg_temp.mv213('R4 late route over an open month', 'MV2', 0, v_nov28, 1, 'TR-150', NULL, 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD');
  -- A late transfer needs the source frozen too.
  PERFORM pg_temp.mo('MVT', 2, '[[10,1,"WC-E1"],[20,2,"WC-M1"]]');
  PERFORM pg_temp.wip('MVT', 1, 1);
  PERFORM pg_temp.wip('MVT', 2, 1);
  PERFORM pg_temp.wip('MVT', 2, 0);
  PERFORM pg_temp.count('MVT', 2, 1, 0, 0, 0);
  PERFORM pg_temp.approve('MVT stage 2 November', (pg_temp.calc('MVT stage 2 November', 'MVT', 2, 1)->>'id')::uuid);
  PERFORM pg_temp.mv213('R4 late transfer from an open source', 'MVT', 0, v_nov28, 1, 'TR-160', NULL, 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD',
                        'transfer', 1, 2);
  -- A move recorded before its period froze cannot be approved after.
  PERFORM pg_temp.mo('MVF', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('MVF', 1, 1);
  PERFORM pg_temp.move('MVF', 'start', NULL, 1, 1, 1000);
  v := pg_temp.mv213('MVF pending move', 'MVF', 1, pg_temp.p(1), 5, 'TR-170');
  PERFORM pg_temp.rec('MVF', 1, 1, 800, 0);
  PERFORM pg_temp.count('MVF', 1, 1, 200, 100, 50);
  PERFORM pg_temp.approve('MVF November', (pg_temp.calc('MVF November', 'MVF', 1, 1)->>'id')::uuid);
  PERFORM pg_temp.sc('checker', 'Q4 approval after the period froze', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v->>'id'), 'MFG_LATE_QTY_PERIOD_FROZEN: ' || pg_temp.p(1));
  -- Idempotency: the same key and arguments replay; another reference under the same key conflicts.
  v := pg_temp.sc('counter', 'P2 keyed', format('public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 2, %L, ''TR-180'', NULL, NULL, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('MV'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), '00000000-0000-0000-0000-0000000213a1'));
  PERFORM pg_temp.eq('P2 replay', (pg_temp.sc('counter', 'P2 replay', format(
    'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 2, %L, '' TR-180 '', NULL, NULL, %L)', '52090209-0000-0000-0000-0000000000a1',
    pg_temp.id('MV'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), '00000000-0000-0000-0000-0000000213a1'))->>'replayed')::boolean, true);
  PERFORM pg_temp.sc('counter', 'P2 key reused', format(
    'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 2, %L, ''TR-181'', NULL, NULL, %L)', '52090209-0000-0000-0000-0000000000a1',
    pg_temp.id('MV'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), '00000000-0000-0000-0000-0000000213a1'), 'STAGE_COST_IDEMPOTENCY_CONFLICT');
  RAISE NOTICE 'LC213_MOVES_OK';
END
$moves$;

-- ---------------------------------------------------------------------
-- 11. R5 (Q2, M6): an input, a record and a move approved on a done order each write one open effect row in the
--     approval's own transaction (a refused approval leaves none); the rows are append-only for every role until the
--     215 completion path settles them; reading needs the read key and the organization.
-- ---------------------------------------------------------------------
DO $effects$
DECLARE
  v jsonb;
  v_i uuid;
  v_r uuid;
  v_m uuid;
  v_e uuid;
BEGIN
  PERFORM pg_temp.mo('DN', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('DN', 1, 1000, 1000, 0);
  PERFORM pg_temp.wip('DN', 1, 0);
  ALTER TABLE public.manufacturing_orders DISABLE TRIGGER USER;
  UPDATE public.manufacturing_orders SET status = 'done' WHERE id = pg_temp.id('DN');
  ALTER TABLE public.manufacturing_orders ENABLE TRIGGER USER;
  v_i := pg_temp.sinp('DN', 1, 1, 'WC-M3', 'labor_hours', 8);
  PERFORM pg_temp.tr('R5 late labor on a done order', 'input', v_i);
  PERFORM pg_temp.eq('R5 labor routed to December', pg_temp.row206(v_i), 'approved/' || pg_temp.p(0) || '/routed_cost');
  v_r := pg_temp.srec('DN', 1, 0, 3);
  PERFORM pg_temp.tr('R5 record on a done order', 'record', v_r);
  v_m := (pg_temp.mv213('R5 move on a done order', 'DN', 0, pg_temp.p(0), 3, 'TR-500')->>'id')::uuid;
  PERFORM pg_temp.sc('checker', 'R5 approve the move', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_m));
  PERFORM pg_temp.eq('R5 one open row each', (SELECT string_agg(entry_kind || ':' || status || ':' || costing_period_start || ':'
    || COALESCE(units::text, '-') || ':' || COALESCE(hours::text, '-') || ':' || mo_status_at_approval, ' ' ORDER BY entry_kind)
    FROM wardah_internal.mfg_closed_order_late_effects_213 WHERE mo_id = pg_temp.id('DN')),
    'production_input:open:' || pg_temp.p(0) || ':-:8:done production_record:open:' || pg_temp.p(0) || ':3:-:done stage_move:open:'
    || pg_temp.p(0) || ':3:-:done');
  -- A refused approval on a done order leaves no row.
  PERFORM pg_temp.mo_bf('DNB');
  ALTER TABLE public.manufacturing_orders DISABLE TRIGGER USER;
  UPDATE public.manufacturing_orders SET status = 'done' WHERE id = pg_temp.id('DNB');
  ALTER TABLE public.manufacturing_orders ENABLE TRIGGER USER;
  v_r := pg_temp.srec('DNB', 1, 1, 10);
  PERFORM pg_temp.tr('R5 refused approval', 'record', v_r, 'approve', 'MFG_LATE_QTY_WIP_ROW_MISSING');
  PERFORM pg_temp.eq('R5 refused: no row', (SELECT count(*) FROM wardah_internal.mfg_closed_order_late_effects_213 WHERE mo_id = pg_temp.id('DNB')), 0::bigint);
  -- Append-only for every role, the owner included; the 215 GUC alone (without the 215 role) is not enough.
  v_e := (SELECT id FROM wardah_internal.mfg_closed_order_late_effects_213 WHERE entry_id = v_i);
  PERFORM pg_temp.owner_fails('R5 owner settles', format(
    'UPDATE wardah_internal.mfg_closed_order_late_effects_213 SET status = ''settled'', settled_at = now(), settlement_ref = ''x'' WHERE id = %L', v_e),
    'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE');
  PERFORM set_config('wardah.mfg_closed_effect_settle_215', v_e::text, true);
  PERFORM pg_temp.owner_fails('R5 owner settles with the GUC', format(
    'UPDATE wardah_internal.mfg_closed_order_late_effects_213 SET status = ''settled'', settled_at = now(), settlement_ref = ''x'' WHERE id = %L', v_e),
    'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE');
  PERFORM set_config('wardah.mfg_closed_effect_settle_215', '', true);
  PERFORM pg_temp.owner_fails('R5 owner edits', format(
    'UPDATE wardah_internal.mfg_closed_order_late_effects_213 SET hours = 0 WHERE id = %L', v_e), 'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE');
  PERFORM pg_temp.owner_fails('R5 owner deletes', format('DELETE FROM wardah_internal.mfg_closed_order_late_effects_213 WHERE id = %L', v_e),
    'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE');
  PERFORM pg_temp.owner_fails('R5 owner truncates', 'TRUNCATE wardah_internal.mfg_closed_order_late_effects_213', 'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE');
  -- Reading.
  v := pg_temp.sc('calc', 'R5 read', format('public.rpc_list_closed_order_late_effects_213(%L, ''open'')', '52090209-0000-0000-0000-0000000000a1'));
  PERFORM pg_temp.eq('R5 read rows', (SELECT count(*) FROM jsonb_array_elements(v) e WHERE (e->>'mo_id')::uuid = pg_temp.id('DN')), 3::bigint);
  PERFORM pg_temp.eq('R5 none settled', jsonb_array_length(pg_temp.sc('calc', 'R5 read settled', format(
    'public.rpc_list_closed_order_late_effects_213(%L, ''settled'')', '52090209-0000-0000-0000-0000000000a1'))), 0);
  PERFORM pg_temp.sc('calc', 'R5 bad status', format('public.rpc_list_closed_order_late_effects_213(%L, ''done'')',
    '52090209-0000-0000-0000-0000000000a1'), 'MFG_CLOSED_ORDER_EFFECT_STATUS_INVALID');
  PERFORM pg_temp.sc('member', 'R5 member reads', format('public.rpc_list_closed_order_late_effects_213(%L, NULL)',
    '52090209-0000-0000-0000-0000000000a1'), 'STAGE_COST_PERMISSION_DENIED: manufacturing.stage_costs.read');
  PERFORM pg_temp.sc('b_admin', 'R5 other organization reads A', format('public.rpc_list_closed_order_late_effects_213(%L, NULL)',
    '52090209-0000-0000-0000-0000000000a1'), 'NOT_ORG_MEMBER');
  PERFORM pg_temp.eq('R5 B sees nothing of A', jsonb_array_length(pg_temp.sc('b_admin', 'R5 B reads B', format(
    'public.rpc_list_closed_order_late_effects_213(%L, NULL)', '52090209-0000-0000-0000-0000000000b1'))), 0);
  RAISE NOTICE 'LC213_EFFECTS_OK';
END
$effects$;

-- ---------------------------------------------------------------------
-- 12. P1 (one session; the two-session orders are in acceptance_213_concurrency.sh): rejecting or withdrawing a
--     record releases its approved unconsumed reconciliation (kept, unusable, audited) and rejects a recorded one.
-- ---------------------------------------------------------------------
DO $p1$
DECLARE
  v_ra uuid; v_rb uuid; v_rc uuid;
  v_qa uuid; v_qb uuid; v_qc uuid;
  v_x wardah_internal.mfg_late_qty_reconciliations_213;
  v_action text;
BEGIN
  FOREACH v_action IN ARRAY ARRAY['reject', 'withdraw'] LOOP
    PERFORM pg_temp.mo('P1' || v_action, 1, '[[10,1,"WC-E1"]]');
    PERFORM pg_temp.frozen_month('P1' || v_action, 1, 1000, 800, 200);
    v_ra := pg_temp.srec('P1' || v_action, 1, 1, 150);
    v_rb := pg_temp.srec('P1' || v_action, 1, 1, 100);
    v_rc := pg_temp.srec('P1' || v_action, 1, 1, 30);
    v_qa := (pg_temp.recon('P1 QA', v_ra)->>'id')::uuid;
    PERFORM pg_temp.rdec('P1 approve QA', v_qa);
    v_qc := (pg_temp.recon('P1 QC recorded', v_rc)->>'id')::uuid;
    PERFORM pg_temp.eq('P1 held 150', pg_temp.claimed('P1' || v_action), 150::numeric);
    PERFORM pg_temp.recon('P1 100 more does not fit yet', v_rb, 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED');
    IF v_action = 'reject' THEN
      PERFORM pg_temp.tr('P1 reject RA', 'record', v_ra, 'reject', 'OK', 'checker', 'units never produced');
    ELSE
      PERFORM pg_temp.tr('P1 withdraw RA', 'record', v_ra, 'withdraw', 'OK', 'counter', 'entered twice');
    END IF;
    v_x := pg_temp.rc(v_qa);
    PERFORM pg_temp.eq('P1 released', v_x.status || '/' || v_x.released_reason || '/' || (v_x.released_by = pg_temp.uid(CASE v_action WHEN 'reject'
      THEN 'checker' ELSE 'counter' END)) || '/' || (v_x.consumed_at IS NULL), 'released/record_' || CASE v_action WHEN 'reject' THEN 'rejected' ELSE 'withdrawn' END || '/true/true');
    PERFORM pg_temp.eq('P1 released audited', (SELECT count(*) FROM public.audit_logs WHERE entity_id = v_qa::text
      AND action = 'manufacturing.late_quantity.released' AND metadata->>'record_id' = v_ra::text), 1::bigint);
    PERFORM pg_temp.eq('P1 transition lists the release', (SELECT metadata->'released_reconciliations'->0->>'to' FROM public.audit_logs
      WHERE entity_id = v_ra::text AND action = 'manufacturing.production_record.' || v_action), 'released');
    PERFORM pg_temp.eq('P1 nothing held', pg_temp.claimed('P1' || v_action), 0::numeric);
    -- The released one is never usable again, and never changes.
    PERFORM pg_temp.rdec('P1 approve a released one', v_qa, 'approve', 'MFG_LATE_RECONCILIATION_INVALID: released');
    PERFORM pg_temp.owner_fails('P1 owner revives', format(
      'UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET status = ''approved'', released_at = NULL, released_by = NULL, released_reason = NULL WHERE id = %L',
      v_qa), 'MFG_LATE_RECONCILIATION_IMMUTABLE');
    PERFORM set_config('wardah.mfg_late_release_213', v_rc::text, true);
    PERFORM pg_temp.owner_fails('P1 owner releases another record''s one with a GUC', format(
      'UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET status = ''released'', released_at = now(), released_by = %L, released_reason = ''record_rejected'' WHERE id = %L',
      pg_temp.uid('admin'), v_qc), 'MFG_LATE_RECONCILIATION_IMMUTABLE');
    PERFORM set_config('wardah.mfg_late_release_213', '', true);
    -- The freed units serve another record.
    v_qb := (pg_temp.recon('P1 QB 100', v_rb)->>'id')::uuid;
    PERFORM pg_temp.rdec('P1 approve QB', v_qb);
    PERFORM pg_temp.tr('P1 approve RB', 'record', v_rb);
    PERFORM pg_temp.eq('P1 RB costed in December', pg_temp.row206(v_rb), 'approved/' || pg_temp.p(0) || '/reconciled_qty');
    -- A recorded reconciliation of a rejected record is rejected with it.
    PERFORM pg_temp.tr('P1 reject RC', 'record', v_rc, 'reject', 'OK', 'checker', 'not produced');
    PERFORM pg_temp.eq('P1 recorded one rejected', (pg_temp.rc(v_qc)).status || '/' || (pg_temp.rc(v_qc)).decision_reason, 'rejected/record_rejected');
    PERFORM pg_temp.eq('P1 never consumed and released together', (SELECT count(*) FROM wardah_internal.mfg_late_qty_reconciliations_213
      WHERE consumed_at IS NOT NULL AND status = 'released'), 0::bigint);
  END LOOP;
  RAISE NOTICE 'LC213_P1_OK';
END
$p1$;

-- ---------------------------------------------------------------------
-- 13. Isolation and permissions (item 14).
-- ---------------------------------------------------------------------
DO $isolation$
DECLARE
  v_l uuid;
  v_q uuid;
  v_got text;
BEGIN
  PERFORM pg_temp.mo('ISO', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.frozen_month('ISO', 1, 1000, 800, 200);
  v_l := pg_temp.srec('ISO', 1, 1, 10);
  PERFORM pg_temp.recon('ISO B records on A', v_l, 'NOT_ORG_MEMBER', 'b_admin');
  PERFORM pg_temp.recon('ISO B names A''s record through B', v_l, 'MFG_PRODUCTION_ENTRY_NOT_FOUND', 'b_admin', '52090209-0000-0000-0000-0000000000b1');
  PERFORM pg_temp.recon('ISO no user', v_l, 'NOT_AUTHENTICATED', 'nobody');
  -- Org Admin holds the normal key (bypass) but not the explicit one.
  v_q := (pg_temp.recon('ISO Org Admin records', v_l, 'OK', 'admin')->>'id')::uuid;
  PERFORM pg_temp.rdec('ISO Org Admin approves', v_q, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED', 'admin');
  PERFORM pg_temp.rdec('ISO B approves A''s', v_q, 'approve', 'NOT_ORG_MEMBER', 'b_admin');
  PERFORM pg_temp.sc('b_admin', 'ISO B names A''s reconciliation through B', format(
    'public.rpc_decide_late_qty_reconciliation_213(%L, %L, ''approve'', NULL)', '52090209-0000-0000-0000-0000000000b1', v_q),
    'MFG_LATE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.sc('b_admin', 'ISO B moves A''s order', format(
    'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 1, %L, ''TR-900'', NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('ISO'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0)), 'NOT_ORG_MEMBER');
  PERFORM pg_temp.sc('member', 'ISO member moves', format(
    'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 1, %L, ''TR-901'', NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('ISO'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0)),
    'STAGE_COST_PERMISSION_DENIED: manufacturing.stage_moves.record');
  -- An expired or inactive explicit role does not count.
  INSERT INTO sc_users VALUES ('expired', '52090209-0000-0000-0000-000000000a0c', '52090209-0000-0000-0000-0000000000a1', false);
  INSERT INTO auth.users (id, email) VALUES ('52090209-0000-0000-0000-000000000a0c', 'expired@sc209.example.test');
  INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
  VALUES ('52090209-0000-0000-0000-000000000a0c', '52090209-0000-0000-0000-0000000000a1', 'user', true, false);
  INSERT INTO public.user_roles (user_id, role_id, org_id, expires_at)
  VALUES ('52090209-0000-0000-0000-000000000a0c', '52090209-0000-0000-0000-0000000000ca', '52090209-0000-0000-0000-0000000000a1',
          now() - interval '1 minute');
  PERFORM pg_temp.rdec('ISO expired grant', v_q, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED', 'expired');
  UPDATE public.roles SET is_active = false WHERE id = '52090209-0000-0000-0000-0000000000ca';
  PERFORM pg_temp.rdec('ISO inactive role', v_q, 'approve', 'MFG_LATE_EXPLICIT_GRANT_REQUIRED');
  UPDATE public.roles SET is_active = true WHERE id = '52090209-0000-0000-0000-0000000000ca';
  UPDATE public.user_organizations SET is_active = false WHERE user_id = pg_temp.uid('pva');
  PERFORM pg_temp.rdec('ISO inactive member', v_q, 'approve', 'NOT_ORG_MEMBER');
  UPDATE public.user_organizations SET is_active = true WHERE user_id = pg_temp.uid('pva');
  PERFORM pg_temp.rdec('ISO approve', v_q);
  -- anon executes nothing of 213.
  PERFORM set_config('role', 'anon', true);
  BEGIN
    PERFORM public.rpc_list_closed_order_late_effects_213('52090209-0000-0000-0000-0000000000a1', NULL);
    v_got := 'OK';
  EXCEPTION WHEN insufficient_privilege THEN
    v_got := 'denied';
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM pg_temp.eq('ISO anon', v_got, 'denied');
  RAISE NOTICE 'LC213_ISOLATION_OK';
END
$isolation$;

-- ---------------------------------------------------------------------
-- 14. E4 (option 1) with the 204 pin: late labor on an order pinned to policy version 1 is costed at version 1's rate
--     although version 2 is in force (WC-M3: 5.00/h in version 1, 7.00/h in version 2).
-- ---------------------------------------------------------------------
DO $pin$
DECLARE
  v jsonb;
  v_draft jsonb;
  v_i uuid;
  v_k text;
BEGIN
  PERFORM pg_temp.mo('E4', 1, '[[10,1,"WC-E1"]]');
  -- Version 1 took effect six months ago (owner fixture), so version 2 can take effect today.
  ALTER TABLE wardah_internal.mfg_cost_policy_versions DISABLE TRIGGER USER;
  UPDATE wardah_internal.mfg_cost_policy_versions SET effective_from = pg_temp.p(6)
   WHERE org_id = '52090209-0000-0000-0000-0000000000a1' AND version_no = 1;
  ALTER TABLE wardah_internal.mfg_cost_policy_versions ENABLE TRIGGER USER;
  v_draft := jsonb_build_object(
    'effective_from', wardah_internal.mfg_cost_policy_org_today_204('52090209-0000-0000-0000-0000000000a1', true)::text,
    'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 30, 'pin_event', 'mo_created',
    'overhead_pools', jsonb_build_array(
      jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours', 'rate', 40,
                         'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY'))),
    'work_center_rules', jsonb_build_array(
      jsonb_build_object('work_center_id', pg_temp.wc('WC-M3'), 'labor_rate_per_hour', 7, 'pools', jsonb_build_array(
        jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', false)))),
    'budgets', jsonb_build_array(
      jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', '52090209-0000-0000-0000-0000000005a1', 'setup_related', false, 'amount', 9000)));
  v := pg_temp.sc('admin', 'E4 version 2 draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, 1, gen_random_uuid())',
                  '52090209-0000-0000-0000-0000000000a1', v_draft));
  PERFORM pg_temp.sc('admin2', 'E4 version 2 approve', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
                  '52090209-0000-0000-0000-0000000000a1', v->>'draft_id',
                  (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = (v->>'draft_id')::uuid)));
  PERFORM pg_temp.mo('E4N', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.eq('E4 pins', (SELECT string_agg(pv.version_no::text, ',' ORDER BY m.order_number)
    FROM wardah_internal.mo_cost_policy_pins pin JOIN wardah_internal.mfg_cost_policy_versions pv ON pv.id = pin.policy_version_id
    JOIN public.manufacturing_orders m ON m.id = pin.mo_id WHERE pin.mo_id IN (pg_temp.id('E4'), pg_temp.id('E4N'))), '1,2');
  FOREACH v_k IN ARRAY ARRAY['E4', 'E4N'] LOOP
    PERFORM pg_temp.frozen_month(v_k, 1, 1000, 1000, 0);
    PERFORM pg_temp.wip(v_k, 1, 0);
    v_i := pg_temp.sinp(v_k, 1, 1, 'WC-M3', 'labor_hours', 60);
    PERFORM pg_temp.tr('E4 late labor ' || v_k, 'input', v_i);
    PERFORM pg_temp.count(v_k, 1, 0, 0, 0, 0);
    v := pg_temp.calc('E4 December ' || v_k, v_k, 1, 0);
    PERFORM pg_temp.eq('E4 variance ' || v_k, v->'variances'->0->>'amount_cents', CASE v_k WHEN 'E4' THEN '30000' ELSE '42000' END);
  END LOOP;
  RAISE NOTICE 'LC213_E4_PIN_OK';
END
$pin$;

-- ---------------------------------------------------------------------
-- 15. E2: reopening November's accounting period (explicit 210 grant) does not move an input approved while it was
--     closed (the accounting period never decides the costing period).
-- ---------------------------------------------------------------------
DO $reopen$
DECLARE
  v_i uuid;
BEGIN
  PERFORM pg_temp.mo('AP', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('AP', 1, 1);
  v_i := pg_temp.sinp('AP', 1, 1, 'WC-M3', 'labor_hours', 5);
  PERFORM pg_temp.tr('E2 input while November is closed', 'input', v_i);
  PERFORM pg_temp.eq('E2 costed in November', pg_temp.row206(v_i), 'approved/' || pg_temp.p(1) || '/execution');
  PERFORM pg_temp.sc('pvc', 'E2 reopen November', format('(SELECT to_jsonb(x) FROM public.rpc_set_period_status(%L, ''open'', %L) x)',
    to_char(pg_temp.p(1), 'YYYY-MM'), '52090209-0000-0000-0000-0000000000a1'));
  PERFORM pg_temp.eq('E2 November open', (SELECT status FROM public.accounting_periods WHERE org_id = '52090209-0000-0000-0000-0000000000a1'
    AND period_code = to_char(pg_temp.p(1), 'YYYY-MM')), 'open');
  PERFORM pg_temp.eq('E2 placement unchanged', pg_temp.row206(v_i), 'approved/' || pg_temp.p(1) || '/execution');
  PERFORM pg_temp.eq('E2 Q-A record unchanged', pg_temp.row206(pg_temp.id('QA.late')), 'approved/' || pg_temp.p(1) || '/execution');
  RAISE NOTICE 'LC213_REOPEN_OK';
END
$reopen$;

-- Every placed row satisfies the contract: a costing period is never before its execution period; a reconciled record
-- names an approved, consumed reconciliation of itself whose target is its costing period.
DO $invariants$
BEGIN
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r
             LEFT JOIN wardah_internal.mfg_late_qty_reconciliations_213 x ON x.id = r.late_qty_reconciliation_id
             WHERE r.costing_period_basis = 'reconciled_qty'
               AND (x.status <> 'approved' OR x.consumed_at IS NULL OR x.target_period_start <> r.costing_period_start
                    OR (x.record_id <> r.id AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_record_corrections_207 c
                                                            WHERE c.correction_record_id = r.id AND c.original_record_id = x.record_id)))) THEN
    RAISE EXCEPTION 'LC213_INVARIANT_RECONCILED';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 WHERE status = 'approved' AND costing_period_start IS NULL
             AND submitted_at IS NOT NULL AND decided_by = '52090209-0000-0000-0000-000000000a04' AND recorded_by = '52090209-0000-0000-0000-000000000a03'
             AND idempotency_key IS NOT NULL AND id IN (SELECT (entity_id)::uuid FROM public.audit_logs WHERE action = 'manufacturing.production_record.approve')) THEN
    RAISE EXCEPTION 'LC213_INVARIANT_UNPLACED';
  END IF;
  RAISE NOTICE 'LC213_INVARIANTS_OK';
END
$invariants$;

ROLLBACK;
