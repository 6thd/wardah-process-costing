-- Acceptance for Migration 214, review 2026-12-07 item 2: the automatic issue (207 backflush on production-record
-- approval) with its P2 journal entry, end to end through the public RPCs as authenticated users:
--   BF1  first approval: one entry, lines = Δround2 of the bin and of the WIP log, rounding = the gap; recon zero;
--   BF2  a further record;
--   BF3  correction DOWN: the replaced version's backflush is reversed at its original value and the difference issued,
--        all in ONE entry for the approval of the correction; recon zero;
--   BF4  no duplicate: replaying the correction by its key and approving it again write no record, movement or entry;
--   BF5  correction UP: reversal + larger issue, one entry; recon zero;
--   BF6  failure of the entry rolls back the whole approval (record still submitted; no SLE row, bin, WIP, movement,
--        reservation, backflush result or entry): (a) an entry already exists under the record's key
--        (INVENTORY_GL_ENTRY_ALREADY_POSTED), (b) the entry needs a rounding line and its mapping is inactive,
--        (c) the MATERIAL_ISSUE mapping is inactive (MATERIAL_ISSUE_MAPPING_MISSING), (d) the period of today is
--        closed (refused before any stock move); review 2026-12-07 P2, the account itself not postable while its
--        mapping stays active (INVENTORY_GL_ACCOUNT_NOT_POSTABLE): (e) WIP 1340 inactive, (f) inventory 1310
--        allow_posting = false, (g) rounding 5990 inactive; after each, the same approval succeeds once the cause is
--        removed.
-- The expected lines are recomputed in the test from the stored subledger (bin stock_value and cost_material before
-- and after each approval), independently of the poster's pending rows; BF1 is also given by hand.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_backflush_gl.sql
\set ON_ERROR_STOP 1
BEGIN;
DO $chk$
BEGIN
  IF to_regclass('wardah_internal.inventory_gl_gates_214') IS NULL THEN
    RAISE EXCEPTION 'GL214_NOT_APPLIED';
  END IF;
END
$chk$;
SET TimeZone = 'UTC';

-- ---------------------------------------------------------------------------------------------------------------
-- Fixtures (owner). Org B: one order A (BOM film 0.05 kg per unit, stage S1), warehouse WH on 1310, WIP 1340.
-- ---------------------------------------------------------------------------------------------------------------
INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', 'GL214 BF', 'GL214-BF', 'Asia/Riyadh');
SELECT set_config('f.l', (now() AT TIME ZONE 'Asia/Riyadh')::date::text, false);
SELECT set_config('f.y', extract(year FROM current_setting('f.l')::date)::int::text, false);
CREATE TEMP TABLE bf_users (k text PRIMARY KEY, id uuid);
INSERT INTO bf_users VALUES
  ('planner',  '5214bf00-0000-0000-0000-000000000a01'), ('snapappr', '5214bf00-0000-0000-0000-000000000a02'),
  ('recorder', '5214bf00-0000-0000-0000-000000000a03'), ('approver', '5214bf00-0000-0000-0000-000000000a04'),
  ('settings', '5214bf00-0000-0000-0000-000000000a06'), ('reader',   '5214bf00-0000-0000-0000-000000000a08');
GRANT SELECT ON bf_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@gl214bf.example.test' FROM bf_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, '5214bf00-0000-0000-0000-0000000000a1', 'user', true, false FROM bf_users;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('5214bf00-0000-0000-0000-0000000000c' || n)::uuid, '5214bf00-0000-0000-0000-0000000000a1', 'BF r' || n, 'د' || n, true
FROM generate_series(1, 8) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('5214bf00-0000-0000-0000-0000000000c1', 'manufacturing.bom_snapshots.create'),
  ('5214bf00-0000-0000-0000-0000000000c2', 'manufacturing.bom_snapshots.approve'),
  ('5214bf00-0000-0000-0000-0000000000c3', 'manufacturing.production_records.record'),
  ('5214bf00-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve'),
  ('5214bf00-0000-0000-0000-0000000000c4', 'manufacturing.stage_costs.create'),
  ('5214bf00-0000-0000-0000-0000000000c6', 'manufacturing.settings.update'),
  ('5214bf00-0000-0000-0000-0000000000c6', 'manufacturing.settings.read'),
  ('5214bf00-0000-0000-0000-0000000000c8', 'reports.financial.read')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT u.id, ('5214bf00-0000-0000-0000-0000000000c' || substr(u.id::text, 36, 1))::uuid, '5214bf00-0000-0000-0000-0000000000a1'
FROM bf_users u;

INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('5214bf00-0000-0000-0000-000000001310', '5214bf00-0000-0000-0000-0000000000a1', '1310', 'Inventory', 'ASSET', 'inventory', 'DEBIT'),
  ('5214bf00-0000-0000-0000-000000001340', '5214bf00-0000-0000-0000-0000000000a1', '1340', 'WIP', 'ASSET', 'inventory', 'DEBIT'),
  ('5214bf00-0000-0000-0000-000000003200', '5214bf00-0000-0000-0000-0000000000a1', '3200', 'Retained earnings', 'EQUITY', 'equity', 'CREDIT'),
  ('5214bf00-0000-0000-0000-000000005990', '5214bf00-0000-0000-0000-0000000000a1', '5990', 'Rounding differences', 'EXPENSE', 'expense', 'DEBIT');
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', 'MATERIAL_ISSUE', '1340', '1310'),
  ('5214bf00-0000-0000-0000-0000000000a1', 'ROUNDING_DIFFERENCE', '5990', '5990');
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT '5214bf00-0000-0000-0000-0000000000a1', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d,
       (d + interval '1 month' - interval '1 day')::date, extract(year FROM d)::int, 'open'
FROM generate_series(make_date(current_setting('f.y')::int - 1, 1, 1), make_date(current_setting('f.y')::int + 1, 12, 1), interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;

INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('5214bf00-0000-0000-0000-0000000000d1', '5214bf00-0000-0000-0000-0000000000a1', 'BF-WC', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('5214bf00-0000-0000-0000-0000000000e1', '5214bf00-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '5214bf00-0000-0000-0000-0000000000d1', true);
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES
  ('5214bf00-0000-0000-0000-0000000000f1', '5214bf00-0000-0000-0000-0000000000a1', 'BF-WH', 'Raw', '5214bf00-0000-0000-0000-000000001310');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('5214bf00-0000-0000-0000-0000000000a1', 1,
        wardah_internal.mfg_cost_policy_org_today_204('5214bf00-0000-0000-0000-0000000000a1', true) - 90,
        'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'gl214bf');
UPDATE wardah_internal.material_issue_wo_policies SET allowed_statuses = ARRAY['IN_PROGRESS']
 WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1';
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('5214bf00-0000-0000-0000-0000000002f1', '5214bf00-0000-0000-0000-0000000000a1', 'BF-FILM', 'Film'),
  ('5214bf00-0000-0000-0000-0000000001a1', '5214bf00-0000-0000-0000-0000000000a1', 'BF-FG', 'Bag');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.id = '5214bf00-0000-0000-0000-0000000002f1';
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active) VALUES
  ('5214bf00-0000-0000-0000-0000000001aa', '5214bf00-0000-0000-0000-0000000000a1', 'BF-BOM', '5214bf00-0000-0000-0000-0000000001a1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000001aa', 10, 'EXT', 'Extrude', '5214bf00-0000-0000-0000-0000000000d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000001aa', 1, '5214bf00-0000-0000-0000-0000000002f1', '5214bf00-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status) VALUES
  ('5214bf00-0000-0000-0000-0000000003a1', '5214bf00-0000-0000-0000-0000000000a1', 'BF-MO-A', '5214bf00-0000-0000-0000-0000000001a1', 5000, 'in_progress');
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', current_setting('f.l')::date) - interval '2 months')::date + 1
WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1';
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status) VALUES
  ('5214bf00-0000-0000-0000-0000000004a1', '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000003a1',
   '5214bf00-0000-0000-0000-0000000000d1', 'BF-WO10', 10, 'Extrude', 5000, 'IN_PROGRESS');
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
INSERT INTO public.material_reservations (id, org_id, mo_id, item_id, product_id, quantity_reserved, status) VALUES
  ('5214bf00-0000-0000-0000-0000000007a1', '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000003a1',
   '5214bf00-0000-0000-0000-0000000002f1', '5214bf00-0000-0000-0000-0000000002f1', 250, 'reserved');
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end) VALUES
  ('5214bf00-0000-0000-0000-0000000006a1', '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000003a1',
   '5214bf00-0000-0000-0000-0000000000e1', date_trunc('month', current_setting('f.l')::date)::date,
   (date_trunc('month', current_setting('f.l')::date) + interval '1 month' - interval '1 day')::date);
-- Opening stock (mode none): FILM 300 kg = 1000.0000 and a second lot 0.3 kg = 1.0050 (a value that rounds unevenly).
SELECT public.wardah_apply_stock_incoming('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000002f1',
  '5214bf00-0000-0000-0000-0000000000f1', 300, 10.0 / 3, 'Opening Stock', gen_random_uuid(), 'BF-OPEN-1', NULL::date, NULL::uuid);
SELECT public.wardah_apply_stock_incoming('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000002f1',
  '5214bf00-0000-0000-0000-0000000000f1', 0.3, 3.35, 'Opening Stock', gen_random_uuid(), 'BF-OPEN-2', NULL::date, NULL::uuid);

CREATE TEMP TABLE bf_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT ON bf_ids TO authenticated;
-- Runs p_call as p_user; p_expected 'OK' or a text the error must contain. A refused call leaves no trace.
CREATE FUNCTION pg_temp.as_user(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text := (SELECT id::text FROM bf_users WHERE k = p_user); v_res jsonb;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb' INTO v_res;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  IF (p_expected = 'OK' AND v_got <> 'OK') OR position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'GL214BF_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RAISE NOTICE 'PASS % (%)', p_label, CASE WHEN p_expected = 'OK' THEN 'accepted' ELSE p_expected END;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.ok(p boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p IS NOT TRUE THEN RAISE EXCEPTION 'GL214BF_FAIL: %', p_label; END IF;
  RAISE NOTICE 'PASS %', p_label;
END
$fn$;
CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM bf_ids WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.bin() RETURNS numeric LANGUAGE sql AS $fn$
  SELECT stock_value FROM public.bins WHERE product_id = '5214bf00-0000-0000-0000-0000000002f1' AND warehouse_id = '5214bf00-0000-0000-0000-0000000000f1' $fn$;
CREATE FUNCTION pg_temp.wip() RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(cost_material, 0) FROM public.stage_wip_log WHERE id = '5214bf00-0000-0000-0000-0000000006a1' $fn$;
CREATE FUNCTION pg_temp.bal(p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  JOIN public.gl_accounts a ON a.id = l.account_id
  WHERE g.org_id = '5214bf00-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND a.code = p_code $fn$;
CREATE FUNCTION pg_temp.entries() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.gl_entries WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' $fn$;
-- Net amount of an entry on an account (debit - credit).
CREATE FUNCTION pg_temp.line(p_entry uuid, p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_accounts a ON a.id = l.account_id
  WHERE l.entry_id = p_entry AND a.code = p_code $fn$;
CREATE FUNCTION pg_temp.recon_zero() RETURNS boolean LANGUAGE sql AS $fn$
  SELECT (r->>'method') = 'p2' AND (r->>'all_balanced')::boolean
  FROM (SELECT pg_temp.as_user('reader', 'reconciliation', format('public.rpc_subledger_gl_reconciliation(%L::date, %L::uuid)',
          current_setting('f.l'), '5214bf00-0000-0000-0000-0000000000a1')) r) x $fn$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, stock_value_difference, gl_amount), ';' ORDER BY id) FROM public.stock_ledger_entries WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value), ';' ORDER BY id) FROM public.bins WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, cost_material), ';' ORDER BY id) FROM public.stage_wip_log WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, kind, value), ';' ORDER BY id) FROM wardah_internal.mfg_issue_movements_207 WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, quantity_consumed), ';' ORDER BY id) FROM public.material_reservations WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT count(*) FROM wardah_internal.mfg_backflush_results_207),
    (SELECT string_agg(concat_ws(',', id, status), ';' ORDER BY id) FROM wardah_internal.mfg_production_records_206 WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, status, total_debit), ';' ORDER BY id) FROM public.gl_entries WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, account_id, debit, credit), ';' ORDER BY id) FROM public.gl_entry_lines WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'),
    (SELECT count(*) FROM wardah_internal.inventory_gl_rounding_sources_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_system_entries_214)))
$fn$;
CREATE FUNCTION pg_temp.record(p_k text, p_good numeric, p_spoiled numeric, p_minutes_ago integer) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.as_user('recorder', p_k || ' record', format(
    'public.rpc_record_production_206(%L, %L, 10, %L, %s, %s, now() - interval ''%s minutes'', now() - interval ''%s minutes'', %L, gen_random_uuid())',
    '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000003a1', '5214bf00-0000-0000-0000-0000000004a1',
    p_good, p_spoiled, p_minutes_ago, p_minutes_ago - 1, p_k));
  INSERT INTO bf_ids VALUES (p_k, (v->>'id')::uuid);
  PERFORM pg_temp.as_user('recorder', p_k || ' submit', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)', '5214bf00-0000-0000-0000-0000000000a1', v->>'id'));
END
$fn$;
CREATE FUNCTION pg_temp.approve(p_k text, p_expect text DEFAULT 'OK') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.as_user('approver', p_k || ' approve', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''approve'', ''shift sheet'')',
    '5214bf00-0000-0000-0000-0000000000a1', pg_temp.id(p_k)), p_expect) $fn$;
CREATE FUNCTION pg_temp.correct(p_k text, p_of text, p_good numeric, p_key uuid, p_spoiled numeric DEFAULT 0) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.as_user('recorder', p_k || ' correction', format('public.rpc_correct_production_record_207(%L, %L, %s, %s, ''recount'', %L)',
    '5214bf00-0000-0000-0000-0000000000a1', pg_temp.id(p_of), p_good, p_spoiled, p_key));
  IF NOT (v->>'replayed')::boolean THEN
    INSERT INTO bf_ids VALUES (p_k, (v->>'id')::uuid);
    PERFORM pg_temp.as_user('recorder', p_k || ' submit', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
      '5214bf00-0000-0000-0000-0000000000a1', v->>'id'));
  END IF;
  RETURN v;
END
$fn$;
-- Approves p_k and checks the P2 entry against the subledger: exactly one new entry, keyed by the record, whose
-- lines are 1310 = Δround2(bin), 1340 = Δround2(WIP), 5990 = -(sum of the two), and the reconciliation is zero.
CREATE FUNCTION pg_temp.approve_checked(p_k text, p_label text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE
  v_b0 numeric := pg_temp.bin(); v_w0 numeric := pg_temp.wip(); v_n0 bigint := pg_temp.entries();
  v jsonb; v_e uuid; v_inv numeric; v_wipd numeric;
BEGIN
  v := pg_temp.approve(p_k);
  v_inv := round(pg_temp.bin(), 2) - round(v_b0, 2);
  v_wipd := round(pg_temp.wip(), 2) - round(v_w0, 2);
  SELECT id INTO v_e FROM public.gl_entries WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'
    AND idempotency_key = 'mfg-issue-214:backflush:' || pg_temp.id(p_k)::text;
  PERFORM pg_temp.ok(pg_temp.entries() = v_n0 + 1 AND v_e IS NOT NULL AND (v->'backflush'->'gl'->>'entry_id')::uuid = v_e
                     AND (SELECT status = 'posted' AND reference_type = 'MATERIAL_BACKFLUSH' AND entry_date = current_setting('f.l')::date
                          FROM public.gl_entries WHERE id = v_e)
                     AND EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_system_entries_214 s WHERE s.entry_id = v_e),
                     p_label || ': one posted entry keyed by the record, dated today, registered as a system entry');
  PERFORM pg_temp.ok(pg_temp.line(v_e, '1310') = v_inv AND pg_temp.line(v_e, '1340') = v_wipd
                     AND pg_temp.line(v_e, '5990') = -(v_inv + v_wipd)
                     AND (SELECT count(*) FROM public.gl_entry_lines WHERE entry_id = v_e)
                         = (v_inv <> 0)::int + (v_wipd <> 0)::int + ((v_inv + v_wipd) <> 0)::int,
                     format('%s: lines = subledger: inventory %s, WIP %s, rounding %s', p_label, v_inv, v_wipd, -(v_inv + v_wipd)));
  PERFORM pg_temp.ok(pg_temp.recon_zero(), p_label || ': reconciliation exactly zero');
  RETURN v;
END
$fn$;

SELECT pg_temp.as_user('settings', 'calendar', format('public.rpc_add_mfg_period_calendar_206(%L, %L, ''gl214bf'')',
  '5214bf00-0000-0000-0000-0000000000a1', (date_trunc('month', current_setting('f.l')::date) - interval '2 months')::date));
DO $snap$
DECLARE v jsonb;
BEGIN
  v := pg_temp.as_user('planner', 'snapshot', format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())',
    '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000003a1'));
  PERFORM pg_temp.as_user('snapappr', 'snapshot approve', format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)',
    '5214bf00-0000-0000-0000-0000000000a1', v->>'id'));
END
$snap$;
SELECT pg_temp.as_user('settings', 'backflush policy', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', %L, NULL, ''go live'')',
  '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000000f1'));

-- Cutover (fixture; what the cutover writes): bin 300.3 kg = 1001.0050 -> 1310 opening 1001.01; WIP 0.
SELECT pg_temp.ok(pg_temp.bin() = 1001.0050, 'BF0 opening bin 1000.0000 + 1.0050 = 1001.0050');
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('5214bf00-0000-0000-0000-00000000c000', '5214bf00-0000-0000-0000-0000000000a1', 'BF-CUT', current_setting('f.l')::date,
        'adjustment', 'draft', 1001.01, 1001.01, 'INVENTORY_CUTOVER');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-00000000c000', 1, '5214bf00-0000-0000-0000-000000001310', 1001.01, 0),
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-00000000c000', 2, '5214bf00-0000-0000-0000-000000003200', 0, 1001.01);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '5214bf00-0000-0000-0000-00000000c000';
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-000000001310', 'inventory', 1001.01, 0),
  ('5214bf00-0000-0000-0000-0000000000a1', '5214bf00-0000-0000-0000-000000001340', 'wip', 0, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
SELECT '5214bf00-0000-0000-0000-0000000000a1', current_setting('f.l')::date, max(entry_seq), '5214bf00-0000-0000-0000-00000000c000'
FROM public.stock_ledger_entries;
INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
VALUES ('5214bf00-0000-0000-0000-00000000c000', '5214bf00-0000-0000-0000-0000000000a1', 'inventory_cutover', 'fixture');
SELECT pg_temp.ok(pg_temp.recon_zero(), 'BF0 reconciliation zero at the cutover (method p2)');

-- ---------------------------------------------------------------------------------------------------------------
-- BF1: R1 780 good + 20 spoiled = 800 units x 0.05 = 40 kg. By hand: svd = -round(40 x 1001.0050 / 300.3, 4)
--      = -round(133.33399..., 4) = -133.3340; bin 867.6710 -> 867.67, inventory 867.67 - 1001.01 = -133.34;
--      WIP 133.3340 -> 133.33; rounding = -(-133.34 + 133.33) = +0.01 (debit 5990).
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.record('R1', 780, 20, 30);
SELECT pg_temp.approve_checked('R1', 'BF1');
SELECT pg_temp.ok(pg_temp.bin() = 867.6710 AND pg_temp.wip() = 133.3340
                  AND pg_temp.bal('1310') = 1001.01 - 133.34 AND pg_temp.bal('1340') = 133.33 AND pg_temp.bal('5990') = 0.01,
                  'BF1 by hand: inventory -133.34, WIP +133.33, rounding +0.01');

-- BF2: R2 +200 units = 10 kg.
SELECT pg_temp.record('R2', 200, 0, 25);
SELECT pg_temp.approve_checked('R2', 'BF2');

-- BF3: correction DOWN R2 200 -> 100: the 10 kg of R2 reversed at their original value, 5 kg issued; one entry.
SELECT pg_temp.correct('R2v2', 'R2', 100, '5214bf00-0000-0000-0000-00000000ca01');
SELECT set_config('f.r2val', (SELECT value::text FROM wardah_internal.mfg_issue_movements_207
                              WHERE record_id = pg_temp.id('R2') AND kind = 'backflush'), false);
SELECT pg_temp.approve_checked('R2v2', 'BF3 correction down');
SELECT pg_temp.ok((SELECT count(*) = 1 AND min(value) = current_setting('f.r2val')::numeric
                   FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = pg_temp.id('R2v2') AND kind = 'backflush_reversal')
                  AND (SELECT count(*) = 1 AND min(quantity) = 5 FROM wardah_internal.mfg_issue_movements_207
                       WHERE record_id = pg_temp.id('R2v2') AND kind = 'backflush')
                  AND (SELECT stock_value_difference = current_setting('f.r2val')::numeric FROM public.stock_ledger_entries s
                       JOIN wardah_internal.mfg_issue_movements_207 m ON m.id = s.source_line_id
                       WHERE m.record_id = pg_temp.id('R2v2') AND m.kind = 'backflush_reversal'),
                  'BF3 the reversal returns the original value as stored (t4) and the difference is issued, in the same entry');

-- BF4: no duplicate. The correction replays by its key; approving it again and approving the original are refused;
-- nothing changes.
SELECT set_config('f.s', pg_temp.state(), false);
SELECT pg_temp.ok((pg_temp.correct('R2v2', 'R2', 100, '5214bf00-0000-0000-0000-00000000ca01')->>'replayed')::boolean,
                  'BF4a the correction replays by its key (no second record)');
SELECT pg_temp.approve('R2v2', 'MFG_PRODUCTION_STATUS_INVALID');
SELECT pg_temp.approve('R1', 'MFG_PRODUCTION_STATUS_INVALID');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.s'), 'BF4b replay and repeated approvals: no row, movement, line or entry');

-- BF5: correction UP R1 800 -> 900 units (good 880 + 20 spoiled): reverse 40 kg at its original value, issue 45.
SELECT pg_temp.correct('R1v2', 'R1', 880, '5214bf00-0000-0000-0000-00000000ca02', 20);
SELECT pg_temp.approve_checked('R1v2', 'BF5 correction up');
SELECT pg_temp.ok((SELECT sum(CASE WHEN kind = 'backflush' THEN quantity ELSE -quantity END) = 45 + 5
                   FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = '5214bf00-0000-0000-0000-0000000003a1'),
                  'BF5 net issued = expected (900 + 100 units) x 0.05 = 50 kg');

-- ---------------------------------------------------------------------------------------------------------------
-- BF6: a failing entry rolls the whole approval back. Record R3 (+100 units = 5 kg) stays submitted each time.
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.record('R3', 100, 0, 20);
SELECT set_config('f.s', pg_temp.state(), false);
-- (a) an entry already holds the record's key (here a draft without lines, inserted by the owner).
SAVEPOINT bf6a;
INSERT INTO public.gl_entries (org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, idempotency_key)
VALUES ('5214bf00-0000-0000-0000-0000000000a1', 'BF-DUP', current_setting('f.l')::date, 'manual', 'draft', 0, 0,
        'mfg-issue-214:backflush:' || pg_temp.id('R3')::text);
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'INVENTORY_GL_ENTRY_ALREADY_POSTED');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa'), 'BF6a entry key taken: the approval rolled back entirely (no stock, WIP, movement, result, entry)');
ROLLBACK TO SAVEPOINT bf6a;
-- (b) the entry needs a rounding line (here +0.01) and the ROUNDING_DIFFERENCE mapping is inactive: refused by the
--     poster after every stock move of the approval was written.
SAVEPOINT bf6b;
UPDATE public.gl_event_mappings SET is_active = false WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND event_code = 'ROUNDING_DIFFERENCE';
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'ROUNDING_DIFFERENCE_MAPPING_MISSING');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa')
                  AND (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('R3')) = 'submitted',
                  'BF6b the entry failed after the stock moves: the approval rolled back entirely; the record is still submitted');
ROLLBACK TO SAVEPOINT bf6b;
-- (c) the MATERIAL_ISSUE mapping is inactive.
SAVEPOINT bf6c;
UPDATE public.gl_event_mappings SET is_active = false WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND event_code = 'MATERIAL_ISSUE';
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'MATERIAL_ISSUE_MAPPING_MISSING');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa'), 'BF6c mapping missing: the approval rolled back entirely');
ROLLBACK TO SAVEPOINT bf6c;
-- (d) today's period is closed: refused before any stock move.
SAVEPOINT bf6d;
UPDATE public.accounting_periods SET status = 'closed'
 WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'PERIOD');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa'), 'BF6d closed period: refused, nothing written');
ROLLBACK TO SAVEPOINT bf6d;
-- Review 2026-12-07, P2: the account itself is not postable while its mapping stays ACTIVE (the mapping check alone
-- passes). Each refused by the poster after the stock moves; the approval rolls back entirely.
-- (e) the WIP account 1340 deactivated.
SAVEPOINT bf6e;
UPDATE public.gl_accounts SET is_active = false WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND code = '1340';
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa')
                  AND (SELECT is_active FROM public.gl_event_mappings WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND event_code = 'MATERIAL_ISSUE')
                  AND (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('R3')) = 'submitted',
                  'BF6h WIP account 1340 inactive, mapping active: refused, the approval rolled back entirely');
ROLLBACK TO SAVEPOINT bf6e;
-- (f) the inventory account 1310 does not allow posting.
SAVEPOINT bf6f;
UPDATE public.gl_accounts SET allow_posting = false WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND code = '1310';
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa'), 'BF6i inventory account 1310 allow_posting = false: refused, rolled back entirely');
ROLLBACK TO SAVEPOINT bf6f;
-- (g) the rounding account 5990 deactivated, its ROUNDING_DIFFERENCE mapping active, the entry needs +0.01 on it.
SAVEPOINT bf6g;
UPDATE public.gl_accounts SET is_active = false WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1' AND code = '5990';
SELECT set_config('f.sa', pg_temp.state(), false);
SELECT pg_temp.approve('R3', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE');
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.sa'), 'BF6j rounding account 5990 inactive, mapping active: refused, rolled back entirely');
ROLLBACK TO SAVEPOINT bf6g;
SELECT pg_temp.ok(pg_temp.state() = current_setting('f.s'), 'BF6e after the seven failures the organization is exactly as before');
-- The cause removed, the same approval succeeds once, with its entry.
SELECT pg_temp.approve_checked('R3', 'BF6f R3 approved after the failures');
SELECT pg_temp.ok((SELECT count(*) FROM public.gl_entries WHERE idempotency_key = 'mfg-issue-214:backflush:' || pg_temp.id('R3')::text) = 1,
                  'BF6g one entry for R3');

-- Totals: every backflush approval wrote exactly one entry; the rounding identity holds; nothing pending.
SELECT pg_temp.ok((SELECT count(*) FROM public.gl_entries WHERE org_id = '5214bf00-0000-0000-0000-0000000000a1'
                     AND reference_type = 'MATERIAL_BACKFLUSH') = 5
                  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214)
                  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_txn_markers_214)
                  AND pg_temp.recon_zero(),
                  'BF7 five approvals, five entries; no pending row or marker left; reconciliation zero');
SET CONSTRAINTS ALL IMMEDIATE;
SELECT 'GL214 BACKFLUSH GL: ALL PASS' AS result;
ROLLBACK;
