-- Fixtures for Migration 214 (acceptance_214_material_issue_gl_posting.sql, inside its transaction). Requires a database
-- through 214 for the GL parts; the stock / manufacturing part also loads on 213 (RED). Run as the owner; no BEGIN here.
--
-- Organization G (Asia/Riyadh, 206 calendar from two months back). Session setting f.l = the local date of G.
-- Accounts: 1310 inventory A, 1320 inventory B, 1340 WIP control, 3200 retained earnings, 5990 rounding (expense),
-- 5991 second P&L, 1399 another asset. Warehouses WA (1310) and WB (1320, empty). Products P1 and P2 (Weighted
-- Average, KG). One order MO1 in progress at stage S1 with an IN_PROGRESS work order, reservations of 100 kg of each
-- product, and the current local month's WIP log. MATERIAL_ISSUE = 1340 / 1310 (owner insert; the setting RPC is
-- tested separately). Accounting periods: monthly, open, for the current local year and the next.
--
-- Users (suffix): a1 issuer (consume, return, stage_costs.create), a2 settings, a3 snapshot (create, approve),
-- a4 rounding close + reopen (explicit), a5 remap (explicit), a6 org admin (only explicit key: accounting.journals.reverse, for G5),
-- a7 rounding close only, a8 reports.financial.read.
SET TimeZone = 'UTC';

CREATE FUNCTION pg_temp.fx(p_user uuid, p_call text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  EXECUTE 'SELECT (' || p_call || ')::jsonb' INTO v;
  PERFORM set_config('role', 'none', true);
  RETURN v;
END
$fn$;

INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52140214-0000-0000-0000-0000000000a1', 'GL214 G', 'GL214-G', 'Asia/Riyadh');
SELECT set_config('f.l', (now() AT TIME ZONE 'Asia/Riyadh')::date::text, false);
SELECT set_config('f.y', extract(year FROM current_setting('f.l')::date)::int::text, false);

INSERT INTO auth.users (id, email)
SELECT ('52140214-0000-0000-0000-000000000a0' || n)::uuid, 'u' || n || '@gl214.example.test' FROM generate_series(1, 8) n;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT ('52140214-0000-0000-0000-000000000a0' || n)::uuid, '52140214-0000-0000-0000-0000000000a1',
       CASE WHEN n = 6 THEN 'admin' ELSE 'user' END, true, n = 6
FROM generate_series(1, 8) n;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52140214-0000-0000-0000-0000000000c' || n)::uuid, '52140214-0000-0000-0000-0000000000a1', 'GL214 r' || n, 'د' || n, true
FROM generate_series(1, 8) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52140214-0000-0000-0000-0000000000c1', 'manufacturing.material_consumption.consume'),
  ('52140214-0000-0000-0000-0000000000c1', 'manufacturing.material_issue.return'),
  ('52140214-0000-0000-0000-0000000000c1', 'manufacturing.stage_costs.create'),
  ('52140214-0000-0000-0000-0000000000c2', 'manufacturing.settings.update'),
  ('52140214-0000-0000-0000-0000000000c2', 'manufacturing.settings.read'),
  ('52140214-0000-0000-0000-0000000000c3', 'manufacturing.bom_snapshots.create'),
  ('52140214-0000-0000-0000-0000000000c3', 'manufacturing.bom_snapshots.approve'),
  ('52140214-0000-0000-0000-0000000000c4', 'accounting.rounding_year.close'),
  ('52140214-0000-0000-0000-0000000000c4', 'accounting.rounding_year.reopen'),
  ('52140214-0000-0000-0000-0000000000c5', 'inventory.warehouse_account.remap'),
  ('52140214-0000-0000-0000-0000000000c6', 'accounting.journals.reverse'),
  ('52140214-0000-0000-0000-0000000000c7', 'accounting.rounding_year.close'),
  ('52140214-0000-0000-0000-0000000000c8', 'reports.financial.read')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT ('52140214-0000-0000-0000-000000000a0' || n)::uuid, ('52140214-0000-0000-0000-0000000000c' || n)::uuid,
       '52140214-0000-0000-0000-0000000000a1'
FROM generate_series(1, 8) n;

INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000001310', '52140214-0000-0000-0000-0000000000a1', '1310', 'Inventory A', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001320', '52140214-0000-0000-0000-0000000000a1', '1320', 'Inventory B', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001340', '52140214-0000-0000-0000-0000000000a1', '1340', 'WIP', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001399', '52140214-0000-0000-0000-0000000000a1', '1399', 'Other asset', 'ASSET', 'current', 'DEBIT'),
  ('52140214-0000-0000-0000-000000003200', '52140214-0000-0000-0000-0000000000a1', '3200', 'Retained earnings', 'EQUITY', 'equity', 'CREDIT'),
  ('52140214-0000-0000-0000-000000005990', '52140214-0000-0000-0000-0000000000a1', '5990', 'Rounding differences', 'EXPENSE', 'expense', 'DEBIT'),
  ('52140214-0000-0000-0000-000000005991', '52140214-0000-0000-0000-0000000000a1', '5991', 'Other expense', 'EXPENSE', 'expense', 'DEBIT');
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code)
VALUES ('52140214-0000-0000-0000-0000000000a1', 'MATERIAL_ISSUE', '1340', '1310');

INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT '52140214-0000-0000-0000-0000000000a1', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d,
       (d + interval '1 month' - interval '1 day')::date, extract(year FROM d)::int, 'open'
FROM generate_series(make_date(current_setting('f.y')::int, 1, 1), make_date(current_setting('f.y')::int + 1, 12, 1), interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;

INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52140214-0000-0000-0000-0000000000d1', '52140214-0000-0000-0000-0000000000a1', 'GL214-WC', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52140214-0000-0000-0000-0000000000e1', '52140214-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52140214-0000-0000-0000-0000000000d1', true);
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES
  ('52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-0000000000a1', 'GL214-WA', 'Raw A', '52140214-0000-0000-0000-000000001310'),
  ('52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-0000000000a1', 'GL214-WB', 'Raw B', '52140214-0000-0000-0000-000000001320');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('52140214-0000-0000-0000-0000000000a1', 1,
        wardah_internal.mfg_cost_policy_org_today_204('52140214-0000-0000-0000-0000000000a1', true) - 90,
        'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'gl214');
UPDATE wardah_internal.material_issue_wo_policies SET allowed_statuses = ARRAY['IN_PROGRESS']
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1';

INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52140214-0000-0000-0000-0000000002f1', '52140214-0000-0000-0000-0000000000a1', 'GL214-P1', 'Film 1'),
  ('52140214-0000-0000-0000-0000000002f2', '52140214-0000-0000-0000-0000000000a1', 'GL214-P2', 'Film 2'),
  ('52140214-0000-0000-0000-0000000001a1', '52140214-0000-0000-0000-0000000000a1', 'GL214-FG', 'Bag');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id IN ('52140214-0000-0000-0000-0000000002f1', '52140214-0000-0000-0000-0000000002f2');
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active) VALUES
  ('52140214-0000-0000-0000-0000000001aa', '52140214-0000-0000-0000-0000000000a1', 'GL214-BOM', '52140214-0000-0000-0000-0000000001a1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000001aa', 10, 'EXT', 'Extrude', '52140214-0000-0000-0000-0000000000d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000001aa', 1, '52140214-0000-0000-0000-0000000002f1', '52140214-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT'),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000001aa', 2, '52140214-0000-0000-0000-0000000002f2', '52140214-0000-0000-0000-0000000002f2', 0.05, 0.05, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;

INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status) VALUES
  ('52140214-0000-0000-0000-0000000003a1', '52140214-0000-0000-0000-0000000000a1', 'GL214-MO1', '52140214-0000-0000-0000-0000000001a1', 2000, 'in_progress');
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', current_setting('f.l')::date) - interval '2 months')::date + 1
WHERE org_id = '52140214-0000-0000-0000-0000000000a1';
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status) VALUES
  ('52140214-0000-0000-0000-0000000004a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1',
   '52140214-0000-0000-0000-0000000000d1', 'GL214-WO10', 10, 'Extrude', 2000, 'IN_PROGRESS');
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
INSERT INTO public.material_reservations (id, org_id, mo_id, item_id, product_id, quantity_reserved, status) VALUES
  ('52140214-0000-0000-0000-0000000007a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1',
   '52140214-0000-0000-0000-0000000002f1', '52140214-0000-0000-0000-0000000002f1', 100, 'reserved'),
  ('52140214-0000-0000-0000-0000000007a2', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1',
   '52140214-0000-0000-0000-0000000002f2', '52140214-0000-0000-0000-0000000002f2', 100, 'reserved');

SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a02', format('public.rpc_add_mfg_period_calendar_206(%L, %L, ''gl214'')',
  '52140214-0000-0000-0000-0000000000a1', (date_trunc('month', current_setting('f.l')::date) - interval '2 months')::date));
DO $snap$
DECLARE v jsonb;
BEGIN
  v := pg_temp.fx('52140214-0000-0000-0000-000000000a03', format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1'));
  PERFORM pg_temp.fx('52140214-0000-0000-0000-000000000a03', format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)',
         '52140214-0000-0000-0000-0000000000a1', v->>'id'));
END
$snap$;

INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end) VALUES
  ('52140214-0000-0000-0000-0000000006a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1',
   '52140214-0000-0000-0000-0000000000e1', date_trunc('month', current_setting('f.l')::date)::date,
   (date_trunc('month', current_setting('f.l')::date) + interval '1 month' - interval '1 day')::date);

-- A manual issue of MO1 as the issuer (one event, lines given as (product, quantity) pairs).
CREATE FUNCTION pg_temp.issue(p_event uuid, p_lines jsonb) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v_c jsonb := '[]'::jsonb; v_l jsonb;
BEGIN
  FOR v_l IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    v_c := v_c || jsonb_build_object('item_id', v_l->>'p', 'reservation_id',
             CASE v_l->>'p' WHEN '52140214-0000-0000-0000-0000000002f1' THEN '52140214-0000-0000-0000-0000000007a1'
                            ELSE '52140214-0000-0000-0000-0000000007a2' END,
             'warehouse_id', COALESCE(v_l->>'w', '52140214-0000-0000-0000-0000000000f1'),
             'work_order_id', '52140214-0000-0000-0000-0000000004a1',
             'uom_id', (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL),
             'quantity', (v_l->>'q')::numeric, 'consumption_type', 'MANUAL');
  END LOOP;
  RETURN pg_temp.fx('52140214-0000-0000-0000-000000000a01', format(
    'public.rpc_consume_material_event(%L, %L, %L, %L::jsonb)', '52140214-0000-0000-0000-0000000003a1',
    '52140214-0000-0000-0000-0000000000e1', p_event, v_c::text));
END
$fn$;

-- Opening stock as the owner through the shared helper (mode none at this point): P1 3 kg = 10.0000 in WA, P2 1 kg = 1.0050.
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f1',
  '52140214-0000-0000-0000-0000000000f1', 3, 10.0 / 3, 'Opening Stock', gen_random_uuid(), 'GL214-OPEN-1', NULL::date, NULL::uuid);
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f2',
  '52140214-0000-0000-0000-0000000000f1', 1, 1.005, 'Opening Stock', gen_random_uuid(), 'GL214-OPEN-2', NULL::date, NULL::uuid);
