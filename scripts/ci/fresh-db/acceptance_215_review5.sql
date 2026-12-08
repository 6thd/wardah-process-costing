-- Acceptance for Migration 215, owner review 5 (2026-12-08, on head 397befc). Every case runs in a subtransaction that
-- is rolled back, and records its outcome; the run fails, listing each case as "R5_RED <case>: want ... got ...",
-- when any outcome differs. On the 397befc body the cases marked RED below fail (CI step "RED on 397befc"); on the
-- current body all pass.
--   P1-1  rules added to a 205 draft are part of its revision and approval fingerprint
--         D1 approver reads revision r, author attaches rules, approval of r refused      (RED on 397befc: approved)
--         D2 approval of the revision after the rules: rules copied to the version
--         D3 rules, then a 205 edit: the fingerprint of the approved version holds the rules
--         D4 rules written beside the RPC (no new revision): approval refused             (RED on 397befc: approved)
--   P1-2  completion refused while an approved entry has no posted calculation of its (stage, costing period)
--         L0 control: November posted, WIP zero -> completion OK
--         L1 December labor 50 h = 500.00 on FORM (206 RPCs), no December calculation   (RED on 397befc: done, 500.00 lost)
--         L2 December production record, L3 December stage move, L4 December period count (RED on 397befc: done)
--         L5 a rejected December move does not block
--   P2    a cost policy version created after 215 needs its company rule; the exception is the versions recorded when
--         215 was applied
--         E1 draft without rules: approval refused                                       (RED on 397befc: approved)
--         E2 historical version (simulated pre-215 creation): no pin at the pin event, late pin with an explicit option
--         E3 a version without rules that is not historical: pin event and late pin refused (RED on 397befc)
--         E4 the historical set takes no row after 215                                   (RED on 397befc: no table)
--   S     upsert_stage_cost_core retired by a named refusal (RED on 397befc: 42P10 / other)
-- Concurrency of P1-2 in both orders: acceptance_215_sessions.sh K4 / K4r.
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_215_review5.sql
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
SELECT pg_temp.cutover();
-- the 206 input keys (the fixtures record inputs as approved rows; here they go through the 206 RPCs)
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES ('52150215-0000-0000-0000-0000000000c1', 'manufacturing.production_inputs.record'),
                                          ('52150215-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve')) r(role_id, key)
JOIN public.permissions p ON p.permission_key = r.key
ON CONFLICT DO NOTHING;

CREATE TEMP TABLE r5 (n serial PRIMARY KEY, label text, want text, got text);
-- Outcome of p_call as p_user: 'OK' or SQLSTATE:message (never raises).
CREATE FUNCTION pg_temp.out(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_got text := 'OK'; v_uid text;
BEGIN
  SELECT COALESCE((SELECT id::text FROM mc_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::text';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  RETURN v_got;
END
$fn$;
CREATE FUNCTION pg_temp.rec5(p_label text, p_want text, p_got text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO r5 (label, want, got) VALUES (p_label, p_want, p_got) $fn$;
CREATE FUNCTION pg_temp.complete_out(p_mo text, p_key text) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out('poster', format('public.rpc_complete_manufacturing_order_215(%L, %L, %L)',
    current_setting('mc.org'), pg_temp.id(p_mo), p_key)) $fn$;
-- A labor input through the 206 RPCs: recorded and submitted by counter, approved by checker (213 writes its period).
CREATE FUNCTION pg_temp.labor_rpc(p_mo text, p_op integer, p_hours numeric) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.sc('counter', 'labor record', format(
    'public.rpc_record_production_input_206(%L, %L, %s, ''labor_hours'', ''run'', %s, NULL, %L, %L, NULL, gen_random_uuid())',
    current_setting('mc.org'), pg_temp.id(p_mo), p_op, p_hours, now() - interval '20 minutes', now() - interval '10 minutes'));
  PERFORM pg_temp.sc('counter', 'labor submit', format('public.rpc_transition_production_entry_206(%L, ''input'', %L, ''submit'', NULL)',
    current_setting('mc.org'), v->>'id'));
  PERFORM pg_temp.sc('checker', 'labor approve', format('public.rpc_transition_production_entry_206(%L, ''input'', %L, ''approve'', NULL)',
    current_setting('mc.org'), v->>'id'));
  RETURN (v->>'id')::uuid;
END
$fn$;

-- ---------------------------------------------------------------------
-- P1-2. Order L (company rule: on_period_costing). November = P(1): ROLL starts 100 and completes 100 (materials 1,000.00,
-- labor 10 h = 100.00); FORM receives 100 and completes 100 (materials 200.00, labor 5 h = 50.00). Both posted: WIP zero,
-- 100 units received at 1,350.00. December = P(0) is the current month: no calculation.
-- ---------------------------------------------------------------------
DO $l$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.mo('L');
  PERFORM pg_temp.wip('L', 1, 1);
  PERFORM pg_temp.wip('L', 2, 1);
  PERFORM pg_temp.move('L', 'start', NULL, 1, 1, 100);
  v_r := pg_temp.rec('L', 1, 1, 100, 0);
  PERFORM pg_temp.mat('L', 1, 1, 1000, v_r, 100);
  PERFORM pg_temp.inp('L', 1, 1, 'labor_hours', 10);
  PERFORM pg_temp.count('L', 1, 1, 0, 0, 0);
  PERFORM pg_temp.costed('L.r', 'L', 1, 1);
  PERFORM pg_temp.move('L', 'transfer', 1, 2, 1, 100);
  v_r := pg_temp.rec('L', 2, 1, 100, 0);
  PERFORM pg_temp.mat('L', 2, 1, 200, v_r, 100);
  PERFORM pg_temp.inp('L', 2, 1, 'labor_hours', 5);
  PERFORM pg_temp.count('L', 2, 1, 0, 0, 0);
  PERFORM pg_temp.costed('L.f', 'L', 2, 1);
  PERFORM pg_temp.post('L rolling November', pg_temp.id('L.r'), 'l-r');
  PERFORM pg_temp.post('L forming November', pg_temp.id('L.f'), 'l-f');
  PERFORM pg_temp.eq('L November WIP zero', (SELECT sum(subledger_cents) FROM wardah_internal.mfg_stage_recon_215(
    current_setting('mc.org')::uuid, pg_temp.id('L'))), 0::numeric);
  PERFORM pg_temp.eq('L received 100 at 1,350.00', (SELECT concat_ws('/', trim_scale(sum(units)), sum(amount_cents))
    FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = pg_temp.id('L')), '100/135000');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'L reconciliation zero');
END
$l$;

DO $p12$
DECLARE
  v_got text;
  v_lab numeric;
BEGIN
  -- L0 control
  BEGIN
    v_got := pg_temp.complete_out('L', 'l-done-0');
    v_got := v_got || ':' || (SELECT status FROM public.manufacturing_orders WHERE id = pg_temp.id('L'));
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L0 November posted, WIP zero: completion', 'OK:done', v_got);
  -- L1 the owner's case: December labor 50 h x 10.00 = 500.00 approved on FORM, no December calculation
  BEGIN
    v_lab := -pg_temp.bal('2510');
    PERFORM pg_temp.labor_rpc('L', 20, 50);
    v_got := pg_temp.complete_out('L', 'l-done-1');
    IF v_got = 'OK' THEN
      v_got := format('OK: order %s, applied labor posted %s -> %s (the 500.00 is on no entry)',
        (SELECT status FROM public.manufacturing_orders WHERE id = pg_temp.id('L')), v_lab, -pg_temp.bal('2510'));
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L1 December labor 500.00 approved, no December calculation', 'MFG_COMPLETE_UNCOSTED_ENTRY: production_input FORM ' || to_char(pg_temp.p(0), 'YYYY-MM'), v_got);
  -- L2 December production record (quantities), period written as 213 writes it
  BEGIN
    UPDATE wardah_internal.mfg_production_records_206 SET costing_period_start = pg_temp.p(0), costing_period_basis = 'execution'
    WHERE id = pg_temp.rec('L', 2, 0, 10, 0);
    v_got := pg_temp.complete_out('L', 'l-done-2');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L2 December production record approved', 'MFG_COMPLETE_UNCOSTED_ENTRY: production_record FORM', v_got);
  -- L3 December stage move (213 entry point, approved)
  BEGIN
    PERFORM pg_temp.wip('L', 1, 0);
    PERFORM pg_temp.move('L', 'start', NULL, 1, 0, 10);
    v_got := pg_temp.complete_out('L', 'l-done-3');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L3 December stage move approved', 'MFG_COMPLETE_UNCOSTED_ENTRY: stage_move ROLL', v_got);
  -- L4 December period count (approved)
  BEGIN
    PERFORM pg_temp.wip('L', 1, 0);
    PERFORM pg_temp.count('L', 1, 0, 0, 0, 0);
    v_got := pg_temp.complete_out('L', 'l-done-4');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L4 December period count approved', 'MFG_COMPLETE_UNCOSTED_ENTRY: period_count ROLL', v_got);
  -- L5 a rejected December move does not block
  BEGIN
    PERFORM pg_temp.wip('L', 1, 0);
    v_got := (pg_temp.sc('counter', 'L5 move', format(
      'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, 10, %L, %L, NULL, NULL, gen_random_uuid())',
      current_setting('mc.org'), pg_temp.id('L'), pg_temp.st(1), pg_temp.p(0), pg_temp.p(0), 'MC-L5-' || gen_random_uuid())))->>'id';
    PERFORM pg_temp.sc('checker', 'L5 reject', format('public.rpc_decide_stage_move_209(%L, %L, ''reject'', ''wrong order'')',
      current_setting('mc.org'), v_got));
    v_got := pg_temp.complete_out('L', 'l-done-5');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('L5 rejected December move does not block', 'OK', v_got);
END
$p12$;

-- ---------------------------------------------------------------------
-- P1-1 and P2. A second version draft of M (same content as the fixture's, effective today), by admin; approved by admin2.
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.draft5() RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE
  v_rule jsonb := jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10));
  v jsonb;
BEGIN
  v := pg_temp.sc('admin', 'second draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, %s, gen_random_uuid())',
    current_setting('mc.org'), jsonb_build_object(
      'effective_from', (wardah_internal.mfg_cost_policy_org_today_204(current_setting('mc.org')::uuid, true) + 1)::text,
      'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 12, 'pin_event', 'mo_created',
      'overhead_pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours',
        'rate', 10, 'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY'))),
      'work_center_rules', jsonb_build_array(
        jsonb_build_object('work_center_id', pg_temp.wc('WC-R'), 'labor_rate_per_hour', 12, 'pools', v_rule),
        jsonb_build_object('work_center_id', pg_temp.wc('WC-F'), 'labor_rate_per_hour', 12, 'pools', v_rule)),
      'budgets', jsonb_build_array(jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', pg_temp.acc('5101'),
        'setup_related', false, 'amount', 9000))),
    (SELECT max(version_no) FROM wardah_internal.mfg_cost_policy_versions WHERE org_id = current_setting('mc.org')::uuid)));
  RETURN (v->>'draft_id')::uuid;
END
$fn$;
CREATE FUNCTION pg_temp.rules5(p_draft uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out('admin', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)', current_setting('mc.org'), p_draft,
    jsonb_build_array(jsonb_build_object('level', 'company', 'option', 'on_completion')))) $fn$;
CREATE FUNCTION pg_temp.approve5(p_draft uuid, p_revision integer) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out('admin2', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)', current_setting('mc.org'), p_draft, p_revision)) $fn$;
-- An order pinned (204) to the version of p_draft on its effective day: the 204 pin row is written as the 204 pin event
-- writes it then; the 215 pin trigger fires on it unless p_fire215 is false (an order pinned before 215).
CREATE FUNCTION pg_temp.mo_pinned(p_k text, p_draft uuid, p_fire215 boolean) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_mo uuid;
BEGIN
  ALTER TABLE public.manufacturing_orders DISABLE TRIGGER pin_mo_cost_policy_204;
  v_mo := pg_temp.mo(p_k, p_wh => false);
  ALTER TABLE public.manufacturing_orders ENABLE TRIGGER pin_mo_cost_policy_204;
  IF NOT p_fire215 THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  INSERT INTO wardah_internal.mo_cost_policy_pins (mo_id, org_id, policy_version_id, pinned_on, pin_source)
  SELECT v_mo, v.org_id, v.id, v.effective_from, 'mo_created' FROM wardah_internal.mfg_cost_policy_versions v WHERE v.idempotency_key = p_draft;
  IF NOT p_fire215 THEN
    ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE ALWAYS TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
  END IF;
  RETURN v_mo;
END
$fn$;
-- The revision the approver reads (the 205 read RPC).
CREATE FUNCTION pg_temp.read_rev(p_draft uuid) RETURNS integer LANGUAGE plpgsql AS $fn$
DECLARE v jsonb := pg_temp.sc('admin2', 'approver reads the drafts', format('public.rpc_get_mfg_cost_policy_205(%L)', current_setting('mc.org')));
BEGIN
  RETURN (SELECT (d->>'revision')::integer FROM jsonb_array_elements(v->'drafts') d WHERE (d->>'id')::uuid = p_draft);
END
$fn$;
CREATE FUNCTION pg_temp.version_rules(p_draft uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT COALESCE(string_agg(r.level || ':' || r.option, ',' ORDER BY r.level), 'none')
  FROM wardah_internal.mfg_cost_policy_versions v JOIN wardah_internal.mfg_fg_receipt_rules_215 r ON r.policy_version_id = v.id
  WHERE v.idempotency_key = p_draft $fn$;

DO $p11$
DECLARE
  v_d uuid;
  v_r0 integer;
  v_got text;
BEGIN
  -- D1 approver reads, author attaches rules, approval of the old read
  BEGIN
    v_d := pg_temp.draft5();
    v_r0 := pg_temp.read_rev(v_d);
    PERFORM pg_temp.eq('D1 rules attached', pg_temp.rules5(v_d), 'OK');
    v_got := pg_temp.approve5(v_d, v_r0);
    IF v_got = 'OK' THEN v_got := 'OK: approved the read of revision ' || v_r0 || ' with rules ' || pg_temp.version_rules(v_d); END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('D1 approval of the revision read before the rules', 'COST_POLICY_DRAFT_REVISION_CONFLICT', v_got);
  -- D2 the approver reads again and approves: the rules are the version's
  BEGIN
    v_d := pg_temp.draft5();
    v_r0 := pg_temp.read_rev(v_d);
    PERFORM pg_temp.eq('D2 rules attached', pg_temp.rules5(v_d), 'OK');
    v_got := pg_temp.approve5(v_d, pg_temp.read_rev(v_d));
    v_got := v_got || ':' || pg_temp.version_rules(v_d)
             || ':rev+' || ((SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d) - v_r0);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('D2 approval of the revision after the rules', 'OK:company:on_completion:rev+1', v_got);
  -- D3 rules, then a 205 edit (revision + 1): the approved version's fingerprint holds the rules
  BEGIN
    v_d := pg_temp.draft5();
    PERFORM pg_temp.eq('D3 rules attached', pg_temp.rules5(v_d), 'OK');
    PERFORM pg_temp.sc('admin', 'D3 205 edit', format('public.rpc_update_mfg_cost_policy_draft_205(%L, %L, %L::jsonb, %s)',
      current_setting('mc.org'), v_d,
      (SELECT payload || jsonb_build_object('note', 'edited after the rules') FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d),
      (SELECT expected_latest_version_no FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d)));
    v_got := pg_temp.approve5(v_d, pg_temp.read_rev(v_d));
    IF v_got = 'OK' THEN
      v_got := 'OK:' || (SELECT (v.payload_hash = md5(jsonb_build_array(d.payload, d.expected_latest_version_no,
                                   (SELECT rules FROM wardah_internal.mfg_fg_receipt_draft_rules_215 WHERE draft_id = d.id))::text))::text
                          FROM wardah_internal.mfg_cost_policy_versions v JOIN wardah_internal.mfg_cost_policy_drafts_205 d ON d.id = v.idempotency_key
                          WHERE d.id = v_d);
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('D3 rules then a 205 edit: fingerprint of the approved version holds the rules', 'OK:true', v_got);
  -- D4 rules written beside the RPC (no new revision, no fingerprint): the approval of the same revision is refused
  BEGIN
    v_d := pg_temp.draft5();
    v_r0 := pg_temp.read_rev(v_d);
    INSERT INTO wardah_internal.mfg_fg_receipt_draft_rules_215 (draft_id, org_id, rules, created_by)
    VALUES (v_d, current_setting('mc.org')::uuid, '[{"level": "company", "option": "on_completion"}]', pg_temp.uid('admin'));
    v_got := pg_temp.approve5(v_d, v_r0);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('D4 rules beside the RPC (no new revision)', 'MFG_FG_POLICY_RULES_NOT_IN_APPROVED_REVISION', v_got);

  -- E1 P2: a new version without rules
  BEGIN
    v_d := pg_temp.draft5();
    v_got := pg_temp.approve5(v_d, pg_temp.read_rev(v_d));
    IF v_got = 'OK' THEN v_got := 'OK: version ' || (SELECT version_no FROM wardah_internal.mfg_cost_policy_versions WHERE idempotency_key = v_d)
                                  || ' approved with rules ' || pg_temp.version_rules(v_d); END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('E1 new version without rules', 'MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED', v_got);
  -- E2 the historical exception: a version created without rules before 215 (simulated: the version trigger off for its
  -- approval, then recorded in the historical set as the migration records every existing version). An order pinned to
  -- it takes no pin at the pin event, and the late pin with an explicit option.
  BEGIN
    v_d := pg_temp.draft5();
    ALTER TABLE wardah_internal.mfg_cost_policy_versions DISABLE TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
    PERFORM pg_temp.eq('E2 pre-215 approval', pg_temp.approve5(v_d, pg_temp.read_rev(v_d)), 'OK');
    ALTER TABLE wardah_internal.mfg_cost_policy_versions ENABLE ALWAYS TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
    IF to_regclass('wardah_internal.mfg_fg_historical_versions_215') IS NOT NULL THEN
      ALTER TABLE wardah_internal.mfg_fg_historical_versions_215 DISABLE TRIGGER mfg_fg_historical_versions_215_no_insert;
      INSERT INTO wardah_internal.mfg_fg_historical_versions_215 (policy_version_id, org_id)
      SELECT id, org_id FROM wardah_internal.mfg_cost_policy_versions WHERE idempotency_key = v_d;
      ALTER TABLE wardah_internal.mfg_fg_historical_versions_215 ENABLE ALWAYS TRIGGER mfg_fg_historical_versions_215_no_insert;
    END IF;
    PERFORM pg_temp.mo_pinned('H', v_d, true);
    v_got := 'pins=' || (SELECT count(*) FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = pg_temp.id('H'))
             || ':' || pg_temp.out('admin2', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, ''on_completion'', ''pinned before 215'')',
                                                   current_setting('mc.org'), pg_temp.id('H')))
             || ':' || (SELECT option || '/' || pin_source FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = pg_temp.id('H'));
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('E2 historical version: no pin at the event, late pin with an explicit option', 'pins=0:OK:on_completion/late_pin', v_got);
  -- E3 the same version, not historical (a version written without rules after 215 by any path): the pin event refuses
  -- the order, and so does the late pin of an order whose cost pin came first.
  BEGIN
    v_d := pg_temp.draft5();
    ALTER TABLE wardah_internal.mfg_cost_policy_versions DISABLE TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
    PERFORM pg_temp.eq('E3 approval without the 215 trigger', pg_temp.approve5(v_d, pg_temp.read_rev(v_d)), 'OK');
    ALTER TABLE wardah_internal.mfg_cost_policy_versions ENABLE ALWAYS TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
    BEGIN
      PERFORM pg_temp.mo_pinned('H3', v_d, true);
      v_got := 'pin event OK: pins=' || (SELECT count(*) FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = pg_temp.id('H3'));
    EXCEPTION WHEN OTHERS THEN
      v_got := 'pin event ' || SQLERRM;
    END;
    PERFORM pg_temp.mo_pinned('H4', v_d, false);
    v_got := v_got || ' / late pin ' || pg_temp.out('admin2', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, ''on_completion'', ''no rules'')',
                                                   current_setting('mc.org'), pg_temp.id('H4')));
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec5('E3 version without rules, not historical', 'pin event MFG_FG_POLICY_VERSION_WITHOUT_RULES / late pin 55000:MFG_FG_POLICY_VERSION_WITHOUT_RULES', v_got);
  -- E4 the historical set is closed
  BEGIN
    INSERT INTO wardah_internal.mfg_fg_historical_versions_215 (policy_version_id, org_id)
    SELECT id, org_id FROM wardah_internal.mfg_cost_policy_versions WHERE org_id = current_setting('mc.org')::uuid LIMIT 1;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM pg_temp.rec5('E4 no version joins the historical set after 215', 'MFG_215_HISTORY_IMMUTABLE: mfg_fg_historical_versions_215', v_got);
END
$p11$;

-- ---------------------------------------------------------------------
-- S. upsert_stage_cost_core retired by a named refusal; its wrapper refuses too; history kept.
-- ---------------------------------------------------------------------
DO $s$
DECLARE
  v_got text;
  v_n bigint := (SELECT count(*) FROM public.stage_costs);
BEGIN
  v_got := pg_temp.out('admin', format('public.upsert_stage_cost(%L, %L, 1, %L, 10)', current_setting('mc.org'), pg_temp.id('L'), pg_temp.wc('WC-R')));
  PERFORM pg_temp.rec5('S1 the wrapper upsert_stage_cost (EXECUTE to authenticated), as an org admin', 'STAGE_COSTS_LEGACY_UPSERT_RETIRED_215', v_got);
  BEGIN
    PERFORM public.upsert_stage_cost_core(current_setting('mc.org')::uuid, pg_temp.id('L'), 1, NULL, 10);
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM pg_temp.rec5('S2 the core as the owner', '0A000:STAGE_COSTS_LEGACY_UPSERT_RETIRED_215', v_got);
  PERFORM pg_temp.rec5('S3 the core not executable by clients; the wrapper keeps its grant',
    'f/f/t',
    concat_ws('/', has_function_privilege('authenticated', 'public.upsert_stage_cost_core(uuid,uuid,integer,uuid,numeric,numeric,text,numeric,numeric,numeric,text,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric)', 'EXECUTE'),
                   has_function_privilege('anon', 'public.upsert_stage_cost_core(uuid,uuid,integer,uuid,numeric,numeric,text,numeric,numeric,numeric,text,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric)', 'EXECUTE'),
                   has_function_privilege('authenticated', 'public.upsert_stage_cost(uuid,uuid,integer,uuid,numeric,numeric,text,numeric,numeric,numeric,text,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric)', 'EXECUTE')));
  PERFORM pg_temp.rec5('S4 stage_costs rows unchanged by the refusals', v_n::text, (SELECT count(*) FROM public.stage_costs)::text);
END
$s$;

-- Report and verdict.
SELECT 'R5_RED ' || label || ': want ' || want || ' got ' || got AS red FROM r5 WHERE position(want IN got) = 0 ORDER BY n;
SELECT 'R5 ' || label || ': ' || got AS outcome FROM r5 WHERE position(want IN got) > 0 ORDER BY n;
DO $verdict$
BEGIN
  IF EXISTS (SELECT 1 FROM r5 WHERE position(want IN got) = 0) THEN
    RAISE EXCEPTION 'MC215_REVIEW5_FAILED (% of % cases)', (SELECT count(*) FROM r5 WHERE position(want IN got) = 0), (SELECT count(*) FROM r5);
  END IF;
END
$verdict$;
SELECT 'MC215 REVIEW5: ALL PASS (' || (SELECT count(*) FROM r5) || ' cases, ' || count(*) || ' checks)' FROM mc_checks;
ROLLBACK;
