-- Fixtures for Migration 211 (acceptance_211_material_issue_local_wip.sql inside its own transaction, and
-- acceptance_211_concurrency.sh committed). Requires a database through 211. Run as the owner; no BEGIN/COMMIT here.
--
-- Organization A has a 206 calendar whose timezone makes the local date differ from the UTC date at the time of the
-- run (as the 208 acceptance does): Asia/Riyadh between 21:00 and 24:00 UTC, else UTC+14 from 10:00 UTC, else UTC-12.
-- Session settings: f.tz, f.u (UTC date), f.l (local date), f.ms (local month start), f.pm (previous month start).
--
-- Orders of A (one item, one BOM, one operation at stage E1 unless noted; all in_progress, snapshot approved,
-- IN_PROGRESS work order, 200 kg reserved, opening stock of 5000 kg at 2.00):
--   A  legacy one-day logs: WU (UTC date only) and WL (local date only), inserted before the month-bounds trigger
--      fires (the trigger is disabled for that insert only: such rows exist from before 211)
--   B  E1 has a closed log of the previous local month: continuing stage, current month open by the issue
--   C  E1 has an open log of the previous local month: continuing stage for the automatic issue
--   D  no log at all: first log of the stage, never opened automatically
--   E  E1 has a CLOSED log of the current local month: frozen period, never reopened
--   F  E3 (inactive stage) has a previous-month log: not opened automatically
--   K  as B, for the concurrency script (manual and automatic first issue of the month)
-- Organization N has no 206 calendar.
SET TimeZone = 'UTC';
SELECT set_config('f.tz', CASE WHEN (now() AT TIME ZONE 'Asia/Riyadh')::date <> (now() AT TIME ZONE 'UTC')::date THEN 'Asia/Riyadh'
                                WHEN extract(hour FROM now() AT TIME ZONE 'UTC') >= 10 THEN 'Etc/GMT-14' ELSE 'Etc/GMT+12' END, false);
SELECT set_config('f.u', (now() AT TIME ZONE 'UTC')::date::text, false);
SELECT set_config('f.l', (now() AT TIME ZONE current_setting('f.tz'))::date::text, false);
SELECT set_config('f.ms', date_trunc('month', current_setting('f.l')::date)::date::text, false);
SELECT set_config('f.pm', (date_trunc('month', current_setting('f.l')::date) - interval '1 month')::date::text, false);
DO $tz$
BEGIN
  IF current_setting('f.u')::date = current_setting('f.l')::date THEN
    RAISE EXCEPTION 'AP211_FIXTURE_DATES: u=% l=%', current_setting('f.u'), current_setting('f.l');
  END IF;
  RAISE NOTICE 'AP211 timezone % : UTC date % , local date %', current_setting('f.tz'), current_setting('f.u'), current_setting('f.l');
END
$tz$;

-- Acts as a user for one statement (as PostgREST would), then returns to the owner.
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
  ('52110211-0000-0000-0000-0000000000a1', 'AP211 A', 'AP211-A', current_setting('f.tz')),
  ('52110211-0000-0000-0000-0000000000a3', 'AP211 no calendar', 'AP211-N', 'Asia/Riyadh');

-- Users (uuid suffix a01..a09): planner, snapappr, recorder, approver (+ stage_costs.create), approver2 (approve only),
-- issuer (consume + return + stage_costs.create), issuer2 (consume only), settings, setup (issue setup + create).
INSERT INTO auth.users (id, email)
SELECT ('52110211-0000-0000-0000-000000000a0' || n)::uuid, 'u' || n || '@ap211.example.test' FROM generate_series(1, 9) n;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT ('52110211-0000-0000-0000-000000000a0' || n)::uuid, '52110211-0000-0000-0000-0000000000a1', 'user', true, false
FROM generate_series(1, 9) n;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin) VALUES
  ('52110211-0000-0000-0000-000000000a06', '52110211-0000-0000-0000-0000000000a3', 'user', true, false),
  ('52110211-0000-0000-0000-000000000a09', '52110211-0000-0000-0000-0000000000a3', 'user', true, false);
-- A member of N only (a10, role ca), for the direct INSERT path: the legacy row policies resolve a single organization
-- per user, so a two-organization member cannot be used there.
INSERT INTO auth.users (id, email) VALUES ('52110211-0000-0000-0000-000000000a10', 'u10@ap211.example.test');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin) VALUES
  ('52110211-0000-0000-0000-000000000a10', '52110211-0000-0000-0000-0000000000a3', 'user', true, false);
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52110211-0000-0000-0000-0000000000c' || n)::uuid, '52110211-0000-0000-0000-0000000000a1', 'AP211 r' || n, 'د' || n, true
FROM generate_series(1, 9) n;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES
  ('52110211-0000-0000-0000-0000000000ca', '52110211-0000-0000-0000-0000000000a3', 'AP211 N issue', 'صرف', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52110211-0000-0000-0000-0000000000c1', 'manufacturing.bom_snapshots.create'),
  ('52110211-0000-0000-0000-0000000000c2', 'manufacturing.bom_snapshots.approve'),
  ('52110211-0000-0000-0000-0000000000c3', 'manufacturing.production_records.record'),
  ('52110211-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve'),
  ('52110211-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve_late'),
  ('52110211-0000-0000-0000-0000000000c4', 'manufacturing.stage_costs.create'),
  ('52110211-0000-0000-0000-0000000000c5', 'manufacturing.production_records.approve'),
  ('52110211-0000-0000-0000-0000000000c5', 'manufacturing.production_records.approve_late'),
  ('52110211-0000-0000-0000-0000000000c6', 'manufacturing.material_consumption.consume'),
  ('52110211-0000-0000-0000-0000000000c6', 'manufacturing.material_issue.return'),
  ('52110211-0000-0000-0000-0000000000c6', 'manufacturing.stage_costs.create'),
  ('52110211-0000-0000-0000-0000000000c7', 'manufacturing.material_consumption.consume'),
  ('52110211-0000-0000-0000-0000000000c8', 'manufacturing.settings.update'),
  ('52110211-0000-0000-0000-0000000000c8', 'manufacturing.settings.read'),
  ('52110211-0000-0000-0000-0000000000c9', 'manufacturing.material_issue_setup.prepare'),
  ('52110211-0000-0000-0000-0000000000c9', 'manufacturing.stage_costs.create'),
  ('52110211-0000-0000-0000-0000000000ca', 'manufacturing.material_consumption.consume'),
  ('52110211-0000-0000-0000-0000000000ca', 'manufacturing.material_issue_setup.prepare'),
  ('52110211-0000-0000-0000-0000000000ca', 'manufacturing.stage_costs.create')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT ('52110211-0000-0000-0000-000000000a0' || n)::uuid, ('52110211-0000-0000-0000-0000000000c' || n)::uuid,
       '52110211-0000-0000-0000-0000000000a1'
FROM generate_series(1, 9) n;
INSERT INTO public.user_roles (user_id, role_id, org_id) VALUES
  ('52110211-0000-0000-0000-000000000a06', '52110211-0000-0000-0000-0000000000ca', '52110211-0000-0000-0000-0000000000a3'),
  ('52110211-0000-0000-0000-000000000a09', '52110211-0000-0000-0000-0000000000ca', '52110211-0000-0000-0000-0000000000a3'),
  ('52110211-0000-0000-0000-000000000a10', '52110211-0000-0000-0000-0000000000ca', '52110211-0000-0000-0000-0000000000a3');

-- Master data for A and N (same codes per organization).
INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52110211-0000-0000-0000-0000000000d1', '52110211-0000-0000-0000-0000000000a1', 'AP211-WC-A', 'Extrusion', true),
  ('52110211-0000-0000-0000-0000000000d3', '52110211-0000-0000-0000-0000000000a3', 'AP211-WC-N', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52110211-0000-0000-0000-0000000000e1', '52110211-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52110211-0000-0000-0000-0000000000d1', true),
  ('52110211-0000-0000-0000-0000000000e3', '52110211-0000-0000-0000-0000000000a1', 'ST-3', 'Retired', 30, '52110211-0000-0000-0000-0000000000d1', true),
  ('52110211-0000-0000-0000-0000000000e9', '52110211-0000-0000-0000-0000000000a3', 'ST-1', 'Extrusion', 10, '52110211-0000-0000-0000-0000000000d3', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES
  ('52110211-0000-0000-0000-0000000000f1', '52110211-0000-0000-0000-0000000000a1', 'AP211-WH', 'Raw materials'),
  ('52110211-0000-0000-0000-0000000000f3', '52110211-0000-0000-0000-0000000000a3', 'AP211-WHN', 'Raw materials');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
SELECT o, 1, wardah_internal.mfg_cost_policy_org_today_204(o, true) - 90, 'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'ap211'
FROM unnest(ARRAY['52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000000a3']::uuid[]) o;
UPDATE wardah_internal.material_issue_wo_policies SET allowed_statuses = ARRAY['IN_PROGRESS']
 WHERE org_id IN ('52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000000a3');

INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52110211-0000-0000-0000-0000000002f1', '52110211-0000-0000-0000-0000000000a1', 'AP211-FILM-A', 'Film'),
  ('52110211-0000-0000-0000-0000000001a1', '52110211-0000-0000-0000-0000000000a1', 'AP211-FG-A', 'Bag A'),
  ('52110211-0000-0000-0000-0000000002f3', '52110211-0000-0000-0000-0000000000a3', 'AP211-FILM-N', 'Film'),
  ('52110211-0000-0000-0000-0000000001a3', '52110211-0000-0000-0000-0000000000a3', 'AP211-FG-N', 'Bag A');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id IN ('52110211-0000-0000-0000-0000000002f1', '52110211-0000-0000-0000-0000000002f3');
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active) VALUES
  ('52110211-0000-0000-0000-0000000001aa', '52110211-0000-0000-0000-0000000000a1', 'AP211-BOM-A', '52110211-0000-0000-0000-0000000001a1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id) VALUES
  ('52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000001aa', 10, 'EXT', 'Extrude', '52110211-0000-0000-0000-0000000000d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type) VALUES
  ('52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000001aa', 1, '52110211-0000-0000-0000-0000000002f1', '52110211-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;

-- Orders: A1 B1 C1 D1 E1 F1 K1 in A (suffix 3x1), N1 in N.
CREATE TEMP TABLE fx_mo (k text PRIMARY KEY, id uuid, org uuid);
INSERT INTO fx_mo VALUES
  ('A', '52110211-0000-0000-0000-0000000003a1', '52110211-0000-0000-0000-0000000000a1'),
  ('B', '52110211-0000-0000-0000-0000000003b1', '52110211-0000-0000-0000-0000000000a1'),
  ('C', '52110211-0000-0000-0000-0000000003c1', '52110211-0000-0000-0000-0000000000a1'),
  ('D', '52110211-0000-0000-0000-0000000003d1', '52110211-0000-0000-0000-0000000000a1'),
  ('E', '52110211-0000-0000-0000-0000000003e1', '52110211-0000-0000-0000-0000000000a1'),
  ('F', '52110211-0000-0000-0000-0000000003f1', '52110211-0000-0000-0000-0000000000a1'),
  ('K', '52110211-0000-0000-0000-0000000003a2', '52110211-0000-0000-0000-0000000000a1'),
  ('N', '52110211-0000-0000-0000-0000000003a3', '52110211-0000-0000-0000-0000000000a3');
GRANT SELECT ON fx_mo TO authenticated;
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status)
SELECT m.id, m.org, 'AP211-' || m.k,
       CASE WHEN m.k = 'N' THEN '52110211-0000-0000-0000-0000000001a3' ELSE '52110211-0000-0000-0000-0000000001a1' END::uuid,
       2000, 'in_progress'
FROM fx_mo m;
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', now() AT TIME ZONE current_setting('f.tz')) - interval '2 months')::date + 1
WHERE org_id IN ('52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000000a3');
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
SELECT ('52110211-0000-0000-0000-0000000004' || substr(m.id::text, 35, 2))::uuid, m.org, m.id,
       CASE WHEN m.k = 'N' THEN '52110211-0000-0000-0000-0000000000d3' ELSE '52110211-0000-0000-0000-0000000000d1' END::uuid,
       'AP211-' || m.k || '-WO10', 10, 'Extrude', 2000, 'IN_PROGRESS'
FROM fx_mo m;
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
INSERT INTO public.material_reservations (org_id, mo_id, item_id, product_id, quantity_reserved, status)
SELECT m.org, m.id, p.id, p.id, 200, 'reserved'
FROM fx_mo m JOIN public.products p ON p.org_id = m.org AND p.code LIKE 'AP211-FILM-%';
SELECT public.wardah_apply_stock_incoming(o, p, w, 5000, 2, 'Opening Stock', gen_random_uuid(), 'AP211-OPEN-' || left(o::text, 4), CURRENT_DATE, NULL)
FROM (VALUES ('52110211-0000-0000-0000-0000000000a1'::uuid, '52110211-0000-0000-0000-0000000002f1'::uuid, '52110211-0000-0000-0000-0000000000f1'::uuid),
             ('52110211-0000-0000-0000-0000000000a3'::uuid, '52110211-0000-0000-0000-0000000002f3'::uuid, '52110211-0000-0000-0000-0000000000f3'::uuid)) v(o, p, w);

-- Calendar of A (from two months back), snapshots of A's orders, backflush policy of A.
SELECT pg_temp.fx('52110211-0000-0000-0000-000000000a08', format('public.rpc_add_mfg_period_calendar_206(%L, %L, ''ap211'')',
  '52110211-0000-0000-0000-0000000000a1', (date_trunc('month', current_setting('f.l')::date) - interval '2 months')::date));
DO $snap$
DECLARE m record; v jsonb;
BEGIN
  FOR m IN SELECT * FROM fx_mo WHERE k <> 'N' ORDER BY k LOOP
    v := pg_temp.fx('52110211-0000-0000-0000-000000000a01', format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())', m.org, m.id));
    PERFORM pg_temp.fx('52110211-0000-0000-0000-000000000a02', format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)', m.org, v->>'id'));
  END LOOP;
END
$snap$;
SELECT pg_temp.fx('52110211-0000-0000-0000-000000000a08', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', %L, NULL, ''go live'')',
  '52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000000f1'));

-- Stage WIP logs (as owner). Month logs pass the 211 trigger (A has a calendar). A's one-day legacy logs bypass it.
ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_stage_wip_month_bounds_211;
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end) VALUES
  ('52110211-0000-0000-0000-0000000006a1', '52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000003a1',
   '52110211-0000-0000-0000-0000000000e1', current_setting('f.u')::date, current_setting('f.u')::date),
  ('52110211-0000-0000-0000-0000000006a2', '52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000003a1',
   '52110211-0000-0000-0000-0000000000e1', current_setting('f.l')::date, current_setting('f.l')::date);
ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_stage_wip_month_bounds_211;
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end)
SELECT ('52110211-0000-0000-0000-0000000005' || substr(m.id::text, 35, 2))::uuid, m.org, m.id,
       CASE WHEN m.k = 'F' THEN '52110211-0000-0000-0000-0000000000e3' ELSE '52110211-0000-0000-0000-0000000000e1' END::uuid,
       CASE WHEN m.k = 'E' THEN current_setting('f.ms')::date ELSE current_setting('f.pm')::date END,
       (CASE WHEN m.k = 'E' THEN current_setting('f.ms')::date ELSE current_setting('f.pm')::date END + interval '1 month' - interval '1 day')::date
FROM fx_mo m WHERE m.k IN ('B', 'C', 'E', 'F', 'K');
-- B, E and K's logs are closed (B and K: previous month; E: the current month). F's stage is retired afterwards.
ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
UPDATE public.stage_wip_log SET is_closed = true, closed_at = now()
 WHERE mo_id IN ('52110211-0000-0000-0000-0000000003b1', '52110211-0000-0000-0000-0000000003e1', '52110211-0000-0000-0000-0000000003a2');
ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;
UPDATE public.manufacturing_stages SET is_active = false WHERE id = '52110211-0000-0000-0000-0000000000e3';
