-- Shared fixtures of the Migration 209 acceptance (acceptance_209_stage_cost_engine.sql) and concurrency proof
-- (acceptance_209_concurrency.sh): organizations A and B, users and roles, the 205 cost policy, stages, work centers,
-- the 206 calendar, and the session helpers (pg_temp). Included with \ir inside the caller's transaction.
-- ---------------------------------------------------------------------
-- Fixtures (as owner).
-- ---------------------------------------------------------------------
INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52090209-0000-0000-0000-0000000000a1', 'SC209 A', 'SC209-A', 'Asia/Riyadh'),
  ('52090209-0000-0000-0000-0000000000b1', 'SC209 B', 'SC209-B', 'Asia/Riyadh');
CREATE TEMP TABLE sc_users (k text PRIMARY KEY, id uuid, org uuid, admin boolean);
INSERT INTO sc_users VALUES
  ('admin',   '52090209-0000-0000-0000-000000000a01', '52090209-0000-0000-0000-0000000000a1', true),   -- org admin: settings, policy draft
  ('admin2',  '52090209-0000-0000-0000-000000000a02', '52090209-0000-0000-0000-0000000000a1', true),   -- org admin: policy approval
  ('counter', '52090209-0000-0000-0000-000000000a03', '52090209-0000-0000-0000-0000000000a1', false),  -- counts.record + moves.record
  ('checker', '52090209-0000-0000-0000-000000000a04', '52090209-0000-0000-0000-0000000000a1', false),  -- counts/moves record + approve
  ('calc',    '52090209-0000-0000-0000-000000000a05', '52090209-0000-0000-0000-0000000000a1', false),  -- costing.calculate
  ('appr',    '52090209-0000-0000-0000-000000000a06', '52090209-0000-0000-0000-0000000000a1', false),  -- costing.approve
  ('pvc',     '52090209-0000-0000-0000-000000000a07', '52090209-0000-0000-0000-0000000000a1', false),  -- period_variances.classify
  ('pva',     '52090209-0000-0000-0000-000000000a08', '52090209-0000-0000-0000-0000000000a1', false),  -- period_variances.approve + costing.approve
  ('both',    '52090209-0000-0000-0000-000000000a09', '52090209-0000-0000-0000-0000000000a1', false),  -- calculate + classify + approve (R4)
  ('mvc',     '52090209-0000-0000-0000-000000000a0a', '52090209-0000-0000-0000-0000000000a1', false),  -- material_variances.classify (M207)
  ('member',  '52090209-0000-0000-0000-000000000a0b', '52090209-0000-0000-0000-0000000000a1', false),  -- plain member
  ('b_admin', '52090209-0000-0000-0000-000000000b01', '52090209-0000-0000-0000-0000000000b1', true);   -- org admin of B
GRANT SELECT ON sc_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@sc209.example.test' FROM sc_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, org, CASE WHEN admin THEN 'admin' ELSE 'user' END, true, admin FROM sc_users;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52090209-0000-0000-0000-0000000000c' || n)::uuid, '52090209-0000-0000-0000-0000000000a1', 'SC209 r' || n, 'د' || n, true
FROM generate_series(1, 9) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.stage_counts.record'),
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.stage_moves.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_counts.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_counts.approve'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_moves.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.stage_moves.approve'),
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.production_records.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_records.approve'),
  ('52090209-0000-0000-0000-0000000000c3', 'manufacturing.costing.calculate'),
  ('52090209-0000-0000-0000-0000000000c4', 'manufacturing.costing.approve'),
  ('52090209-0000-0000-0000-0000000000c5', 'manufacturing.period_variances.classify'),
  ('52090209-0000-0000-0000-0000000000c6', 'manufacturing.period_variances.approve'),
  ('52090209-0000-0000-0000-0000000000c6', 'manufacturing.costing.approve'),
  ('52090209-0000-0000-0000-0000000000c7', 'manufacturing.costing.calculate'),
  ('52090209-0000-0000-0000-0000000000c7', 'manufacturing.costing.approve'),
  ('52090209-0000-0000-0000-0000000000c7', 'manufacturing.period_variances.classify'),
  ('52090209-0000-0000-0000-0000000000c7', 'manufacturing.period_variances.approve'),
  ('52090209-0000-0000-0000-0000000000c8', 'manufacturing.material_variances.classify')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT u.id, r.role_id::uuid, '52090209-0000-0000-0000-0000000000a1' FROM (VALUES
  ('counter', '52090209-0000-0000-0000-0000000000c1'), ('checker', '52090209-0000-0000-0000-0000000000c2'),
  ('calc', '52090209-0000-0000-0000-0000000000c3'), ('appr', '52090209-0000-0000-0000-0000000000c4'),
  ('pvc', '52090209-0000-0000-0000-0000000000c5'), ('pva', '52090209-0000-0000-0000-0000000000c6'),
  ('both', '52090209-0000-0000-0000-0000000000c7'), ('mvc', '52090209-0000-0000-0000-0000000000c8')
) r(k, role_id) JOIN sc_users u ON u.k = r.k;

INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52090209-0000-0000-0000-0000000005a1', '52090209-0000-0000-0000-0000000000a1', '5101', 'Electricity', 'EXPENSE', 'OVERHEAD', 'DEBIT'),
  ('52090209-0000-0000-0000-0000000005a2', '52090209-0000-0000-0000-0000000000a1', '5301', 'Supervision', 'EXPENSE', 'OVERHEAD', 'DEBIT'),
  ('52090209-0000-0000-0000-0000000005a3', '52090209-0000-0000-0000-0000000000a1', '5901', 'Production variances', 'EXPENSE', 'OVERHEAD', 'DEBIT'),
  ('52090209-0000-0000-0000-0000000005a4', '52090209-0000-0000-0000-0000000000a1', '1401', 'Work in process', 'ASSET', 'INVENTORY', 'DEBIT');

-- Work centers: E1 (contract E1), M1 (design M1), D4 (0.01 SAR), M3 (5 SAR/h labor only).
INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52090209-0000-0000-0000-0000000000d1', '52090209-0000-0000-0000-0000000000a1', 'WC-E1', 'E1', true),
  ('52090209-0000-0000-0000-0000000000d2', '52090209-0000-0000-0000-0000000000a1', 'WC-M1', 'M1', true),
  ('52090209-0000-0000-0000-0000000000d3', '52090209-0000-0000-0000-0000000000a1', 'WC-D4', 'D4', true),
  ('52090209-0000-0000-0000-0000000000d4', '52090209-0000-0000-0000-0000000000a1', 'WC-M3', 'M3', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52090209-0000-0000-0000-0000000000e1', '52090209-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52090209-0000-0000-0000-0000000000d1', true),
  ('52090209-0000-0000-0000-0000000000e2', '52090209-0000-0000-0000-0000000000a1', 'ST-2', 'Printing', 20, '52090209-0000-0000-0000-0000000000d2', true),
  ('52090209-0000-0000-0000-0000000000e3', '52090209-0000-0000-0000-0000000000a1', 'ST-3', 'Cutting', 30, '52090209-0000-0000-0000-0000000000d3', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES
  ('52090209-0000-0000-0000-0000000000f1', '52090209-0000-0000-0000-0000000000a1', 'SC209-WH', 'Raw materials');
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52090209-0000-0000-0000-0000000002f1', '52090209-0000-0000-0000-0000000000a1', 'FILM', 'Film'),
  ('52090209-0000-0000-0000-0000000001a1', '52090209-0000-0000-0000-0000000000a1', 'FG-X', 'Bag X');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id = '52090209-0000-0000-0000-0000000002f1';
-- One BOM header per scrap-rule scenario (the rule keys need real headers; the snapshots carry the lines).
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active)
SELECT ('52090209-0000-0000-0000-00000000010' || n)::uuid, '52090209-0000-0000-0000-0000000000a1', 'BOM-' || n,
       '52090209-0000-0000-0000-0000000001a1', 1, n, '2025-01-01', 'APPROVED', true
FROM generate_series(1, 9) n;

-- Org calendar (206) from long before the periods used here.
INSERT INTO wardah_internal.mfg_period_calendars_206 (org_id, version_no, effective_from, timezone, reason, created_by) VALUES
  ('52090209-0000-0000-0000-0000000000a1', 1, '2024-01-01', 'Asia/Riyadh', 'SC209 fixture', '52090209-0000-0000-0000-000000000a01');

CREATE TEMP TABLE sc_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT, UPDATE ON sc_ids TO authenticated;
-- Periods: P(n) = the org month n months before the current one (so counts and moves are never dated in the future).
SELECT set_config('sc.base', date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date::text, false);
CREATE FUNCTION pg_temp.p(n integer) RETURNS date LANGUAGE sql AS $fn$
  SELECT (current_setting('sc.base')::date - make_interval(months => n))::date $fn$;
CREATE FUNCTION pg_temp.pend(n integer) RETURNS date LANGUAGE sql AS $fn$
  SELECT (pg_temp.p(n) + interval '1 month' - interval '1 day')::date $fn$;
CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM sc_ids WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.keep(p_k text, p_id uuid) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO sc_ids VALUES (p_k, p_id) ON CONFLICT (k) DO UPDATE SET id = EXCLUDED.id RETURNING id $fn$;
CREATE FUNCTION pg_temp.uid(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM sc_users WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.st(n integer) RETURNS uuid LANGUAGE sql AS $fn$ SELECT ('52090209-0000-0000-0000-0000000000e' || n)::uuid $fn$;
CREATE FUNCTION pg_temp.wc(p text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT id FROM public.work_centers WHERE org_id = '52090209-0000-0000-0000-0000000000a1' AND code = p $fn$;

-- Runs p_call as p_user and requires p_expected ('OK' or text contained in SQLSTATE:message). A refused call leaves no trace.
CREATE FUNCTION pg_temp.sc(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb;
BEGIN
  SELECT COALESCE((SELECT id::text FROM sc_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb' INTO v_res;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  IF (p_expected = 'OK' AND v_got <> 'OK') OR position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'SC209_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got anycompatible, p_want anycompatible) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'SC209_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;

-- The cost policy (205 RPCs): labor 30/h by default; LABOR_OH on labor hours, MACHINE_OH on machine hours.
--   WC-E1: labor 20, no LABOR_OH, MACHINE_OH 30 (100 h + 100 h -> 2,000 + 3,000: contract E1)
--   WC-M1: labor 19, LABOR_OH 7.6, MACHINE_OH 19 (100 h + 100 h -> 1,900 + 760 + 1,900: design M1)
--   WC-D4: labor 0.01, no pool (1 h -> 0.01: A1); WC-M3: labor 5, no pool (100 h -> 500: M3; 8 h -> 40: M3b)
DO $policy$
DECLARE
  v_today date := wardah_internal.mfg_cost_policy_org_today_204('52090209-0000-0000-0000-0000000000a1', true);
  v_draft jsonb := jsonb_build_object(
    'effective_from', v_today::text, 'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 30, 'pin_event', 'mo_created',
    'overhead_pools', jsonb_build_array(
      jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours', 'rate', 40,
                         'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY')),
      jsonb_build_object('pool_code', 'LABOR_OH', 'name', 'Labor overhead', 'basis', 'labor_hours', 'rate', 12,
                         'activity', 'run', 'budgets', jsonb_build_array('SUPERVISION'))),
    'work_center_rules', jsonb_build_array(
      jsonb_build_object('work_center_id', pg_temp.wc('WC-E1'), 'labor_rate_per_hour', 20, 'pools', jsonb_build_array(
        jsonb_build_object('pool_code', 'LABOR_OH', 'applies', false), jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 30))),
      jsonb_build_object('work_center_id', pg_temp.wc('WC-M1'), 'labor_rate_per_hour', 19, 'pools', jsonb_build_array(
        jsonb_build_object('pool_code', 'LABOR_OH', 'applies', true, 'rate', 7.6), jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 19))),
      jsonb_build_object('work_center_id', pg_temp.wc('WC-D4'), 'labor_rate_per_hour', 0.01, 'pools', jsonb_build_array(
        jsonb_build_object('pool_code', 'LABOR_OH', 'applies', false), jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', false))),
      jsonb_build_object('work_center_id', pg_temp.wc('WC-M3'), 'labor_rate_per_hour', 5, 'pools', jsonb_build_array(
        jsonb_build_object('pool_code', 'LABOR_OH', 'applies', false), jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', false)))),
    'budgets', jsonb_build_array(
      jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', '52090209-0000-0000-0000-0000000005a1', 'setup_related', false, 'amount', 9000),
      jsonb_build_object('budget_code', 'SUPERVISION', 'gl_account_id', '52090209-0000-0000-0000-0000000005a2', 'setup_related', false, 'amount', 4800)));
  v jsonb;
BEGIN
  v := pg_temp.sc('admin', 'policy draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, 0, gen_random_uuid())',
                  '52090209-0000-0000-0000-0000000000a1', v_draft));
  PERFORM pg_temp.sc('admin2', 'policy approve', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
                  '52090209-0000-0000-0000-0000000000a1', v->>'draft_id',
                  (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = (v->>'draft_id')::uuid)));
END
$policy$;

-- An order with one approved snapshot (operations: stage -> work center; lines: FILM per stage).
-- p_ops: [[op_seq, stage_n, wc_code], ...]; p_lines: [[op_seq, qty_per_unit, scrap_factor_percent], ...]
CREATE FUNCTION pg_temp.mo(p_k text, p_bom integer, p_ops jsonb, p_lines jsonb DEFAULT '[]') RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_mo uuid := gen_random_uuid(); v_sn uuid := gen_random_uuid(); x jsonb;
BEGIN
  INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status)
  VALUES (v_mo, '52090209-0000-0000-0000-0000000000a1', 'SC209-' || p_k, '52090209-0000-0000-0000-0000000001a1', 1000, 'in_progress');
  INSERT INTO wardah_internal.mo_bom_snapshots_206 (id, org_id, mo_id, snapshot_no, source_bom_id, bom_number, bom_version, bom_status,
    bom_item_id, header_quantity, determination_date, effective_from_at, created_by, idempotency_key)
  VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', v_mo, 1, ('52090209-0000-0000-0000-00000000010' || p_bom)::uuid, 'BOM-' || p_bom,
          p_bom, 'APPROVED', '52090209-0000-0000-0000-0000000001a1', 1, '2025-01-01', '-infinity', pg_temp.uid('admin'), gen_random_uuid());
  FOR x IN SELECT e FROM jsonb_array_elements(p_ops) e LOOP
    INSERT INTO wardah_internal.mo_bom_snapshot_operations_206 (snapshot_id, org_id, bom_operation_id, operation_sequence, operation_code,
      operation_name, work_center_id, stage_id)
    VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', gen_random_uuid(), (x->>0)::integer, 'OP' || (x->>0), 'Op ' || (x->>0),
            pg_temp.wc(x->>2), pg_temp.st((x->>1)::integer));
  END LOOP;
  FOR x IN SELECT e FROM jsonb_array_elements(p_lines) e LOOP
    INSERT INTO wardah_internal.mo_bom_snapshot_lines_206 (snapshot_id, org_id, bom_line_id, line_sequence, item_id, product_id, line_type,
      quantity, scrap_factor_percent, operation_sequence, qty_per_unit)
    VALUES (v_sn, '52090209-0000-0000-0000-0000000000a1', gen_random_uuid(), 1, '52090209-0000-0000-0000-0000000002f1',
            '52090209-0000-0000-0000-0000000002f1', 'COMPONENT', (x->>1)::numeric, (x->>2)::numeric, (x->>0)::integer, (x->>1)::numeric);
  END LOOP;
  UPDATE wardah_internal.mo_bom_snapshots_206 SET status = 'approved', approved_by = pg_temp.uid('admin2'), approved_at = now() WHERE id = v_sn;
  PERFORM pg_temp.keep(p_k || '.sn', v_sn);
  RETURN pg_temp.keep(p_k, v_mo);
END
$fn$;
CREATE FUNCTION pg_temp.wip(p_mo text, p_stage integer, p_n integer) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
  VALUES ('52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n), pg_temp.pend(p_n))
  RETURNING id $fn$;
CREATE FUNCTION pg_temp.wip_id(p_mo text, p_stage integer, p_n integer) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT id FROM public.stage_wip_log WHERE mo_id = pg_temp.id(p_mo) AND stage_id = pg_temp.st(p_stage) AND period_start = pg_temp.p(p_n) $fn$;
-- An approved production record (206) of the stage, executed on the 2nd of month P(n).
CREATE FUNCTION pg_temp.rec(p_mo text, p_stage integer, p_n integer, p_good numeric, p_spoiled numeric,
                            p_decided timestamptz DEFAULT now(), p_after_close boolean DEFAULT false) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, decided_by, decided_at, late_approval, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, p_spoiled,
         (pg_temp.p(p_n) + 1 + time '08:00') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + 1 + time '16:00') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n) + 1, pg_temp.p(p_n),
         CASE WHEN p_after_close THEN 40 ELSE 0 END, p_after_close, p_after_close, 'approved', pg_temp.uid('counter'), p_decided,
         pg_temp.uid('checker'), p_decided, p_after_close, gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- An approved labor or machine input (run hours) of the stage in P(n), at a work center.
CREATE FUNCTION pg_temp.inp(p_mo text, p_stage integer, p_n integer, p_wc text, p_kind text, p_qty numeric,
                            p_decided timestamptz DEFAULT now()) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, status, recorded_by, submitted_at, decided_by, decided_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, pg_temp.wc(p_wc), p_kind, 'run', p_qty,
         (pg_temp.p(p_n) + 1 + time '08:00') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + 1 + time '16:00') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n) + 1, pg_temp.p(p_n),
         0, false, 'approved', pg_temp.uid('counter'), p_decided, pg_temp.uid('checker'), p_decided, gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- An M207 issue movement charged to (or credited against) the stage WIP log of P(n), and that log's cost_material moved by
-- the same signed value through the M194 owner path (GUC), exactly as M207 does.
CREATE FUNCTION pg_temp.mv(p_mo text, p_stage integer, p_n integer, p_kind text, p_qty numeric, p_value numeric,
                           p_record uuid, p_reverses uuid DEFAULT NULL, p_wip boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_id uuid; v_log uuid := pg_temp.wip_id(p_mo, p_stage, p_n); v_key uuid;
BEGIN
  INSERT INTO wardah_internal.mfg_issue_keys_207 (org_id, mo_id, stage_id, product_id)
  VALUES ('52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(p_stage), '52090209-0000-0000-0000-0000000002f1')
  ON CONFLICT (mo_id, stage_id, product_id) DO NOTHING;
  v_key := wardah_internal.mfg_issue_key_id_207(pg_temp.id(p_mo), pg_temp.st(p_stage), '52090209-0000-0000-0000-0000000002f1');
  INSERT INTO wardah_internal.mfg_issue_movements_207 (org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id, stock_quantity,
    value, warehouse_id, record_id, reverses_movement_id, stage_wip_log_id, posting_date, created_by)
  VALUES ('52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(p_stage), v_key, p_kind, p_qty,
          '52090209-0000-0000-0000-0000000002f1', p_qty, p_value, '52090209-0000-0000-0000-0000000000f1', p_record, p_reverses, v_log,
          pg_temp.p(p_n) + 1, pg_temp.uid('admin'))
  RETURNING id INTO v_id;
  IF NOT p_wip THEN
    RETURN v_id;
  END IF;
  PERFORM set_config('wardah.material_issue_wip_194', v_log::text, true);
  UPDATE public.stage_wip_log SET cost_material = cost_material + CASE WHEN p_kind IN ('manual','backflush') THEN p_value ELSE -p_value END
  WHERE id = v_log;
  PERFORM set_config('wardah.material_issue_wip_194', '', true);
  RETURN v_id;
END
$fn$;

-- RPC wrappers.
CREATE FUNCTION pg_temp.count(p_mo text, p_stage integer, p_n integer, p_units numeric, p_mat numeric, p_conv numeric,
                              p_replaces uuid DEFAULT NULL, p_approve boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'count', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, %s, %s, %s, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n), p_units, p_mat, p_conv,
    LEAST(pg_temp.pend(p_n), (now() AT TIME ZONE 'Asia/Riyadh')::date), p_replaces, 'end of month count'));
  IF p_approve THEN
    PERFORM pg_temp.sc('checker', 'count approve', format('public.rpc_decide_stage_period_count_209(%L, %L, ''approve'', NULL)',
      '52090209-0000-0000-0000-0000000000a1', v->>'id'));
  END IF;
  RETURN (v->>'id')::uuid;
END
$fn$;
CREATE FUNCTION pg_temp.move(p_mo text, p_kind text, p_from integer, p_to integer, p_n integer, p_units numeric,
                             p_approve boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'move', format(
    'public.rpc_record_stage_move_209(%L, %L, %L, %L, %L, %L, %s, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
    pg_temp.st(p_to), pg_temp.p(p_n), p_units, pg_temp.p(p_n) + 5));
  IF p_approve THEN
    PERFORM pg_temp.sc('checker', 'move approve', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
      '52090209-0000-0000-0000-0000000000a1', v->>'id'));
  END IF;
  RETURN (v->>'id')::uuid;
END
$fn$;
CREATE FUNCTION pg_temp.calc(p_label text, p_mo text, p_stage integer, p_n integer, p_expect text DEFAULT 'OK',
                             p_user text DEFAULT 'calc') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n)), p_expect) $fn$;
CREATE FUNCTION pg_temp.approve(p_label text, p_calc uuid, p_expect text DEFAULT 'OK', p_user text DEFAULT 'appr') RETURNS jsonb
LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_approve_stage_cost_209(%L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', p_calc), p_expect) $fn$;
CREATE FUNCTION pg_temp.cur(p_mo text, p_stage integer, p_n integer) RETURNS wardah_internal.mfg_stage_cost_calcs_209 LANGUAGE sql AS $fn$
  SELECT wardah_internal.mfg_sc_current_calc_209(pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n)) $fn$;
CREATE FUNCTION pg_temp.gates(p_calc uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT COALESCE(string_agg(x, ' | ' ORDER BY o), '') FROM jsonb_array_elements_text(wardah_internal.mfg_sc_gates_209(p_calc, false))
  WITH ORDINALITY t(x, o) $fn$;
-- The output split of one category of a calculation as text "to/abnormal/ewip" per component, in component order.
CREATE FUNCTION pg_temp.split(p_calc uuid, p_g text) RETURNS text LANGUAGE sql AS $fn$
  SELECT string_agg(format('%s:%s/%s/%s', c->'key'->>'c', g->'split'->'to'->>(o::integer - 1), g->'split'->'abnormal'->>(o::integer - 1),
                           g->'split'->'ewip'->>(o::integer - 1)), ' ' ORDER BY o)
  FROM wardah_internal.mfg_stage_cost_calcs_209 k, jsonb_array_elements(k.outputs->'groups') g,
       jsonb_array_elements(g->'components') WITH ORDINALITY t(c, o)
  WHERE k.id = p_calc AND g->>'g' = p_g $fn$;

-- The 207 classification list (the factory's list is still open: these are test reasons).
INSERT INTO wardah_internal.mfg_issue_variance_reasons_207 (org_id, code, kind, label, created_by) VALUES
  ('52090209-0000-0000-0000-0000000000a1', 'TEST-SURPLUS', 'surplus', 'Test surplus', '52090209-0000-0000-0000-000000000a01'),
  ('52090209-0000-0000-0000-0000000000a1', 'TEST-SHORT', 'shortage', 'Test shortage', '52090209-0000-0000-0000-000000000a01');
SELECT set_config('sc.surplus', (SELECT id::text FROM wardah_internal.mfg_issue_variance_reasons_207 WHERE code = 'TEST-SURPLUS'
                                 AND org_id = '52090209-0000-0000-0000-0000000000a1'), false);
SELECT set_config('sc.short', (SELECT id::text FROM wardah_internal.mfg_issue_variance_reasons_207 WHERE code = 'TEST-SHORT'
                               AND org_id = '52090209-0000-0000-0000-0000000000a1'), false);

