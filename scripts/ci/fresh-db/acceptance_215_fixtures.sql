-- Shared fixtures of the Migration 215 acceptance (manufacturing accounting completion, design
-- docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md approved at 58f8a33). Included with \ir inside the caller's transaction,
-- as the owner, on a Fresh DB through 215.
--
-- Organization M: two stages ROLL (order 10, work center WC-R) and FORM (order 20, WC-F); cost policy (205 RPCs) labor
-- 10.00/h and MACHINE_OH 10.00 per machine hour at both work centers; accounts 1310 raw materials, 1330 finished goods,
-- 1340 WIP (the single WIP control), 2510 applied labor, 2520 applied overhead, 5910 abnormal loss, 5901 period variance,
-- 3200 retained earnings, 5990 rounding; mappings MATERIAL_ISSUE / LABOR_APPLIED / OH_APPLIED / ABNORMAL_SCRAP /
-- MFG_PERIOD_VARIANCE / FG_RECEIPT on 1340, and ROUNDING_DIFFERENCE. Monthly accounting periods from last year to next
-- year, all open. The FG receipt rules travel with the 205 draft (rpc_set_mfg_fg_receipt_rules_215): company
-- on_period_costing, item FG-C on_completion.
-- The 214 cutover is a fixture (as in the 214 suites): opening stock FILM 100 kg = 100.00 on 1310 before it; after it the
-- organization is in p2. Material reaches WIP through pg_temp.mat: the 207 movement and cost_material (the 209 fixture
-- path) together with its registered WIP entry (Dr 1340 / Cr 3200, source material_issue), so the WIP control holds.
-- Months: P(n) = the organization month n months before the current one.

INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52150215-0000-0000-0000-0000000000a1', 'MC215 M', 'MC215-M', 'Asia/Riyadh'),
  ('52150215-0000-0000-0000-0000000000b1', 'MC215 B', 'MC215-B', 'Asia/Riyadh');
CREATE TEMP TABLE mc_users (k text PRIMARY KEY, id uuid, org uuid, admin boolean);
INSERT INTO mc_users VALUES
  ('admin',    '52150215-0000-0000-0000-000000000a01', '52150215-0000-0000-0000-0000000000a1', true),   -- org admin: settings, policy draft
  ('admin2',   '52150215-0000-0000-0000-000000000a02', '52150215-0000-0000-0000-0000000000a1', true),   -- org admin: policy approval, late pin
  ('counter',  '52150215-0000-0000-0000-000000000a03', '52150215-0000-0000-0000-0000000000a1', false),  -- counts/moves/records record
  ('checker',  '52150215-0000-0000-0000-000000000a04', '52150215-0000-0000-0000-0000000000a1', false),  -- counts/moves/records approve
  ('calc',     '52150215-0000-0000-0000-000000000a05', '52150215-0000-0000-0000-0000000000a1', false),  -- costing.calculate
  ('appr',     '52150215-0000-0000-0000-000000000a06', '52150215-0000-0000-0000-0000000000a1', false),  -- costing.approve
  ('poster',   '52150215-0000-0000-0000-000000000a07', '52150215-0000-0000-0000-0000000000a1', false),  -- costing.post (explicit) + orders.complete
  ('completer','52150215-0000-0000-0000-000000000a08', '52150215-0000-0000-0000-0000000000a1', false),  -- orders.complete only
  ('whset',    '52150215-0000-0000-0000-000000000a09', '52150215-0000-0000-0000-0000000000a1', false),  -- orders.update + orders.read
  ('reader',   '52150215-0000-0000-0000-000000000a0a', '52150215-0000-0000-0000-0000000000a1', false),  -- reports.financial.read + settings.read
  ('member',   '52150215-0000-0000-0000-000000000a0b', '52150215-0000-0000-0000-0000000000a1', false),  -- plain member
  ('calcpost', '52150215-0000-0000-0000-000000000a0c', '52150215-0000-0000-0000-0000000000a1', false),  -- calculate + costing.post (R4)
  ('expired',  '52150215-0000-0000-0000-000000000a0d', '52150215-0000-0000-0000-0000000000a1', false),  -- costing.post on an expired role
  ('b_admin',  '52150215-0000-0000-0000-000000000b01', '52150215-0000-0000-0000-0000000000b1', true);   -- org admin of B
GRANT SELECT ON mc_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@mc215.example.test' FROM mc_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, org, CASE WHEN admin THEN 'admin' ELSE 'user' END, true, admin FROM mc_users;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52150215-0000-0000-0000-0000000000c' || to_hex(n))::uuid, '52150215-0000-0000-0000-0000000000a1', 'MC215 r' || n, 'د' || n, true
FROM generate_series(1, 12) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT ('52150215-0000-0000-0000-0000000000c' || r.n)::uuid, p.id FROM (VALUES
  ('1', 'manufacturing.stage_counts.record'), ('1', 'manufacturing.stage_moves.record'), ('1', 'manufacturing.production_records.record'),
  ('2', 'manufacturing.stage_counts.record'), ('2', 'manufacturing.stage_counts.approve'), ('2', 'manufacturing.stage_moves.record'),
  ('2', 'manufacturing.stage_moves.approve'), ('2', 'manufacturing.production_records.approve'),
  ('3', 'manufacturing.costing.calculate'),
  ('4', 'manufacturing.costing.approve'), ('4', 'manufacturing.period_variances.approve'), ('4', 'manufacturing.period_variances.classify'),
  ('5', 'manufacturing.costing.post'), ('5', 'manufacturing.orders.complete'), ('5', 'manufacturing.orders.read'),
  ('6', 'manufacturing.orders.complete'),
  ('7', 'manufacturing.orders.update'), ('7', 'manufacturing.orders.read'),
  ('8', 'reports.financial.read'), ('8', 'manufacturing.settings.read'),
  ('9', 'manufacturing.costing.calculate'), ('9', 'manufacturing.costing.post'),
  ('a', 'manufacturing.costing.post'), ('a', 'manufacturing.orders.complete')
) r(n, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id, expires_at)
SELECT u.id, ('52150215-0000-0000-0000-0000000000c' || r.n)::uuid, '52150215-0000-0000-0000-0000000000a1', r.exp
FROM (VALUES ('counter', '1', NULL::timestamptz), ('checker', '2', NULL), ('calc', '3', NULL), ('appr', '4', NULL),
             ('poster', '5', NULL), ('completer', '6', NULL), ('whset', '7', NULL), ('reader', '8', NULL),
             ('calcpost', '9', NULL), ('expired', 'a', now() - interval '1 day')) r(k, n, exp)
JOIN mc_users u ON u.k = r.k;

INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance)
SELECT ('52150215-0000-0000-0000-00000000' || v.code)::uuid, '52150215-0000-0000-0000-0000000000a1', v.code, v.name, v.cat, v.sub, v.nb
FROM (VALUES
  ('1310', 'Raw materials', 'ASSET', 'inventory', 'DEBIT'),
  ('1330', 'Finished goods', 'ASSET', 'inventory', 'DEBIT'),
  ('1340', 'Work in process', 'ASSET', 'inventory', 'DEBIT'),
  ('2510', 'Applied labor', 'LIABILITY', 'other', 'CREDIT'),
  ('2520', 'Applied overhead', 'LIABILITY', 'other', 'CREDIT'),
  ('3200', 'Retained earnings', 'EQUITY', 'equity', 'CREDIT'),
  ('5101', 'Electricity', 'EXPENSE', 'OVERHEAD', 'DEBIT'),
  ('5901', 'Production period variances', 'EXPENSE', 'expense', 'DEBIT'),
  ('5910', 'Abnormal loss', 'EXPENSE', 'expense', 'DEBIT'),
  ('5990', 'Rounding differences', 'EXPENSE', 'expense', 'DEBIT')) v(code, name, cat, sub, nb);
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code)
SELECT '52150215-0000-0000-0000-0000000000a1', v.e, v.d, v.c FROM (VALUES
  ('MATERIAL_ISSUE', '1340', '1310'), ('LABOR_APPLIED', '1340', '2510'), ('OH_APPLIED', '1340', '2520'),
  ('ABNORMAL_SCRAP', '5910', '1340'), ('MFG_PERIOD_VARIANCE', '5901', '1340'), ('FG_RECEIPT', '1330', '1340'),
  ('ROUNDING_DIFFERENCE', '5990', '5990')) v(e, d, c);
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT '52150215-0000-0000-0000-0000000000a1', to_char(x.d, 'YYYY-MM'), 'P ' || to_char(x.d, 'YYYY-MM'), 'month', x.d,
       (x.d + interval '1 month' - interval '1 day')::date, extract(year FROM x.d)::int, 'open'
FROM generate_series(make_date(extract(year FROM now())::int - 1, 1, 1), make_date(extract(year FROM now())::int + 1, 12, 1), interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;

INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52150215-0000-0000-0000-0000000000d1', '52150215-0000-0000-0000-0000000000a1', 'WC-R', 'Rolling', true),
  ('52150215-0000-0000-0000-0000000000d2', '52150215-0000-0000-0000-0000000000a1', 'WC-F', 'Forming', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52150215-0000-0000-0000-0000000000e1', '52150215-0000-0000-0000-0000000000a1', 'ROLL', 'Rolling', 10, '52150215-0000-0000-0000-0000000000d1', true),
  ('52150215-0000-0000-0000-0000000000e2', '52150215-0000-0000-0000-0000000000a1', 'FORM', 'Forming', 20, '52150215-0000-0000-0000-0000000000d2', true);
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES
  ('52150215-0000-0000-0000-0000000000f1', '52150215-0000-0000-0000-0000000000a1', 'MC-RM', 'Raw materials', '52150215-0000-0000-0000-000000001310'),
  ('52150215-0000-0000-0000-0000000000f2', '52150215-0000-0000-0000-0000000000a1', 'MC-FG', 'Finished goods', '52150215-0000-0000-0000-000000001330'),
  ('52150215-0000-0000-0000-0000000000f3', '52150215-0000-0000-0000-0000000000a1', 'MC-FG2', 'Finished goods 2', '52150215-0000-0000-0000-000000001330'),
  ('52150215-0000-0000-0000-0000000000f4', '52150215-0000-0000-0000-0000000000a1', 'MC-NOACC', 'No account', NULL),
  ('52150215-0000-0000-0000-0000000000f9', '52150215-0000-0000-0000-0000000000b1', 'MC-B', 'Other org', NULL);
INSERT INTO public.categories (id, org_id, name) VALUES
  ('52150215-0000-0000-0000-0000000009c1', '52150215-0000-0000-0000-0000000000a1', 'Bags');
INSERT INTO public.items (id, org_id, code, name, category_id) VALUES
  ('52150215-0000-0000-0000-0000000002f1', '52150215-0000-0000-0000-0000000000a1', 'FILM', 'Film', NULL),
  ('52150215-0000-0000-0000-0000000001a1', '52150215-0000-0000-0000-0000000000a1', 'FG-P', 'Bag (period costing)', '52150215-0000-0000-0000-0000000009c1'),
  ('52150215-0000-0000-0000-0000000001a2', '52150215-0000-0000-0000-0000000000a1', 'FG-C', 'Bag (on completion)', '52150215-0000-0000-0000-0000000009c1');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable, category_id)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = CASE WHEN i.code = 'FILM' THEN 'KG' ELSE 'PCS' END AND org_id IS NULL),
       'Weighted Average', true, i.category_id
FROM public.items i WHERE i.org_id = '52150215-0000-0000-0000-0000000000a1';
INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active)
SELECT ('52150215-0000-0000-0000-00000000010' || n)::uuid, '52150215-0000-0000-0000-0000000000a1', 'MC-BOM-' || n,
       CASE WHEN n = 2 THEN '52150215-0000-0000-0000-0000000001a2'::uuid ELSE '52150215-0000-0000-0000-0000000001a1'::uuid END,
       1, n, '2025-01-01', 'APPROVED', true
FROM generate_series(1, 2) n;
INSERT INTO wardah_internal.mfg_period_calendars_206 (org_id, version_no, effective_from, timezone, reason, created_by) VALUES
  ('52150215-0000-0000-0000-0000000000a1', 1, '2024-01-01', 'Asia/Riyadh', 'MC215 fixture', '52150215-0000-0000-0000-000000000a01');

CREATE TEMP TABLE mc_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT, UPDATE ON mc_ids TO authenticated;
SELECT set_config('mc.org', '52150215-0000-0000-0000-0000000000a1', false);
SELECT set_config('mc.base', date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh')::date::text, false);
SELECT set_config('mc.today', (now() AT TIME ZONE 'Asia/Riyadh')::date::text, false);
CREATE FUNCTION pg_temp.p(n integer) RETURNS date LANGUAGE sql AS $fn$
  SELECT (current_setting('mc.base')::date - make_interval(months => n))::date $fn$;
CREATE FUNCTION pg_temp.pend(n integer) RETURNS date LANGUAGE sql AS $fn$
  SELECT (pg_temp.p(n) + interval '1 month' - interval '1 day')::date $fn$;
CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM mc_ids WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.keep(p_k text, p_id uuid) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO mc_ids VALUES (p_k, p_id) ON CONFLICT (k) DO UPDATE SET id = EXCLUDED.id RETURNING id $fn$;
CREATE FUNCTION pg_temp.uid(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM mc_users WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.st(n integer) RETURNS uuid LANGUAGE sql AS $fn$ SELECT ('52150215-0000-0000-0000-0000000000e' || n)::uuid $fn$;
CREATE FUNCTION pg_temp.wc(p text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT id FROM public.work_centers WHERE org_id = '52150215-0000-0000-0000-0000000000a1' AND code = p $fn$;
CREATE FUNCTION pg_temp.acc(p text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT ('52150215-0000-0000-0000-00000000' || p)::uuid $fn$;

-- Counts every check; pg_temp.ok / eq / sc fail the run at the first mismatch.
CREATE TEMP TABLE mc_checks (n serial PRIMARY KEY, label text);
GRANT SELECT, INSERT ON mc_checks TO authenticated;
GRANT USAGE ON SEQUENCE mc_checks_n_seq TO authenticated;
-- Runs p_call as p_user and requires p_expected ('OK' or text contained in SQLSTATE:message). A refused call leaves no trace.
CREATE FUNCTION pg_temp.sc(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb; v_role text := 'authenticated';
BEGIN
  IF p_user IN ('anon', 'service_role') THEN
    v_role := p_user; v_uid := '';
  ELSE
    SELECT COALESCE((SELECT id::text FROM mc_users WHERE k = p_user), '') INTO v_uid;
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', v_role)::text, true);
  PERFORM set_config('role', v_role, true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb' INTO v_res;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  IF (p_expected = 'OK' AND v_got <> 'OK') OR position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'MC215_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  INSERT INTO mc_checks (label) VALUES (p_label);
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got anycompatible, p_want anycompatible) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'MC215_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
  INSERT INTO mc_checks (label) VALUES (p_label);
END
$fn$;
CREATE FUNCTION pg_temp.ok(p boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p IS NOT TRUE THEN RAISE EXCEPTION 'MC215_FAIL [%]', p_label; END IF;
  INSERT INTO mc_checks (label) VALUES (p_label);
END
$fn$;

-- Runs p_sql as the owner (no claims) and requires the error text p_expected; the statement leaves no trace.
CREATE FUNCTION pg_temp.raises(p_label text, p_sql text, p_expected text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_got text := 'OK';
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'MC215_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  INSERT INTO mc_checks (label) VALUES (p_label);
END
$fn$;
-- Ledger balance of an account code (posted entries of M).
CREATE FUNCTION pg_temp.bal(p_code text, p_as_of date DEFAULT NULL) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  WHERE g.org_id = '52150215-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND l.account_id = pg_temp.acc(p_code)
    AND (p_as_of IS NULL OR g.entry_date <= p_as_of) $fn$;
-- Net of one entry on an account.
CREATE FUNCTION pg_temp.line(p_entry uuid, p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l WHERE l.entry_id = p_entry AND l.account_id = pg_temp.acc(p_code) $fn$;
CREATE FUNCTION pg_temp.entries() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.gl_entries WHERE org_id = '52150215-0000-0000-0000-0000000000a1' $fn$;
CREATE FUNCTION pg_temp.sles() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '52150215-0000-0000-0000-0000000000a1' $fn$;
CREATE FUNCTION pg_temp.fgbin(p_item uuid DEFAULT '52150215-0000-0000-0000-0000000001a1', p_wh uuid DEFAULT '52150215-0000-0000-0000-0000000000f2')
RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE((SELECT stock_value FROM public.bins WHERE product_id = p_item AND warehouse_id = p_wh), 0) $fn$;
CREATE FUNCTION pg_temp.fgqty(p_item uuid DEFAULT '52150215-0000-0000-0000-0000000001a1', p_wh uuid DEFAULT '52150215-0000-0000-0000-0000000000f2')
RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE((SELECT actual_qty FROM public.bins WHERE product_id = p_item AND warehouse_id = p_wh), 0) $fn$;
-- Fingerprint of everything 215 or its writers touch in M (a refused call must leave it unchanged).
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value_difference, gl_amount), ';' ORDER BY id) FROM public.stock_ledger_entries WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value), ';' ORDER BY id) FROM public.bins WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT string_agg(concat_ws(',', id, status, total_debit, entry_date), ';' ORDER BY id) FROM public.gl_entries WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT count(*) FROM public.gl_entry_lines WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT string_agg(concat_ws(',', id, state), ';' ORDER BY id) FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT string_agg(concat_ws(',', id, status, completed_quantity, total_cost, fg_warehouse_id), ';' ORDER BY id) FROM public.manufacturing_orders WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT count(*) FROM wardah_internal.mfg_stage_cost_postings_215),
    (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215),
    (SELECT count(*) FROM wardah_internal.mfg_wip_stage_ledger_215),
    (SELECT count(*) FROM wardah_internal.mfg_completions_215),
    (SELECT count(*) FROM wardah_internal.mfg_idempotency_keys_215),
    (SELECT count(*) FROM public.stage_costs WHERE org_id = current_setting('mc.org')::uuid),
    (SELECT count(*) FROM wardah_internal.inventory_gl_pending_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_system_entries_214)))
$fn$;

-- The cost policy (205 RPCs) with its FG receipt rules attached to the draft (215): labor 10.00/h, MACHINE_OH 10.00/h.
DO $policy$
DECLARE
  v_today date := wardah_internal.mfg_cost_policy_org_today_204('52150215-0000-0000-0000-0000000000a1', true);
  v_rule jsonb := jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10));
  v_draft jsonb;
  v jsonb;
BEGIN
  v_draft := jsonb_build_object(
    'effective_from', v_today::text, 'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 10, 'pin_event', 'mo_created',
    'overhead_pools', jsonb_build_array(
      jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours', 'rate', 10,
                         'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY'))),
    'work_center_rules', jsonb_build_array(
      jsonb_build_object('work_center_id', pg_temp.wc('WC-R'), 'labor_rate_per_hour', 10, 'pools', v_rule),
      jsonb_build_object('work_center_id', pg_temp.wc('WC-F'), 'labor_rate_per_hour', 10, 'pools', v_rule)),
    'budgets', jsonb_build_array(
      jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', pg_temp.acc('5101'), 'setup_related', false, 'amount', 9000)));
  v := pg_temp.sc('admin', 'policy draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, 0, gen_random_uuid())',
                  current_setting('mc.org'), v_draft));
  PERFORM pg_temp.keep('draft1', (v->>'draft_id')::uuid);
  PERFORM pg_temp.sc('admin', 'FG rules on the draft', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), v->>'draft_id', jsonb_build_array(
      jsonb_build_object('level', 'company', 'option', 'on_period_costing'),
      jsonb_build_object('level', 'item', 'ref_id', '52150215-0000-0000-0000-0000000001a2', 'option', 'on_completion'))));
  PERFORM pg_temp.sc('admin2', 'policy approve', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
                  current_setting('mc.org'), v->>'draft_id',
                  (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = (v->>'draft_id')::uuid)));
END
$policy$;

-- An order with one approved snapshot: ROLL (op 10, WC-R) then FORM (op 20, WC-F). p_item 'P' (on_period_costing by the
-- company rule) or 'C' (on_completion by the item rule). p_fgpin false simulates an order pinned before 215 (the 204 pin
-- without the 215 trigger), which needs the late pin.
CREATE FUNCTION pg_temp.mo(p_k text, p_item text DEFAULT 'P', p_wh boolean DEFAULT true, p_fgpin boolean DEFAULT true,
                           p_qty numeric DEFAULT 600) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_mo uuid := gen_random_uuid(); v_sn uuid := gen_random_uuid();
        v_item uuid := CASE p_item WHEN 'C' THEN '52150215-0000-0000-0000-0000000001a2'::uuid ELSE '52150215-0000-0000-0000-0000000001a1'::uuid END;
        x jsonb;
BEGIN
  IF NOT p_fgpin THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, product_id, quantity, status)
  VALUES (v_mo, current_setting('mc.org')::uuid, 'MC215-' || p_k, v_item, v_item, p_qty, 'in_progress');
  IF NOT p_fgpin THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE ALWAYS TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  INSERT INTO wardah_internal.mo_bom_snapshots_206 (id, org_id, mo_id, snapshot_no, source_bom_id, bom_number, bom_version, bom_status,
    bom_item_id, header_quantity, determination_date, effective_from_at, created_by, idempotency_key)
  VALUES (v_sn, current_setting('mc.org')::uuid, v_mo, 1,
          CASE p_item WHEN 'C' THEN '52150215-0000-0000-0000-000000000102'::uuid ELSE '52150215-0000-0000-0000-000000000101'::uuid END,
          'MC-BOM', 1, 'APPROVED', v_item, 1, '2025-01-01', '-infinity', pg_temp.uid('admin'), gen_random_uuid());
  FOR x IN SELECT e FROM jsonb_array_elements('[[10,1,"WC-R"],[20,2,"WC-F"]]'::jsonb) e LOOP
    INSERT INTO wardah_internal.mo_bom_snapshot_operations_206 (snapshot_id, org_id, bom_operation_id, operation_sequence, operation_code,
      operation_name, work_center_id, stage_id)
    VALUES (v_sn, current_setting('mc.org')::uuid, gen_random_uuid(), (x->>0)::integer, 'OP' || (x->>0), 'Op ' || (x->>0),
            pg_temp.wc(x->>2), pg_temp.st((x->>1)::integer));
    INSERT INTO wardah_internal.mo_bom_snapshot_lines_206 (snapshot_id, org_id, bom_line_id, line_sequence, item_id, product_id, line_type,
      quantity, scrap_factor_percent, operation_sequence, qty_per_unit)
    VALUES (v_sn, current_setting('mc.org')::uuid, gen_random_uuid(), (x->>0)::integer / 10, '52150215-0000-0000-0000-0000000002f1',
            '52150215-0000-0000-0000-0000000002f1', 'COMPONENT', 1, 0, (x->>0)::integer, 1);
  END LOOP;
  UPDATE wardah_internal.mo_bom_snapshots_206 SET status = 'approved', approved_by = pg_temp.uid('admin2'), approved_at = now() WHERE id = v_sn;
  PERFORM pg_temp.keep(p_k || '.sn', v_sn);
  PERFORM pg_temp.keep(p_k, v_mo);
  IF p_wh THEN
    PERFORM pg_temp.sc('whset', p_k || ' FG warehouse', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, NULL)',
      current_setting('mc.org'), v_mo, '52150215-0000-0000-0000-0000000000f2'));
  END IF;
  RETURN v_mo;
END
$fn$;
CREATE FUNCTION pg_temp.wip(p_mo text, p_stage integer, p_n integer) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
  VALUES (current_setting('mc.org')::uuid, pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n), pg_temp.pend(p_n))
  RETURNING id $fn$;
CREATE FUNCTION pg_temp.wip_id(p_mo text, p_stage integer, p_n integer) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT id FROM public.stage_wip_log WHERE mo_id = pg_temp.id(p_mo) AND stage_id = pg_temp.st(p_stage) AND period_start = pg_temp.p(p_n) $fn$;
-- An approved production record (206) of the stage, executed on the 2nd of month P(n).
CREATE FUNCTION pg_temp.rec(p_mo text, p_stage integer, p_n integer, p_good numeric, p_spoiled numeric) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, decided_by, decided_at, late_approval, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, p_spoiled,
         (pg_temp.p(p_n) + 1 + time '08:00') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + 1 + time '16:00') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n) + 1, pg_temp.p(p_n),
         0, false, false, 'approved', pg_temp.uid('counter'), now(), pg_temp.uid('checker'), now(), false, gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- An approved labor or machine input (run hours) of the stage in P(n), at the stage's work center.
CREATE FUNCTION pg_temp.inp(p_mo text, p_stage integer, p_n integer, p_kind text, p_qty numeric) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, status, recorded_by, submitted_at, decided_by, decided_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_kind, 'run', p_qty,
         (pg_temp.p(p_n) + 1 + time '08:00') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + 1 + time '16:00') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n) + 1, pg_temp.p(p_n),
         0, false, 'approved', pg_temp.uid('counter'), now(), pg_temp.uid('checker'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn') AND o.stage_id = pg_temp.st(p_stage)
  RETURNING id $fn$;
-- Material of p_value (p_qty kg, the record's expected quantity) to the stage WIP log of P(n): the 207 backflush movement and cost_material through the M194 owner path (as
-- the 209 fixtures), and, after the cutover, its registered WIP entry (Dr 1340 / Cr 3200; source material_issue) so the
-- WIP control holds as it would under the 214 poster.
CREATE FUNCTION pg_temp.mat(p_mo text, p_stage integer, p_n integer, p_value numeric, p_record uuid, p_qty numeric)
RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_id uuid; v_log uuid := pg_temp.wip_id(p_mo, p_stage, p_n); v_key uuid; v_e uuid := gen_random_uuid(); v_p2 boolean;
BEGIN
  INSERT INTO wardah_internal.mfg_issue_keys_207 (org_id, mo_id, stage_id, product_id)
  VALUES (current_setting('mc.org')::uuid, pg_temp.id(p_mo), pg_temp.st(p_stage), '52150215-0000-0000-0000-0000000002f1')
  ON CONFLICT (mo_id, stage_id, product_id) DO NOTHING;
  v_key := wardah_internal.mfg_issue_key_id_207(pg_temp.id(p_mo), pg_temp.st(p_stage), '52150215-0000-0000-0000-0000000002f1');
  INSERT INTO wardah_internal.mfg_issue_movements_207 (org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id, stock_quantity,
    value, warehouse_id, record_id, reverses_movement_id, stage_wip_log_id, posting_date, created_by)
  VALUES (current_setting('mc.org')::uuid, pg_temp.id(p_mo), pg_temp.st(p_stage), v_key, 'backflush', p_qty,
          '52150215-0000-0000-0000-0000000002f1', p_qty, p_value, '52150215-0000-0000-0000-0000000000f1', p_record, NULL, v_log,
          pg_temp.p(p_n) + 1, pg_temp.uid('admin'))
  RETURNING id INTO v_id;
  v_p2 := EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = current_setting('mc.org')::uuid);
  IF v_p2 THEN
    PERFORM wardah_internal.inventory_gl_gate_take_214(current_setting('mc.org')::uuid);
  END IF;
  PERFORM set_config('wardah.material_issue_wip_194', v_log::text, true);
  UPDATE public.stage_wip_log SET cost_material = COALESCE(cost_material, 0) + p_value WHERE id = v_log;
  PERFORM set_config('wardah.material_issue_wip_194', '', true);
  IF v_p2 THEN
    -- what the 214 poster does with its own pending row and gate marker (the entry is written below)
    DELETE FROM wardah_internal.inventory_gl_pending_214 WHERE kind = 'wip' AND wip_id = v_log AND xact = pg_current_xact_id();
    DELETE FROM wardah_internal.inventory_gl_txn_markers_214
    WHERE kind = 'gate' AND org_id = current_setting('mc.org')::uuid AND xact = pg_current_xact_id();
  END IF;
  IF v_p2 AND p_value <> 0 THEN
    INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
    VALUES (v_e, current_setting('mc.org')::uuid, 'MC-MAT-' || left(v_e::text, 8), pg_temp.p(p_n) + 1, 'adjustment', 'draft',
            p_value, p_value, 'MATERIAL_ISSUE');
    INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
      (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, v_e, 1, pg_temp.acc('1340'), p_value, 0),
      (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, v_e, 2, pg_temp.acc('3200'), 0, p_value);
    UPDATE public.gl_entries SET status = 'posted' WHERE id = v_e;
    INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
    VALUES (v_e, current_setting('mc.org')::uuid, 'material_issue', 'fixture');
  END IF;
  RETURN v_id;
END
$fn$;
CREATE FUNCTION pg_temp.count(p_mo text, p_stage integer, p_n integer, p_units numeric, p_mat numeric, p_conv numeric,
                              p_replaces uuid DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'count', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, %s, %s, %s, %L, %L, %L, gen_random_uuid())',
    current_setting('mc.org'), pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n), p_units, p_mat, p_conv,
    LEAST(pg_temp.pend(p_n), current_setting('mc.today')::date), p_replaces, 'end of month count'));
  PERFORM pg_temp.sc('checker', 'count approve', format('public.rpc_decide_stage_period_count_209(%L, %L, ''approve'', NULL)',
    current_setting('mc.org'), v->>'id'));
  RETURN (v->>'id')::uuid;
END
$fn$;
-- 209 moves through the single 213 entry point, with an operational reference.
CREATE FUNCTION pg_temp.move(p_mo text, p_kind text, p_from integer, p_to integer, p_n integer, p_units numeric) RETURNS uuid
LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'move', format(
    'public.rpc_record_stage_move_213(%L, %L, %L, %L, %L, %L, %s, %L, %L, NULL, NULL, gen_random_uuid())',
    current_setting('mc.org'), pg_temp.id(p_mo), p_kind, CASE WHEN p_from IS NULL THEN NULL ELSE pg_temp.st(p_from) END,
    pg_temp.st(p_to), pg_temp.p(p_n), p_units, pg_temp.p(p_n), 'MC-' || gen_random_uuid()));
  PERFORM pg_temp.sc('checker', 'move approve', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    current_setting('mc.org'), v->>'id'));
  RETURN (v->>'id')::uuid;
END
$fn$;
CREATE FUNCTION pg_temp.calc(p_label text, p_mo text, p_stage integer, p_n integer, p_expect text DEFAULT 'OK',
                             p_user text DEFAULT 'calc') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    current_setting('mc.org'), pg_temp.id(p_mo), pg_temp.st(p_stage), pg_temp.p(p_n)), p_expect) $fn$;
CREATE FUNCTION pg_temp.approve(p_label text, p_calc uuid, p_expect text DEFAULT 'OK', p_user text DEFAULT 'appr') RETURNS jsonb
LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_approve_stage_cost_209(%L, %L, gen_random_uuid())',
    current_setting('mc.org'), p_calc), p_expect) $fn$;
-- Calculates and approves; returns the calculation id (kept as p_k).
CREATE FUNCTION pg_temp.costed(p_k text, p_mo text, p_stage integer, p_n integer) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.calc(p_k || ' calculate', p_mo, p_stage, p_n);
  PERFORM pg_temp.approve(p_k || ' approve', (v->>'id')::uuid);
  RETURN pg_temp.keep(p_k, (v->>'id')::uuid);
END
$fn$;
-- 215 RPC wrappers.
CREATE FUNCTION pg_temp.post(p_label text, p_calc uuid, p_key text, p_expect text DEFAULT 'OK', p_user text DEFAULT 'poster',
                             p_units numeric DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_post_stage_cost_215(%L, %L, %L, %s)',
    current_setting('mc.org'), p_calc, p_key, COALESCE(p_units::text, 'NULL')), p_expect) $fn$;
CREATE FUNCTION pg_temp.complete(p_label text, p_mo text, p_key text, p_expect text DEFAULT 'OK', p_user text DEFAULT 'poster')
RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format('public.rpc_complete_manufacturing_order_215(%L, %L, %L)',
    current_setting('mc.org'), pg_temp.id(p_mo), p_key), p_expect) $fn$;
CREATE FUNCTION pg_temp.recon() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc('reader', 'reconciliation', format('public.rpc_subledger_gl_reconciliation(%L::date, %L::uuid)',
    current_setting('mc.today'), current_setting('mc.org'))) $fn$;
CREATE FUNCTION pg_temp.recon_zero() RETURNS boolean LANGUAGE sql AS $fn$
  SELECT (r->>'method') = 'p2' AND (r->>'all_balanced')::boolean FROM (SELECT pg_temp.recon() r) x $fn$;

-- Opening stock (mode none), then the 214 cutover fixture: FILM 100 kg = 100.00 on 1310; WIP and FG zero.
SELECT public.wardah_apply_stock_incoming('52150215-0000-0000-0000-0000000000a1', '52150215-0000-0000-0000-0000000002f1',
  '52150215-0000-0000-0000-0000000000f1', 100, 1, 'Opening Stock', gen_random_uuid(), 'MC-OPEN-1', NULL::date, NULL::uuid);
CREATE FUNCTION pg_temp.cutover() RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
  VALUES ('52150215-0000-0000-0000-00000000c000', current_setting('mc.org')::uuid, 'MC-CUT', pg_temp.p(3), 'adjustment', 'draft',
          100 + COALESCE((SELECT sum(round(COALESCE(cost_material, 0), 2)) FROM public.stage_wip_log WHERE org_id = current_setting('mc.org')::uuid), 0),
          100 + COALESCE((SELECT sum(round(COALESCE(cost_material, 0), 2)) FROM public.stage_wip_log WHERE org_id = current_setting('mc.org')::uuid), 0),
          'INVENTORY_CUTOVER');
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
    (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, '52150215-0000-0000-0000-00000000c000', 1, pg_temp.acc('1310'), 100, 0),
    (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, '52150215-0000-0000-0000-00000000c000', 2, pg_temp.acc('3200'), 0,
     100 + COALESCE((SELECT sum(round(COALESCE(cost_material, 0), 2)) FROM public.stage_wip_log WHERE org_id = current_setting('mc.org')::uuid), 0));
  IF EXISTS (SELECT 1 FROM public.stage_wip_log WHERE org_id = current_setting('mc.org')::uuid AND COALESCE(cost_material, 0) <> 0) THEN
    INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
    SELECT current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, '52150215-0000-0000-0000-00000000c000', 3, pg_temp.acc('1340'),
           sum(round(COALESCE(cost_material, 0), 2)), 0
    FROM public.stage_wip_log WHERE org_id = current_setting('mc.org')::uuid;
  END IF;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = '52150215-0000-0000-0000-00000000c000';
  INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before)
  SELECT current_setting('mc.org')::uuid, pg_temp.acc(v.c), v.r, v.o, 0
  FROM (VALUES ('1310', 'inventory', 100::numeric), ('1330', 'inventory', 0),
               ('1340', 'wip', COALESCE((SELECT sum(round(COALESCE(cost_material, 0), 2)) FROM public.stage_wip_log
                                         WHERE org_id = current_setting('mc.org')::uuid), 0))) v(c, r, o);
  INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
  SELECT current_setting('mc.org')::uuid, pg_temp.p(3), max(entry_seq), '52150215-0000-0000-0000-00000000c000' FROM public.stock_ledger_entries;
  INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
  VALUES ('52150215-0000-0000-0000-00000000c000', current_setting('mc.org')::uuid, 'inventory_cutover', 'fixture');
END
$fn$;

-- Scrap rule (209 D3): no normal spoilage, inspection at the end, so every spoiled unit is an abnormal loss.
SELECT pg_temp.sc('admin', 'company scrap rule 0%', format(
  'public.rpc_set_scrap_rule_209(%L, ''company'', NULL, NULL, NULL, NULL, 0, 100, %L, ''MC215 fixture'', gen_random_uuid())',
  current_setting('mc.org'), '2024-01-01'));
