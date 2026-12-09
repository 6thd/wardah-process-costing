-- Acceptance for Migration 215, Codex review of 58401406 (P2): FG receipt rules match the order's finished good by both of
-- its identities. An order carries an item (manufacturing_orders.item_id) and a stock product (product_id) that may differ
-- (196 create_order maps one to the other). Every case runs in a subtransaction that is rolled back; the run fails, listing
-- "CX_RED <case>: want ... got ...", when an outcome differs. On the 58401406 body the cases marked RED fail (CI step
-- "RED on 58401406"); on the current body all pass.
--   X0 control: item = product (Bag, category Bags): the category rule                           (holds on 58401406)
--   X1 item FG-X (rule on_completion), product FG-XP (no rule, no category): the item rule
--                                                                     (RED on 58401406: the company rule)
--   X2 item FG-Z (category Bags, rule on_completion), product FG-ZP (no category): the category rule
--                                                                     (RED on 58401406: the company rule)
--   X3 item rule on_completion and product rule on_period_costing: refused MFG_FG_POLICY_RULE_AMBIGUOUS
--                                                                     (RED on 58401406: the product's rule)
--   X4 the late pin of X1's order (pinned in 204 before the FG pin): the item rule              (RED on 58401406)
--   X5 item and product rules with the same option: the rule of the item identity is recorded   (RED on 58401406)
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_215_codex1.sql
\set ON_ERROR_STOP on
BEGIN;
DO $chk$
BEGIN
  IF to_regclass('wardah_internal.mfg_stage_cost_postings_215') IS NULL THEN
    RAISE EXCEPTION 'MC215_NOT_APPLIED';
  END IF;
END
$chk$;
SET TimeZone = 'UTC';
\ir acceptance_215_fixtures.sql

CREATE TEMP TABLE cx (n serial PRIMARY KEY, label text, want text, got text);
CREATE FUNCTION pg_temp.out(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text;
BEGIN
  SELECT COALESCE((SELECT id::text FROM mc_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::text' INTO v_got;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  RETURN v_got;
END
$fn$;
CREATE FUNCTION pg_temp.recx(p_label text, p_want text, p_got text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO cx (label, want, got) VALUES (p_label, p_want, p_got) $fn$;

-- Finished goods whose item and stock product differ. FG-X / FG-XP: item without category, product without category.
-- FG-Z / FG-ZP: item in category Bags, product without category.
INSERT INTO public.items (id, org_id, code, name, category_id) VALUES
  ('52150215-0000-0000-0000-0000000003a1', '52150215-0000-0000-0000-0000000000a1', 'FG-X', 'Bag X (item)', NULL),
  ('52150215-0000-0000-0000-0000000003a3', '52150215-0000-0000-0000-0000000000a1', 'FG-Z', 'Bag Z (item)', '52150215-0000-0000-0000-0000000009c1');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable, category_id)
SELECT x.id::uuid, '52150215-0000-0000-0000-0000000000a1', x.code, x.code || ' (product)' AS name, (SELECT id FROM public.uoms WHERE code = 'PCS' AND org_id IS NULL),
       'Weighted Average', true, NULL
FROM (VALUES ('52150215-0000-0000-0000-0000000003b1', 'FG-XP'), ('52150215-0000-0000-0000-0000000003b3', 'FG-ZP')) x(id, code);

-- A new policy version (effective tomorrow) with p_rules: drafted by admin, rules attached, approved by admin2.
CREATE FUNCTION pg_temp.version_x(p_rules jsonb) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb; v_d uuid;
BEGIN
  v := pg_temp.sc('admin', 'CX draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, %s, gen_random_uuid())',
    current_setting('mc.org'), jsonb_build_object(
      'effective_from', (wardah_internal.mfg_cost_policy_org_today_204(current_setting('mc.org')::uuid, true) + 1)::text,
      'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 12, 'pin_event', 'mo_created',
      'overhead_pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours',
        'rate', 10, 'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY'))),
      'work_center_rules', jsonb_build_array(
        jsonb_build_object('work_center_id', pg_temp.wc('WC-R'), 'labor_rate_per_hour', 12,
          'pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10))),
        jsonb_build_object('work_center_id', pg_temp.wc('WC-F'), 'labor_rate_per_hour', 12,
          'pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10)))),
      'budgets', jsonb_build_array(jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', pg_temp.acc('5101'),
        'setup_related', false, 'amount', 9000))),
    (SELECT max(version_no) FROM wardah_internal.mfg_cost_policy_versions WHERE org_id = current_setting('mc.org')::uuid)));
  v_d := (v->>'draft_id')::uuid;
  PERFORM pg_temp.sc('admin', 'CX rules', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)', current_setting('mc.org'), v_d, p_rules));
  PERFORM pg_temp.sc('admin2', 'CX approve', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)', current_setting('mc.org'), v_d,
    (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d)));
  RETURN (SELECT id FROM wardah_internal.mfg_cost_policy_versions WHERE idempotency_key = v_d);
END
$fn$;
-- An order of (p_item, p_product) pinned in 204 to p_version; the FG pin is written at that pin event unless p_fire is
-- false. Returns the FG pin as option/rule level, or the refusal.
CREATE FUNCTION pg_temp.order_x(p_k text, p_item uuid, p_product uuid, p_version uuid, p_fire boolean DEFAULT true) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE v_mo uuid := gen_random_uuid(); v_got text;
BEGIN
  ALTER TABLE public.manufacturing_orders DISABLE TRIGGER pin_mo_cost_policy_204;
  INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, product_id, quantity, status)
  VALUES (v_mo, current_setting('mc.org')::uuid, 'MC215-' || p_k, p_item, p_product, 10, 'in_progress');
  ALTER TABLE public.manufacturing_orders ENABLE TRIGGER pin_mo_cost_policy_204;
  PERFORM pg_temp.keep(p_k, v_mo);
  IF NOT p_fire THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  BEGIN
    INSERT INTO wardah_internal.mo_cost_policy_pins (mo_id, org_id, policy_version_id, pinned_on, pin_source)
    SELECT v_mo, v.org_id, v.id, v.effective_from, 'mo_created' FROM wardah_internal.mfg_cost_policy_versions v WHERE v.id = p_version;
    v_got := COALESCE((SELECT p.option || '/' || r.level || ':' || COALESCE(r.ref_id::text, '-')
                       FROM wardah_internal.mo_fg_receipt_pins_215 p JOIN wardah_internal.mfg_fg_receipt_rules_215 r ON r.id = p.rule_id
                       WHERE p.mo_id = v_mo), 'no pin');
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  IF NOT p_fire THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE ALWAYS TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  RETURN v_got;
END
$fn$;

DO $x$
DECLARE
  c_item_p constant uuid := '52150215-0000-0000-0000-0000000001a1';  -- Bag (item = product, category Bags)
  c_x constant uuid := '52150215-0000-0000-0000-0000000003a1';
  c_xp constant uuid := '52150215-0000-0000-0000-0000000003b1';
  c_z constant uuid := '52150215-0000-0000-0000-0000000003a3';
  c_zp constant uuid := '52150215-0000-0000-0000-0000000003b3';
  c_bags constant uuid := '52150215-0000-0000-0000-0000000009c1';
  v_rules jsonb;
  v_v uuid;
  v_got text;
  v_got4 text;
  v_g0 text;
  v_g1 text;
  v_g2 text;
BEGIN
  v_rules := jsonb_build_array(
    jsonb_build_object('level', 'company', 'option', 'on_period_costing'),
    jsonb_build_object('level', 'item_category', 'ref_id', c_bags, 'option', 'on_completion'),
    jsonb_build_object('level', 'item', 'ref_id', c_x, 'option', 'on_completion'));
  -- X0, X1, X2, X4 on one version
  BEGIN
    v_v := pg_temp.version_x(v_rules);
    v_g0 := pg_temp.order_x('X0', c_item_p, c_item_p, v_v);
    v_g1 := pg_temp.order_x('X1', c_x, c_xp, v_v);
    v_g2 := pg_temp.order_x('X2', c_z, c_zp, v_v);
    PERFORM pg_temp.eq('X4 order pinned in 204 only', pg_temp.order_x('X4', c_x, c_xp, v_v, false), 'no pin');
    v_got4 := pg_temp.out('admin2', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, NULL, ''late pin, item differs from product'')',
                                          current_setting('mc.org'), pg_temp.id('X4')));
    v_got4 := CASE WHEN left(v_got4, 1) = '{' THEN (v_got4::jsonb->>'option') || '/' || COALESCE((
                SELECT r.level || ':' || r.ref_id FROM wardah_internal.mo_fg_receipt_pins_215 p
                JOIN wardah_internal.mfg_fg_receipt_rules_215 r ON r.id = p.rule_id WHERE p.mo_id = pg_temp.id('X4')), 'no rule')
              ELSE v_got4 END;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.recx('X0 item = product (Bags): category rule', 'on_completion/item_category:' || c_bags, v_g0);
  PERFORM pg_temp.recx('X1 item FG-X with its rule, product FG-XP: item rule', 'on_completion/item:' || c_x, v_g1);
  PERFORM pg_temp.recx('X2 item FG-Z in Bags, product FG-ZP without category: category rule', 'on_completion/item_category:' || c_bags, v_g2);
  PERFORM pg_temp.recx('X4 late pin of an order whose item differs from its product: item rule', 'on_completion/item:' || c_x, v_got4);
  -- X3 item and product rules with different options
  BEGIN
    v_v := pg_temp.version_x(jsonb_build_array(
      jsonb_build_object('level', 'company', 'option', 'on_period_costing'),
      jsonb_build_object('level', 'item', 'ref_id', c_x, 'option', 'on_completion'),
      jsonb_build_object('level', 'item', 'ref_id', c_xp, 'option', 'on_period_costing')));
    v_got := pg_temp.order_x('X3', c_x, c_xp, v_v);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.recx('X3 item and product rules with different options', '55000:MFG_FG_POLICY_RULE_AMBIGUOUS: item', v_got);
  -- X5 item and product rules with the same option
  BEGIN
    v_v := pg_temp.version_x(jsonb_build_array(
      jsonb_build_object('level', 'company', 'option', 'on_period_costing'),
      jsonb_build_object('level', 'item', 'ref_id', c_xp, 'option', 'on_completion'),
      jsonb_build_object('level', 'item', 'ref_id', c_x, 'option', 'on_completion')));
    v_got := pg_temp.order_x('X5', c_x, c_xp, v_v);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.recx('X5 item and product rules with the same option: the item identity''s rule', 'on_completion/item:' || c_x, v_got);
END
$x$;

-- Report and verdict.
SELECT 'CX_RED ' || label || ': want ' || want || ' got ' || got AS red FROM cx WHERE got IS DISTINCT FROM want ORDER BY n;
SELECT 'CX ' || label || ': ' || got AS outcome FROM cx WHERE got = want ORDER BY n;
DO $verdict$
BEGIN
  IF (SELECT count(*) FROM cx) <> 6 THEN
    RAISE EXCEPTION 'MC215_CODEX1_INCOMPLETE (% cases recorded)', (SELECT count(*) FROM cx);
  END IF;
  IF EXISTS (SELECT 1 FROM cx WHERE got IS DISTINCT FROM want) THEN
    RAISE EXCEPTION 'MC215_CODEX1_FAILED (% of % cases)', (SELECT count(*) FROM cx WHERE got IS DISTINCT FROM want), (SELECT count(*) FROM cx);
  END IF;
END
$verdict$;
SELECT 'MC215 CODEX1: ALL PASS (' || (SELECT count(*) FROM cx) || ' cases)';
ROLLBACK;
