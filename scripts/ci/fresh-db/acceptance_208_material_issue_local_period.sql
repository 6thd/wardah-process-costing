-- Acceptance for Migration 208 on a fresh database through 208 (docs/db/STAGE_COST_ENGINE_208_DESIGN.md §12,
-- runbook docs/db/MATERIAL_ISSUE_LOCAL_PERIOD_208_RUNBOOK.md).
--
-- The automatic material issue (207) must choose the stage WIP log by the organization's local date from the
-- 206 period calendar, not by CURRENT_DATE (the database session date, UTC on Supabase).
--
-- Section 1 runs end to end through the public RPCs, at the real transaction time. The calendar timezone is chosen
-- so that the local date ALWAYS differs from the UTC date: Asia/Riyadh between 21:00 and 24:00 UTC (the case of
-- design §12, e.g. 00:15 Riyadh on the 1st); otherwise from 10:00 UTC on, UTC+14 ('Etc/GMT-14') is already
-- tomorrow, and before 10:00 UTC, UTC-12 ('Etc/GMT+12') is still yesterday. Two
-- one-day WIP logs, W_U (the UTC date) and W_L (the local date), then tell the two rules apart:
--   1a. a new automatic issue charges W_L (on 207 alone it charges W_U: this is the RED step);
--   1b. after the period turns (W_L moved into the past, W_L2 is the local log), a correction's reversal still
--       credits the ORIGINAL log W_L and only the new issue charges W_L2;
--   1c. a manual issue (M192, unchanged, by CURRENT_DATE) charges W_U; its return credits W_U, not W_L2;
--   1d. the session TimeZone changes CURRENT_DATE but not the choice;
--   1e. with no open log on the local date the approval refuses (OPEN_STAGE_WIP_LOG_NOT_FOUND), stays
--       submitted and moves nothing, although W_U is open on the UTC date;
--   1f. a return whose original log is closed still refuses (MFG_ISSUE_ORIGINAL_WIP_CLOSED).
-- Section 2 pins the month boundary deterministically in Asia/Riyadh (design §12 (a) and (c)):
--   30 Nov 20:45 UTC = 23:45 Riyadh -> 30 November; 30 Nov 21:15 UTC = 00:15 Riyadh 1 Dec -> 1 December;
--   the exact instants either side of 21:00 UTC; before the first calendar version and with no calendar: refused.
-- Section 3: catalog (helper and replaced function closed to clients; body free of CURRENT_DATE).
-- Rolled back at the end.
\set ON_ERROR_STOP on

BEGIN;
SET LOCAL TimeZone = 'UTC';

-- ---------------------------------------------------------------------
-- Fixtures (as owner).
-- ---------------------------------------------------------------------
SELECT set_config('pr.tz', CASE WHEN (now() AT TIME ZONE 'Asia/Riyadh')::date <> (now() AT TIME ZONE 'UTC')::date THEN 'Asia/Riyadh'
                                 WHEN extract(hour FROM now() AT TIME ZONE 'UTC') >= 10 THEN 'Etc/GMT-14' ELSE 'Etc/GMT+12' END, false);
SELECT set_config('pr.u', (now() AT TIME ZONE 'UTC')::date::text, false);
SELECT set_config('pr.l', (now() AT TIME ZONE current_setting('pr.tz'))::date::text, false);
DO $tz$
BEGIN
  IF current_setting('pr.u')::date = current_setting('pr.l')::date OR CURRENT_DATE <> current_setting('pr.u')::date THEN
    RAISE EXCEPTION 'PR208_FIXTURE_DATES: u=% l=% current_date=%', current_setting('pr.u'), current_setting('pr.l'), CURRENT_DATE;
  END IF;
  RAISE NOTICE 'PR208 timezone % : UTC date % , local date %', current_setting('pr.tz'), current_setting('pr.u'), current_setting('pr.l');
END
$tz$;

INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52080208-0000-0000-0000-0000000000a1', 'PR208 A', 'PR208-A', current_setting('pr.tz')),
  ('52080208-0000-0000-0000-0000000000a2', 'PR208 Riyadh', 'PR208-R', 'Asia/Riyadh'),
  ('52080208-0000-0000-0000-0000000000a3', 'PR208 no calendar', 'PR208-N', 'Asia/Riyadh');
CREATE TEMP TABLE pr_users (k text PRIMARY KEY, id uuid);
INSERT INTO pr_users VALUES
  ('planner',  '52080208-0000-0000-0000-000000000a01'),
  ('snapappr', '52080208-0000-0000-0000-000000000a02'),
  ('recorder', '52080208-0000-0000-0000-000000000a03'),
  ('approver', '52080208-0000-0000-0000-000000000a04'),
  ('issuer',   '52080208-0000-0000-0000-000000000a05'),
  ('settings', '52080208-0000-0000-0000-000000000a06');
GRANT SELECT ON pr_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@pr208.example.test' FROM pr_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, '52080208-0000-0000-0000-0000000000a1', 'user', true, false FROM pr_users;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52080208-0000-0000-0000-0000000000c' || n)::uuid, '52080208-0000-0000-0000-0000000000a1', 'PR208 r' || n, 'د' || n, true
FROM generate_series(1, 6) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52080208-0000-0000-0000-0000000000c1', 'manufacturing.bom_snapshots.create'),
  ('52080208-0000-0000-0000-0000000000c2', 'manufacturing.bom_snapshots.approve'),
  ('52080208-0000-0000-0000-0000000000c3', 'manufacturing.production_records.record'),
  ('52080208-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve'),
  ('52080208-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve_late'),
  ('52080208-0000-0000-0000-0000000000c5', 'manufacturing.material_consumption.consume'),
  ('52080208-0000-0000-0000-0000000000c5', 'manufacturing.material_issue.return'),
  ('52080208-0000-0000-0000-0000000000c6', 'manufacturing.settings.update'),
  ('52080208-0000-0000-0000-0000000000c6', 'manufacturing.settings.read')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT u.id, ('52080208-0000-0000-0000-0000000000c' || r.n)::uuid, '52080208-0000-0000-0000-0000000000a1'
FROM (VALUES ('planner', 1), ('snapappr', 2), ('recorder', 3), ('approver', 4), ('issuer', 5), ('settings', 6)) r(k, n)
JOIN pr_users u ON u.k = r.k;

INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52080208-0000-0000-0000-0000000000d1', '52080208-0000-0000-0000-0000000000a1', 'WC-EXT', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52080208-0000-0000-0000-0000000000e1', '52080208-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52080208-0000-0000-0000-0000000000d1', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES
  ('52080208-0000-0000-0000-0000000000f1', '52080208-0000-0000-0000-0000000000a1', 'PR208-WH', 'Raw materials');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('52080208-0000-0000-0000-0000000000a1', 1,
        wardah_internal.mfg_cost_policy_org_today_204('52080208-0000-0000-0000-0000000000a1', true) - 60,
        'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'pr208');
UPDATE wardah_internal.material_issue_wo_policies
   SET allowed_statuses = ARRAY['IN_PROGRESS']
 WHERE org_id = '52080208-0000-0000-0000-0000000000a1';

INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52080208-0000-0000-0000-0000000002f1', '52080208-0000-0000-0000-0000000000a1', 'FILM', 'Film'),
  ('52080208-0000-0000-0000-0000000001a1', '52080208-0000-0000-0000-0000000000a1', 'FG-A', 'Bag A');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id = '52080208-0000-0000-0000-0000000002f1';
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active) VALUES
  ('52080208-0000-0000-0000-0000000001aa', '52080208-0000-0000-0000-0000000000a1', 'BOM-A', '52080208-0000-0000-0000-0000000001a1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id) VALUES
  ('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000001aa', 10, 'EXT', 'Extrude', '52080208-0000-0000-0000-0000000000d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type) VALUES
  ('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000001aa', 1, '52080208-0000-0000-0000-0000000002f1', '52080208-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status) VALUES
  ('52080208-0000-0000-0000-0000000003a1', '52080208-0000-0000-0000-0000000000a1', 'PR208-A', '52080208-0000-0000-0000-0000000001a1', 2000, 'in_progress');
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', now() AT TIME ZONE current_setting('pr.tz')) - interval '2 months')::date + 1
WHERE org_id = '52080208-0000-0000-0000-0000000000a1';
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
VALUES ('52080208-0000-0000-0000-0000000004a1', '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
        '52080208-0000-0000-0000-0000000000d1', 'PR208-A-WO10', 10, 'Extrude', 2000, 'IN_PROGRESS');
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
-- W_U holds the UTC date only; W_L holds the local date only.
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end) VALUES
  ('52080208-0000-0000-0000-0000000005a1', '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
   '52080208-0000-0000-0000-0000000000e1', current_setting('pr.u')::date, current_setting('pr.u')::date),
  ('52080208-0000-0000-0000-0000000005b1', '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
   '52080208-0000-0000-0000-0000000000e1', current_setting('pr.l')::date, current_setting('pr.l')::date);
INSERT INTO public.material_reservations (org_id, mo_id, item_id, product_id, quantity_reserved, status) VALUES
  ('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1', '52080208-0000-0000-0000-0000000002f1',
   '52080208-0000-0000-0000-0000000002f1', 200, 'reserved');
SELECT public.wardah_apply_stock_incoming('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000002f1',
       '52080208-0000-0000-0000-0000000000f1', 1000, 2, 'Opening Stock', gen_random_uuid(), 'PR208-OPEN', CURRENT_DATE, NULL);

CREATE TEMP TABLE pr_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT, UPDATE ON pr_ids TO authenticated;
SELECT set_config('pr.cal', (date_trunc('month', now() AT TIME ZONE current_setting('pr.tz')) - interval '2 months')::date::text, false);

-- Runs p_call as p_user and requires p_expected ('OK' or a code in the error). A refused call leaves no trace.
CREATE FUNCTION pg_temp.pr(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb;
BEGIN
  SELECT COALESCE((SELECT id::text FROM pr_users WHERE k = p_user), '') INTO v_uid;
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
    RAISE EXCEPTION 'PR208_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM pr_ids WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'PR208_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.cost(p_wip uuid) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(cost_material, 0) FROM public.stage_wip_log WHERE id = p_wip $fn$;
CREATE FUNCTION pg_temp.set_wip(p_wip uuid, p_start date, p_end date, p_closed boolean) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
  UPDATE public.stage_wip_log SET period_start = p_start, period_end = p_end, is_closed = p_closed,
         closed_at = CASE WHEN p_closed THEN now() END
   WHERE id = p_wip;
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;
END
$fn$;
CREATE FUNCTION pg_temp.record(p_k text, p_good numeric) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.pr('recorder', p_k || ' record', format(
    'public.rpc_record_production_206(%L, %L, 10, %L, %s, 0, now() - interval ''2 minutes'', now() - interval ''1 minute'', %L, gen_random_uuid())',
    '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1', '52080208-0000-0000-0000-0000000004a1', p_good, p_k));
  INSERT INTO pr_ids VALUES (p_k, (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', p_k || ' submit', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)', '52080208-0000-0000-0000-0000000000a1', v->>'id'));
  RETURN v;
END
$fn$;
CREATE FUNCTION pg_temp.approve(p_k text, p_expect text DEFAULT 'OK') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.pr('approver', p_k || ' approve', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''approve'', ''shift sheet'')',
    '52080208-0000-0000-0000-0000000000a1', pg_temp.id(p_k)), p_expect) $fn$;

SELECT pg_temp.pr('settings', 'calendar', format('public.rpc_add_mfg_period_calendar_206(%L, %L, ''pr208'')',
  '52080208-0000-0000-0000-0000000000a1', current_setting('pr.cal')));
DO $snap$
DECLARE v jsonb;
BEGIN
  v := pg_temp.pr('planner', 'snapshot', format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())',
    '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1'));
  PERFORM pg_temp.pr('snapappr', 'approve snapshot', format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)',
    '52080208-0000-0000-0000-0000000000a1', v->>'id'));
END
$snap$;
SELECT pg_temp.pr('settings', 'policy set', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', %L, NULL, ''go live'')',
  '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000000f1'));

-- ---------------------------------------------------------------------
-- 1. End to end at the real transaction time (local date <> UTC date).
-- ---------------------------------------------------------------------
DO $e2e$
DECLARE
  F  uuid := '52080208-0000-0000-0000-0000000002f1';
  WU uuid := '52080208-0000-0000-0000-0000000005a1';
  WL uuid := '52080208-0000-0000-0000-0000000005b1';
  WL2 uuid := '52080208-0000-0000-0000-0000000005c1';
  L date := current_setting('pr.l')::date;
  v jsonb; v_val numeric; c_u numeric; c_l numeric; c_l2 numeric; v_mc uuid; v_unit numeric;
  v_sle bigint; v_bin numeric;
BEGIN
  -- 1a. R1: 100 good x 0.05 = 5 kg. The new issue charges the LOCAL log.
  PERFORM pg_temp.record('R1', 100);
  v := pg_temp.approve('R1');
  IF (v->'backflush'->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN
    RAISE EXCEPTION 'PR208_1A_NEW_ISSUE_WIP_ROW: charged % (UTC log %, local log %)', v->'backflush'->>'stage_wip_log_id', WU, WL;
  END IF;
  PERFORM pg_temp.eq('1a issued qty', (v->'backflush'->'issued'->0->>'quantity')::numeric, 5);
  v_val := (SELECT value FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = pg_temp.id('R1') AND kind = 'backflush');
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = pg_temp.id('R1') AND kind = 'backflush') <> WL THEN
    RAISE EXCEPTION 'PR208_1A_MOVEMENT_ROW';
  END IF;
  PERFORM pg_temp.eq('1a local log charged', pg_temp.cost(WL), v_val);
  PERFORM pg_temp.eq('1a UTC log untouched', pg_temp.cost(WU), 0);
  RAISE NOTICE 'PR208_1A_LOCAL_LOG_OK';

  -- 1b. The period turns: W_L becomes a past log (still open), W_L2 is today's local log.
  --     Correction R1 100 -> 60: reversal of 5 credits W_L (original); the new issue of 3 charges W_L2.
  PERFORM pg_temp.set_wip(WL, L - 60, L - 30, false);
  INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end)
  VALUES (WL2, '52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
          '52080208-0000-0000-0000-0000000000e1', L, L);
  c_u := pg_temp.cost(WU); c_l := pg_temp.cost(WL);
  v := pg_temp.pr('recorder', 'correct R1 down', format('public.rpc_correct_production_record_207(%L, %L, 60, 0, ''miscounted'', gen_random_uuid())',
    '52080208-0000-0000-0000-0000000000a1', pg_temp.id('R1')));
  INSERT INTO pr_ids VALUES ('R1v2', (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'submit R1v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52080208-0000-0000-0000-0000000000a1', pg_temp.id('R1v2')));
  v := pg_temp.approve('R1v2');
  IF (v->'backflush'->'reversed'->0->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL
     OR (v->'backflush'->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL2 THEN
    RAISE EXCEPTION 'PR208_1B_ROWS: %', v->'backflush';
  END IF;
  PERFORM pg_temp.eq('1b reversed qty', (v->'backflush'->'reversed'->0->>'quantity')::numeric, 5);
  PERFORM pg_temp.eq('1b issued qty', (v->'backflush'->'issued'->0->>'quantity')::numeric, 3);
  PERFORM pg_temp.eq('1b original log credited', pg_temp.cost(WL), c_l - v_val);
  PERFORM pg_temp.eq('1b new local log charged', pg_temp.cost(WL2),
    (SELECT value FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = pg_temp.id('R1v2') AND kind = 'backflush'));
  PERFORM pg_temp.eq('1b UTC log untouched', pg_temp.cost(WU), c_u);
  RAISE NOTICE 'PR208_1B_REVERSAL_ORIGINAL_LOG_OK';

  -- 1c. A manual issue through M192 (unchanged: CURRENT_DATE) charges W_U; its return credits W_U only.
  v := pg_temp.pr('issuer', 'manual issue', format(
    'public.rpc_consume_material_event(%L, %L, gen_random_uuid(), jsonb_build_array(jsonb_build_object(''item_id'', %L, ''reservation_id'', %L, ''warehouse_id'', %L, ''work_order_id'', %L, ''uom_id'', %L, ''quantity'', 4, ''consumption_type'', ''MANUAL'')))',
    '52080208-0000-0000-0000-0000000003a1', '52080208-0000-0000-0000-0000000000e1', F,
    (SELECT id FROM public.material_reservations WHERE mo_id = '52080208-0000-0000-0000-0000000003a1'),
    '52080208-0000-0000-0000-0000000000f1', '52080208-0000-0000-0000-0000000004a1',
    (SELECT base_uom_id FROM public.products WHERE id = F)));
  v_mc := (v->'consumption_ids'->>0)::uuid;
  INSERT INTO pr_ids VALUES ('M1', v_mc);
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id = v_mc AND kind = 'manual') <> WU THEN
    RAISE EXCEPTION 'PR208_1C_MANUAL_ROW';
  END IF;
  v_unit := (SELECT total_cost / consumed_quantity FROM public.material_consumption WHERE id = v_mc);
  c_u := pg_temp.cost(WU); c_l2 := pg_temp.cost(WL2);
  v := pg_temp.pr('issuer', 'return 2', format('public.rpc_return_material_issue_207(%L, %L, 2, ''left over'', gen_random_uuid())',
    '52080208-0000-0000-0000-0000000000a1', v_mc));
  IF (v->>'stage_wip_log_id')::uuid IS DISTINCT FROM WU THEN RAISE EXCEPTION 'PR208_1C_RETURN_ROW: %', v; END IF;
  PERFORM pg_temp.eq('1c UTC log credited', pg_temp.cost(WU), c_u - 2 * v_unit);
  PERFORM pg_temp.eq('1c local log untouched', pg_temp.cost(WL2), c_l2);
  RAISE NOTICE 'PR208_1C_RETURN_ORIGINAL_LOG_OK';

  -- 1d. The session TimeZone moves CURRENT_DATE but not the choice of the current log.
  PERFORM set_config('TimeZone', 'Pacific/Kiritimati', true);
  IF wardah_internal.mfg_issue_lock_wip_207('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
                                            '52080208-0000-0000-0000-0000000000e1') IS DISTINCT FROM WL2 THEN
    RAISE EXCEPTION 'PR208_1D_SESSION_TZ_KIRITIMATI';
  END IF;
  PERFORM set_config('TimeZone', 'Etc/GMT+12', true);
  IF wardah_internal.mfg_issue_lock_wip_207('52080208-0000-0000-0000-0000000000a1', '52080208-0000-0000-0000-0000000003a1',
                                            '52080208-0000-0000-0000-0000000000e1') IS DISTINCT FROM WL2 THEN
    RAISE EXCEPTION 'PR208_1D_SESSION_TZ_MINUS12';
  END IF;
  PERFORM set_config('TimeZone', 'UTC', true);
  RAISE NOTICE 'PR208_1D_SESSION_TIMEZONE_INDEPENDENT_OK';

  -- 1e. No open log on the local date (W_L2 closed) while W_U is open on the UTC date: refused, nothing moves.
  PERFORM pg_temp.set_wip(WL2, L, L, true);
  PERFORM pg_temp.record('R2', 40);
  v_sle := (SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '52080208-0000-0000-0000-0000000000a1');
  v_bin := (SELECT actual_qty FROM public.bins WHERE product_id = F AND warehouse_id = '52080208-0000-0000-0000-0000000000f1');
  c_u := pg_temp.cost(WU);
  PERFORM pg_temp.approve('R2', 'OPEN_STAGE_WIP_LOG_NOT_FOUND');
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('R2')) <> 'submitted' THEN
    RAISE EXCEPTION 'PR208_1E_STATUS';
  END IF;
  PERFORM pg_temp.eq('1e ledger rows', (SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '52080208-0000-0000-0000-0000000000a1'), v_sle);
  PERFORM pg_temp.eq('1e bin', (SELECT actual_qty FROM public.bins WHERE product_id = F AND warehouse_id = '52080208-0000-0000-0000-0000000000f1'), v_bin);
  PERFORM pg_temp.eq('1e UTC log not used', pg_temp.cost(WU), c_u);
  RAISE NOTICE 'PR208_1E_NO_LOCAL_LOG_REFUSED_OK';

  -- 1f. The original log of the manual issue closes: its return still refuses.
  PERFORM pg_temp.set_wip(WU, current_setting('pr.u')::date, current_setting('pr.u')::date, true);
  PERFORM pg_temp.pr('issuer', 'return after close', format('public.rpc_return_material_issue_207(%L, %L, 1, ''late'', gen_random_uuid())',
    '52080208-0000-0000-0000-0000000000a1', v_mc), 'MFG_ISSUE_ORIGINAL_WIP_CLOSED');
  RAISE NOTICE 'PR208_1F_CLOSED_ORIGINAL_REFUSED_OK';
END
$e2e$;

-- ---------------------------------------------------------------------
-- 2. The month boundary in Asia/Riyadh (deterministic instants).
-- ---------------------------------------------------------------------
INSERT INTO wardah_internal.mfg_period_calendars_206 (org_id, version_no, effective_from, timezone, reason, created_by)
VALUES ('52080208-0000-0000-0000-0000000000a2', 1, '2026-01-01', 'Asia/Riyadh', 'pr208', '52080208-0000-0000-0000-000000000a06');
DO $riyadh$
DECLARE
  R uuid := '52080208-0000-0000-0000-0000000000a2';
  v_got text;
BEGIN
  PERFORM pg_temp.eq('2 (c) 23:45 Riyadh on 30 Nov',
    wardah_internal.mfg_issue_local_date_208(R, '2026-11-30 20:45:00+00') - date '2026-11-30', 0);
  PERFORM pg_temp.eq('2 last microsecond of November in Riyadh',
    wardah_internal.mfg_issue_local_date_208(R, '2026-11-30 20:59:59.999999+00') - date '2026-11-30', 0);
  PERFORM pg_temp.eq('2 Riyadh midnight',
    wardah_internal.mfg_issue_local_date_208(R, '2026-11-30 21:00:00+00') - date '2026-12-01', 0);
  PERFORM pg_temp.eq('2 (a) 00:15 Riyadh on 1 Dec (UTC still 30 Nov)',
    wardah_internal.mfg_issue_local_date_208(R, '2026-11-30 21:15:00+00') - date '2026-12-01', 0);
  PERFORM pg_temp.eq('2 first local hour of the calendar',
    wardah_internal.mfg_issue_local_date_208(R, '2025-12-31 22:00:00+00') - date '2026-01-01', 0);
  -- Same answers whatever the session TimeZone.
  PERFORM set_config('TimeZone', 'America/Los_Angeles', true);
  PERFORM pg_temp.eq('2 session tz ignored',
    wardah_internal.mfg_issue_local_date_208(R, '2026-11-30 21:15:00+00') - date '2026-12-01', 0);
  PERFORM set_config('TimeZone', 'UTC', true);
  -- Before the first version, with no calendar, or with no instant: refused, never a UTC fallback.
  BEGIN
    PERFORM wardah_internal.mfg_issue_local_date_208(R, '2025-12-31 20:59:59+00');
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF v_got <> '55000:MFG_PERIOD_CALENDAR_NOT_IN_FORCE' THEN RAISE EXCEPTION 'PR208_2_BEFORE_CALENDAR: %', v_got; END IF;
  BEGIN
    PERFORM wardah_internal.mfg_issue_local_date_208('52080208-0000-0000-0000-0000000000a3', now());
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF v_got <> '55000:MFG_PERIOD_CALENDAR_NOT_IN_FORCE' THEN RAISE EXCEPTION 'PR208_2_NO_CALENDAR: %', v_got; END IF;
  BEGIN
    PERFORM wardah_internal.mfg_issue_local_date_208(R, NULL);
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF v_got <> '55000:MFG_PERIOD_CALENDAR_NOT_IN_FORCE' THEN RAISE EXCEPTION 'PR208_2_NULL_INSTANT: %', v_got; END IF;
  -- The current-log choice itself refuses without a calendar (needs the current log).
  BEGIN
    PERFORM wardah_internal.mfg_issue_lock_wip_207('52080208-0000-0000-0000-0000000000a3', gen_random_uuid(), gen_random_uuid());
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF v_got <> '55000:MFG_PERIOD_CALENDAR_NOT_IN_FORCE' THEN RAISE EXCEPTION 'PR208_2_LOCK_NO_CALENDAR: %', v_got; END IF;
  RAISE NOTICE 'PR208_2_RIYADH_MONTH_BOUNDARY_OK';
END
$riyadh$;

-- ---------------------------------------------------------------------
-- 3. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_sig text;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY['wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)',
                               'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'] LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE') OR has_function_privilege('public', v_sig, 'EXECUTE')
       OR (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'PR208_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure)
     LIKE '%CURRENT_DATE%' THEN
    RAISE EXCEPTION 'PR208_LOCK_WIP_STILL_USES_CURRENT_DATE';
  END IF;
  -- Independent review (2026-12-03): the approval reads the calendar, so it takes the 206 shared calendar
  -- lock before the order lock (206's documented order), and the calendar lock is taken before any read.
  SELECT prosrc INTO v_sig FROM pg_proc WHERE oid = 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure;
  IF position('mfg_production_lock_org_shared_206(p_org_id)' IN v_sig) = 0
     OR position('mfg_production_lock_org_shared_206(p_org_id)' IN v_sig) > position('mfg_production_lock_mo_206(v_mo)' IN v_sig)
     OR position('mfg_production_lock_mo_206(v_mo)' IN v_sig) > position('mfg_backflush_on_approve_207' IN v_sig) THEN
    RAISE EXCEPTION 'PR208_TRANSITION_CALENDAR_LOCK_ORDER';
  END IF;
  RAISE NOTICE 'PR208_CATALOG_OK';
END
$catalog$;

DO $done$ BEGIN RAISE NOTICE 'MATERIAL_ISSUE_LOCAL_PERIOD_208_ACCEPTANCE_OK'; END $done$;
ROLLBACK;
