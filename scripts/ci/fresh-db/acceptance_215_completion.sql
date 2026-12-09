-- Acceptance for Migration 215 (manufacturing accounting completion, #230; design
-- docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md finally approved at 58f8a33) on a Fresh DB through 215.
--
-- The owner's mandatory example (§9, W1–W7): two stages ROLL -> FORM; inputs 13,500.00 (materials 10,000.00, labor
-- 2,000.00, overhead 1,500.00) = FG 11,800.00 + WIP 1,400.00 + abnormal 300.00; the transferred 7,500.00 is never
-- counted twice (the cumulative 21,000.00 is refused); a retry writes no further SLE row or entry. Every amount below is
-- the reference calculator's (docs/db/manufacturing-completion-215/reference_215.py, sections W, N, R) to the halala.
-- Sections:
--    0. catalog, ACL, template exclusion, triggers ENABLE ALWAYS
--    1. W1–W4: posting order, the 13,500.00 identity, stage_costs incremental; A5 before the cutover
--    2. W5 / N2: idempotency bound to operation, target and actor
--    3. A1–A7: authority (explicit grant, R4, expired role, other organization, anon, service_role, changed inputs)
--    4. W6, W7: completion with WIP remaining, then December and the completion; replay; ALREADY_DONE
--    5. N4: the done paths and the guards; stage_costs and posted calculations closed
--    6. C: on_completion (one receipt at the completion, its sum of both months); U1 GREEN
--    7. R1, R2: completion by units and by value; zero-value output
--    8. M1–M3: mappings, one WIP control; MATERIAL_NOT_IN_GL; foreign pending
--    9. D1–D4: dates of the non-inventory entry (period end, first open date, undefined period); the receipt dated today
--   10. FG warehouse and the FG receipt policy (rules on the draft, pin at the 204 event, late pin)
--   11. readiness and the per-order read
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_215_completion.sql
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

-- ---------------------------------------------------------------------
-- 0. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_fn regprocedure;
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure);
BEGIN
  FOR v_fn IN SELECT p.oid::regprocedure FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname ~ '^rpc_.*_215$' LOOP
    PERFORM pg_temp.ok(has_function_privilege('authenticated', v_fn, 'EXECUTE')
                       AND NOT has_function_privilege('anon', v_fn, 'EXECUTE')
                       AND NOT has_function_privilege('service_role', v_fn, 'EXECUTE')
                       AND (SELECT prosecdef FROM pg_proc WHERE oid = v_fn), 'ACL ' || v_fn::text);
  END LOOP;
  PERFORM pg_temp.eq('nine public RPCs (review 6: the rules read)', (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                                            WHERE n.nspname = 'public' AND p.proname ~ '^rpc_.*_215$'), 9::bigint);
  PERFORM pg_temp.eq('internal functions closed', (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'wardah_internal' AND p.proname ~ '_215$'
      AND (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE')
           OR has_function_privilege('service_role', p.oid, 'EXECUTE'))), 0::bigint);
  PERFORM pg_temp.ok(position('''manufacturing.costing.post''' IN v_src) > 0, 'costing.post excluded from template wildcard expansion');
  PERFORM pg_temp.eq('triggers ENABLE ALWAYS', (SELECT count(*) FROM pg_trigger WHERE tgname ~ '_215' AND NOT tgisinternal AND tgenabled <> 'A'), 0::bigint);
  PERFORM pg_temp.ok(NOT has_table_privilege('authenticated', 'public.stage_costs', 'INSERT')
                     AND NOT has_table_privilege('authenticated', 'public.stage_costs', 'UPDATE')
                     AND NOT has_table_privilege('service_role', 'public.stage_costs', 'DELETE')
                     AND has_table_privilege('authenticated', 'public.stage_costs', 'SELECT'), 'stage_costs: SELECT only for clients');
  PERFORM pg_temp.ok(NOT has_table_privilege('authenticated', 'wardah_internal.mfg_fg_receipts_215', 'SELECT')
                     AND NOT has_table_privilege('service_role', 'wardah_internal.mfg_stage_cost_postings_215', 'INSERT'), '215 tables closed');
  PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wardah_mfg_completion_215' AND NOT rolcanlogin), 'settlement role NOLOGIN');
  PERFORM pg_temp.eq('settlement function owner', (SELECT pg_get_userbyid(proowner) FROM pg_proc
    WHERE oid = 'wardah_internal.mfg_settle_closed_effect_215(uuid,text)'::regprocedure), 'wardah_mfg_completion_215'::name);
END
$catalog$;

-- ---------------------------------------------------------------------
-- 1. W1–W4. October = P(2): ROLL starts 620, completes 500, spoils 20 (abnormal: the scrap rule is 0%), keeps 100 in WIP
--    (materials 100%, conversion 80%); materials 6,200.00, labor 170 h x 10.00, machine 130 h x 10.00. FORM receives 500,
--    completes 500; materials 3,800.00, labor 30 h, machine 20 h. The materials reach WIP before the cutover (in its
--    opening), so A5 refuses a posting before the cutover with the calculations already approved.
-- ---------------------------------------------------------------------
DO $w$
DECLARE
  v jsonb;
  v_s text;
  v_r uuid;
BEGIN
  PERFORM pg_temp.mo('W');
  PERFORM pg_temp.wip('W', 1, 2);
  PERFORM pg_temp.wip('W', 2, 2);
  PERFORM pg_temp.move('W', 'start', NULL, 1, 2, 620);
  v_r := pg_temp.keep('W.rec1', pg_temp.rec('W', 1, 2, 500, 20));
  PERFORM pg_temp.mat('W', 1, 2, 6200, v_r, 520);
  PERFORM pg_temp.inp('W', 1, 2, 'labor_hours', 170);
  PERFORM pg_temp.inp('W', 1, 2, 'machine_hours', 130);
  PERFORM pg_temp.count('W', 1, 2, 100, 100, 80);
  PERFORM pg_temp.costed('W.r', 'W', 1, 2);
  PERFORM pg_temp.move('W', 'transfer', 1, 2, 2, 500);
  v_r := pg_temp.keep('W.rec2', pg_temp.rec('W', 2, 2, 500, 0));
  PERFORM pg_temp.mat('W', 2, 2, 3800, v_r, 500);
  PERFORM pg_temp.inp('W', 2, 2, 'labor_hours', 30);
  PERFORM pg_temp.inp('W', 2, 2, 'machine_hours', 20);
  PERFORM pg_temp.count('W', 2, 2, 0, 0, 0);
  PERFORM pg_temp.costed('W.f', 'W', 2, 2);
  -- the engine's figures (cents) against the calculator
  PERFORM pg_temp.eq('W1 roll to/abnormal/ewip', (SELECT concat_ws('/', outputs->>'to', outputs->>'abnormal', outputs->>'ewip')
    FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = pg_temp.id('W.r')), '750000/30000/140000');
  PERFORM pg_temp.eq('W1 form to/abnormal/ewip', (SELECT concat_ws('/', outputs->>'to', outputs->>'abnormal', outputs->>'ewip')
    FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = pg_temp.id('W.f')), '1180000/0/0');
  -- A5: no posting before the 214 cutover (the organization is in mode none), no trace.
  v_s := pg_temp.state();
  PERFORM pg_temp.post('A5 before the cutover', pg_temp.id('W.r'), 'w-a5', 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER');
  PERFORM pg_temp.eq('A5 no trace', pg_temp.state(), v_s);
  PERFORM pg_temp.eq('A5 no key reserved', (SELECT count(*) FROM wardah_internal.mfg_idempotency_keys_215), 0::bigint);
END
$w$;
SELECT pg_temp.cutover();
SELECT pg_temp.ok(pg_temp.recon_zero(), 'cutover: reconciliation zero, WIP opening 10,000.00');
SELECT pg_temp.eq('cutover WIP opening', pg_temp.bal('1340'), 10000.00);

DO $w14$
DECLARE
  v jsonb;
  v_s text;
  v_e0 bigint;
  v_l0 bigint;
BEGIN
  -- W2: FORM before ROLL: refused, no entry, no SLE.
  v_s := pg_temp.state();
  PERFORM pg_temp.post('W2 forming before rolling', pg_temp.id('W.f'), 'w-f', 'MFG_POSTING_SOURCE_NOT_POSTED');
  PERFORM pg_temp.eq('W2 no trace', pg_temp.state(), v_s);
  -- ROLL: one entry dated the end of October: Dr WIP 3,000.00 / Cr applied labor 1,700.00, applied overhead 1,300.00;
  -- Dr abnormal 300.00 / Cr WIP 300.00. No SLE.
  v_l0 := pg_temp.sles();
  v := pg_temp.post('W1 rolling', pg_temp.id('W.r'), 'w-r');
  PERFORM pg_temp.keep('W.r.entry', (v->>'entry_id')::uuid);
  PERFORM pg_temp.eq('W1 rolling entry date = period end', (v->>'entry_date')::date, pg_temp.pend(2));
  PERFORM pg_temp.eq('W1 rolling lines', concat_ws('/', pg_temp.line((v->>'entry_id')::uuid, '1340'), pg_temp.line((v->>'entry_id')::uuid, '2510'),
    pg_temp.line((v->>'entry_id')::uuid, '2520'), pg_temp.line((v->>'entry_id')::uuid, '5910')), '2700.00/-1700.00/-1300.00/300.00');
  PERFORM pg_temp.eq('W1 rolling no SLE', pg_temp.sles(), v_l0);
  PERFORM pg_temp.eq('W1 rolling registered', (SELECT source FROM wardah_internal.inventory_gl_system_entries_214 WHERE entry_id = (v->>'entry_id')::uuid),
                     'mfg_stage_posting');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'N1 reconciliation zero after rolling');
  PERFORM pg_temp.eq('N1 stages after rolling', (SELECT string_agg(concat_ws(':', seq, subledger_cents, engine_cents), ' ' ORDER BY seq)
    FROM wardah_internal.mfg_stage_recon_215(current_setting('mc.org')::uuid, pg_temp.id('W'))), '10:890000:890000 20:380000:380000');
  -- FORM: Dr WIP 500.00 / Cr applied; the receipt: SLE 500 units 11,800.00 today on the FG warehouse, Dr 1330 / Cr 1340.
  v_e0 := pg_temp.entries();
  v := pg_temp.post('W1 forming', pg_temp.id('W.f'), 'w-f');
  PERFORM pg_temp.keep('W.f.entry', (v->>'entry_id')::uuid);
  PERFORM pg_temp.keep('W.f.receipt', (v->>'receipt_id')::uuid);
  PERFORM pg_temp.eq('W1 forming: two entries', pg_temp.entries() - v_e0, 2::bigint);
  PERFORM pg_temp.eq('W1 receipt units/amount', concat_ws('/', v->'receipt'->>'units', v->'receipt'->>'amount'), '500/11800.00');
  PERFORM pg_temp.eq('W1 receipt dated today', (v->'receipt'->>'posted_on')::date, current_setting('mc.today')::date);
  PERFORM pg_temp.eq('W1 receipt lines', concat_ws('/', pg_temp.line((v->'receipt'->>'journal_id')::uuid, '1330'),
    pg_temp.line((v->'receipt'->>'journal_id')::uuid, '1340')), '11800.00/-11800.00');
  PERFORM pg_temp.eq('R3 approved units = received units', (SELECT units FROM wardah_internal.mfg_fg_receipts_215 WHERE id = pg_temp.id('W.f.receipt')), 500::numeric);
  -- W3: the identity.
  PERFORM pg_temp.eq('W3 WIP in the ledger 1,400.00', pg_temp.bal('1340'), 1400.00);
  PERFORM pg_temp.eq('W3 FG GL = bin = SLE = 11,800.00', concat_ws('/', pg_temp.bal('1330'), pg_temp.fgbin(),
    (SELECT sum(stock_value_difference) FROM public.stock_ledger_entries WHERE voucher_type = 'Manufacturing FG Receipt 215')), '11800.00/11800.0000/11800.0000');
  PERFORM pg_temp.eq('W3 inputs 13,500.00 = 11,800.00 + 1,400.00 + 300.00',
    10000.00 + (-pg_temp.bal('2510')) + (-pg_temp.bal('2520')), pg_temp.bal('1330') + pg_temp.bal('1340') + pg_temp.bal('5910'));
  PERFORM pg_temp.eq('W3 no 7,500.00 line', (SELECT count(*) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
    WHERE g.org_id = current_setting('mc.org')::uuid AND (l.debit = 7500 OR l.credit = 7500)), 0::bigint);
  PERFORM pg_temp.eq('W3 no rounding line', pg_temp.bal('5990'), 0::numeric);
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'N1 reconciliation zero after forming');
  PERFORM pg_temp.eq('N1 stages after forming', (SELECT string_agg(concat_ws(':', seq, subledger_cents, engine_cents), ' ' ORDER BY seq)
    FROM wardah_internal.mfg_stage_recon_215(current_setting('mc.org')::uuid, pg_temp.id('W'))), '10:140000:140000 20:0:0');
  PERFORM pg_temp.eq('N3 nothing pending', (SELECT count(*) FROM wardah_internal.inventory_gl_pending_214), 0::bigint);
  -- W4: stage_costs incremental.
  PERFORM pg_temp.eq('W4 sum incremental 13,500.00', (SELECT sum(incremental_cost) FROM public.stage_costs WHERE manufacturing_order_id = pg_temp.id('W')), 13500.00);
  PERFORM pg_temp.eq('W4 transferred in 0.00, 7,500.00', (SELECT string_agg(round(transferred_in, 2)::text, ',' ORDER BY stage_number)
    FROM public.stage_costs WHERE manufacturing_order_id = pg_temp.id('W')), '0.00,7500.00');
  PERFORM pg_temp.eq('W4 RED: cumulative 21,000.00 = inputs + 7,500.00', (SELECT sum(total_cost) FROM public.stage_costs
    WHERE manufacturing_order_id = pg_temp.id('W')), 21000.00);
  PERFORM pg_temp.eq('W4 rows written by 215 only', (SELECT count(*) FROM public.stage_costs WHERE manufacturing_order_id = pg_temp.id('W') AND calc_id IS NOT NULL), 2::bigint);
  PERFORM pg_temp.eq('W calculations posted', (SELECT string_agg(state, ',') FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id IN (pg_temp.id('W.r'), pg_temp.id('W.f'))), 'posted,posted');
END
$w14$;

-- ---------------------------------------------------------------------
-- 2. W5 / N2: the key.
-- ---------------------------------------------------------------------
DO $w5$
DECLARE
  v jsonb;
  v_s text := pg_temp.state();
BEGIN
  v := pg_temp.post('W5 same key replays', pg_temp.id('W.f'), 'w-f');
  PERFORM pg_temp.ok((v->>'replayed')::boolean AND v->>'receipt_id' = pg_temp.id('W.f.receipt')::text, 'W5 the first result');
  PERFORM pg_temp.eq('W5 replay writes nothing', pg_temp.state(), v_s);
  PERFORM pg_temp.post('W5 same key, 501 units', pg_temp.id('W.f'), 'w-f', 'MFG_POSTING_IDEMPOTENCY_CONFLICT', 'poster', 501);
  PERFORM pg_temp.post('W5 new key', pg_temp.id('W.f'), 'w-f2', 'STAGE_COST_ALREADY_POSTED');
  PERFORM pg_temp.post('N2 key of another calculation', pg_temp.id('W.r'), 'w-f', 'MFG_IDEMPOTENCY_KEY_REUSED');
  PERFORM pg_temp.complete('N2 key of another operation', 'W', 'w-f', 'MFG_IDEMPOTENCY_KEY_REUSED');
  PERFORM pg_temp.post('N2 another authorized user', pg_temp.id('W.f'), 'w-f', 'MFG_IDEMPOTENCY_KEY_REUSED', 'calcpost');
  PERFORM pg_temp.post('N2 member without the key', pg_temp.id('W.f'), 'w-f', 'MFG_COSTING_POST_DENIED', 'member');
  PERFORM pg_temp.post('N2 empty key', pg_temp.id('W.f'), '  ', 'MFG_IDEMPOTENCY_KEY_REQUIRED');
  PERFORM pg_temp.eq('N2 refusals write nothing', pg_temp.state(), v_s);
  PERFORM pg_temp.eq('N2 keys bound to operation, target, actor', (SELECT concat_ws('/', operation, target_id = pg_temp.id('W.f'), actor = pg_temp.uid('poster'))
    FROM wardah_internal.mfg_idempotency_keys_215 WHERE idempotency_key = 'w-f'), 'post_calc/t/t');
END
$w5$;

-- ---------------------------------------------------------------------
-- 3. A1–A7 and the identities (on order A: one stage-pair month, P(2)).
-- ---------------------------------------------------------------------
DO $a$
DECLARE
  v jsonb;
  v_r uuid;
  v_s text;
BEGIN
  PERFORM pg_temp.mo('A');
  PERFORM pg_temp.wip('A', 1, 2);
  PERFORM pg_temp.move('A', 'start', NULL, 1, 2, 10);
  v_r := pg_temp.rec('A', 1, 2, 10, 0);
  PERFORM pg_temp.mat('A', 1, 2, 100, v_r, 10);
  PERFORM pg_temp.inp('A', 1, 2, 'labor_hours', 1);
  PERFORM pg_temp.count('A', 1, 2, 0, 0, 0);
  v := pg_temp.calc('A.r calculate (by the R4 user)', 'A', 1, 2, 'OK', 'calcpost');
  PERFORM pg_temp.approve('A.r approve', (v->>'id')::uuid);
  PERFORM pg_temp.keep('A.r', (v->>'id')::uuid);
  v_s := pg_temp.state();
  PERFORM pg_temp.post('A1 member without the key', pg_temp.id('A.r'), 'a-1', 'MFG_COSTING_POST_DENIED', 'member');
  PERFORM pg_temp.post('A2 org admin without an explicit grant', pg_temp.id('A.r'), 'a-2', 'MFG_COSTING_POST_DENIED', 'admin');
  PERFORM pg_temp.post('A3 the drafter (R4)', pg_temp.id('A.r'), 'a-3', 'MFG_COSTING_POST_SELF_DENIED', 'calcpost');
  PERFORM pg_temp.post('A expired role', pg_temp.id('A.r'), 'a-4', 'MFG_COSTING_POST_DENIED', 'expired');
  PERFORM pg_temp.post('A other organization', pg_temp.id('A.r'), 'a-5', 'NOT_ORG_MEMBER', 'b_admin');
  PERFORM pg_temp.post('A anon', pg_temp.id('A.r'), 'a-6', 'permission denied for function', 'anon');
  PERFORM pg_temp.post('A service_role', pg_temp.id('A.r'), 'a-7', 'permission denied for function', 'service_role');
  -- A4 a withdrawn grant: the poster's role loses the key in a probe (rolled back).
  BEGIN
    DELETE FROM public.role_permissions WHERE role_id = '52150215-0000-0000-0000-0000000000c5'
      AND permission_id = (SELECT id FROM public.permissions WHERE permission_key = 'manufacturing.costing.post');
    PERFORM pg_temp.post('A4 withdrawn grant', pg_temp.id('A.r'), 'a-8', 'MFG_COSTING_POST_DENIED');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  -- A6 a calculation that is not approved; A7 inputs changed after the approval (the 209 gates, live).
  PERFORM pg_temp.inp('A', 1, 2, 'labor_hours', 1);
  PERFORM pg_temp.post('A7 inputs changed after the approval', pg_temp.id('A.r'), 'a-9', 'STAGE_COST_');
  v := pg_temp.calc('A.r2 calculate', 'A', 1, 2);
  PERFORM pg_temp.post('A6 not approved', (v->>'id')::uuid, 'a-10', 'STAGE_COST_NOT_APPROVED');
  PERFORM pg_temp.eq('A refusals write nothing', (SELECT count(*) FROM wardah_internal.mfg_idempotency_keys_215 WHERE idempotency_key LIKE 'a-%'), 0::bigint);
  PERFORM pg_temp.approve('A.r2 approve', (v->>'id')::uuid);
  PERFORM pg_temp.keep('A.r2', (v->>'id')::uuid);
  PERFORM pg_temp.post('A posted by the explicit holder', (v->>'id')::uuid, 'a-ok');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'A reconciliation zero');
END
$a$;

-- ---------------------------------------------------------------------
-- 4. W6 then W7 (November = P(1)): ROLL completes the 100 units of WIP (conversion 20%: labor 5 h, machine 5 h = 100.00 ->
--    1,500.00); FORM receives 100, materials 760.00, labor 6 h, machine 4 h -> 2,360.00. Then the completion.
-- ---------------------------------------------------------------------
DO $w6$
DECLARE
  v_s text := pg_temp.state();
BEGIN
  PERFORM pg_temp.complete('W6 completion with 100 units in ROLL', 'W', 'w-done', 'MFG_COMPLETE_WIP_REMAINS');
  PERFORM pg_temp.eq('W6 order stays in progress', (SELECT status FROM public.manufacturing_orders WHERE id = pg_temp.id('W')), 'in_progress');
  PERFORM pg_temp.eq('W6 no trace', pg_temp.state(), v_s);
  PERFORM pg_temp.complete('completion without the key', 'W', 'w-done', 'MFG_ORDER_COMPLETE_DENIED', 'member');
END
$w6$;
DO $w7$
DECLARE
  v jsonb;
  v_r uuid;
  v_s text;
BEGIN
  PERFORM pg_temp.wip('W', 1, 1);
  PERFORM pg_temp.wip('W', 2, 1);
  -- the 100 units finished in November need no further material (207 expects it on the record: issued at 0.00)
  v_r := pg_temp.rec('W', 1, 1, 100, 0);
  PERFORM pg_temp.mat('W', 1, 1, 0, v_r, 100);
  PERFORM pg_temp.inp('W', 1, 1, 'labor_hours', 5);
  PERFORM pg_temp.inp('W', 1, 1, 'machine_hours', 5);
  PERFORM pg_temp.count('W', 1, 1, 0, 0, 0);
  PERFORM pg_temp.costed('W.r11', 'W', 1, 1);
  PERFORM pg_temp.move('W', 'transfer', 1, 2, 1, 100);
  v_r := pg_temp.rec('W', 2, 1, 100, 0);
  PERFORM pg_temp.mat('W', 2, 1, 760, v_r, 100);
  PERFORM pg_temp.inp('W', 2, 1, 'labor_hours', 6);
  PERFORM pg_temp.inp('W', 2, 1, 'machine_hours', 4);
  PERFORM pg_temp.count('W', 2, 1, 0, 0, 0);
  PERFORM pg_temp.costed('W.f11', 'W', 2, 1);
  v := pg_temp.post('W7 rolling November', pg_temp.id('W.r11'), 'w-r11');
  PERFORM pg_temp.eq('W7 rolling November output', v->>'output', '1500.00');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'N1 reconciliation zero after rolling November');
  v := pg_temp.post('W7 forming November', pg_temp.id('W.f11'), 'w-f11');
  PERFORM pg_temp.eq('W7 forming November output', v->>'output', '2360.00');
  PERFORM pg_temp.eq('W7 WIP of W zero before completion (A holds 120.00 in ROLL)', (SELECT sum(subledger_cents)
    FROM wardah_internal.mfg_stage_recon_215(current_setting('mc.org')::uuid, pg_temp.id('W'))), 0::numeric);
  PERFORM pg_temp.eq('W7 WIP in the ledger = A only', pg_temp.bal('1340'), 120.00);
  v_s := pg_temp.state();
  v := pg_temp.complete('W7 completion', 'W', 'w-done');
  PERFORM pg_temp.eq('W7 done 600 units 14,160.00', (SELECT concat_ws('/', status, trim_scale(completed_quantity), round(total_cost, 2))
    FROM public.manufacturing_orders WHERE id = pg_temp.id('W')), 'done/600/14160.00');
  PERFORM pg_temp.eq('W7 inputs 14,460.00 = FG 14,160.00 + abnormal 300.00 (A: 120.00 in WIP)',
                     10000.00 + 760.00 + 100.00 + (-pg_temp.bal('2510')) + (-pg_temp.bal('2520')),
                     pg_temp.bal('1330') + pg_temp.bal('5910') + pg_temp.bal('1340'));
  PERFORM pg_temp.eq('W7 FG 14,160.00', concat_ws('/', pg_temp.bal('1330'), pg_temp.fgbin(), pg_temp.fgqty()), '14160.00/14160.0000/600.000000');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'W7 reconciliation zero after completion');
  v_s := pg_temp.state();
  PERFORM pg_temp.complete('W7 replay', 'W', 'w-done');
  PERFORM pg_temp.eq('W7 replay writes nothing', pg_temp.state(), v_s);
  PERFORM pg_temp.complete('W7 another key', 'W', 'w-done2', 'MFG_ORDER_ALREADY_DONE');
  PERFORM pg_temp.complete('N2 another order with the same key', 'A', 'w-done', 'MFG_IDEMPOTENCY_KEY_REUSED');
END
$w7$;

-- ---------------------------------------------------------------------
-- 5. N4: every path to done other than the completion is refused (owner included); a done row is frozen; cancel after
--    posting is refused; the deferred layer catches a disabled row guard; stage_costs and posted calculations are closed.
-- ---------------------------------------------------------------------
DO $n4$
DECLARE
  v_g uuid := pg_temp.mo('G');
  v_g2 uuid := pg_temp.mo('G2');
  v jsonb;
BEGIN
  PERFORM pg_temp.raises('N4 direct update to done', format('UPDATE public.manufacturing_orders SET status = ''done'' WHERE id = %L', v_g),
                         'MFG_DONE_REQUIRES_COMPLETION_215');
  PERFORM pg_temp.raises('N4 direct update to COMPLETED', format('UPDATE public.manufacturing_orders SET status = ''COMPLETED'' WHERE id = %L', v_g),
                         'MFG_DONE_REQUIRES_COMPLETION_215');
  PERFORM pg_temp.raises('N4 completion columns alone', format('UPDATE public.manufacturing_orders SET completed_quantity = 5 WHERE id = %L', v_g),
                         'MFG_DONE_REQUIRES_COMPLETION_215');
  PERFORM pg_temp.raises('N4 total cost alone', format('UPDATE public.manufacturing_orders SET total_cost = 5 WHERE id = %L', v_g),
                         'MFG_DONE_REQUIRES_COMPLETION_215');
  PERFORM pg_temp.raises('N4 insert done', format('INSERT INTO public.manufacturing_orders (org_id, order_number, item_id, quantity, status) VALUES (%L, ''MC215-XD'', %L, 1, ''done'')',
                         current_setting('mc.org'), '52150215-0000-0000-0000-0000000001a1'), 'MFG_DONE_REQUIRES_COMPLETION_215');
  -- rpc_transition_mo_status is closed to clients since 195 (G9); its owner path is refused all the same.
  PERFORM set_config('request.jwt.claim.sub', pg_temp.uid('admin')::text, true);
  PERFORM pg_temp.raises('N4 rpc_transition_mo_status to done (owner)', format('SELECT public.rpc_transition_mo_status(%L, ''done'', NULL, NULL)', v_g),
                         'MFG_DONE_REQUIRES_COMPLETION_215');
  PERFORM set_config('request.jwt.claim.sub', '', true);
  -- Work orders: the historical status trigger is not attached in the chain (and its function fails with 42702 if it
  -- were); whatever later trigger writes done is held by the row guard and the deferred check above and below.
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.work_orders'::regclass
                                 AND tgfoid = 'public.update_mo_status_from_work_orders()'::regprocedure), 'N4 no work-order status trigger attached');
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM pg_temp.eq('N4 G still in progress', (SELECT status FROM public.manufacturing_orders WHERE id = v_g), 'in_progress');
  -- W is done: frozen.
  PERFORM pg_temp.raises('N4 done back to in progress (status machine first)', format('UPDATE public.manufacturing_orders SET status = ''in_progress'' WHERE id = %L', pg_temp.id('W')),
                         'MO_TERMINAL_STATE');
  SET CONSTRAINTS zz_manufacturing_orders_done_commit_215 IMMEDIATE;  -- the queued checks pass now (no pending events)
  SET CONSTRAINTS zz_manufacturing_orders_done_commit_215 DEFERRED;
  BEGIN
    ALTER TABLE public.manufacturing_orders DISABLE TRIGGER USER;
    ALTER TABLE public.manufacturing_orders ENABLE ALWAYS TRIGGER zz_manufacturing_orders_done_guard_215;
    PERFORM pg_temp.raises('N4 done back to in progress (215 guard alone)', format('UPDATE public.manufacturing_orders SET status = ''in_progress'' WHERE id = %L',
                           pg_temp.id('W')), 'MFG_DONE_ORDER_IMMUTABLE');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.raises('N4 done figures changed', format('UPDATE public.manufacturing_orders SET completed_quantity = 1 WHERE id = %L', pg_temp.id('W')),
                         'MFG_DONE_ORDER_IMMUTABLE');
  PERFORM pg_temp.raises('N4 done FG warehouse changed', format('UPDATE public.manufacturing_orders SET fg_warehouse_id = %L WHERE id = %L',
                         '52150215-0000-0000-0000-0000000000f3', pg_temp.id('W')), 'MFG_DONE_ORDER_IMMUTABLE');
  PERFORM pg_temp.raises('N4 done deleted', format('DELETE FROM public.manufacturing_orders WHERE id = %L', pg_temp.id('W')), 'MFG_DONE_ORDER_IMMUTABLE');
  -- TRUNCATE (CASCADE) is proven in a session of its own (acceptance_215_commit.sh); here, the statement trigger exists.
  PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'zz_manufacturing_orders_done_guard_215_truncate' AND tgenabled = 'A'),
                     'N4 truncate guard present');
  -- cancel after posting (A has a posted calculation); cancel without postings passes.
  PERFORM pg_temp.raises('N4 cancel after posting', format('UPDATE public.manufacturing_orders SET status = ''cancelled'' WHERE id = %L', pg_temp.id('A')),
                         'MFG_CANCEL_AFTER_POSTING');
  UPDATE public.manufacturing_orders SET status = 'cancelled' WHERE id = v_g;
  PERFORM pg_temp.eq('N4 cancel without postings', (SELECT status FROM public.manufacturing_orders WHERE id = v_g), 'cancelled');
  PERFORM pg_temp.complete('N4 cancelled order', 'G', 'g-done', 'MFG_ORDER_CANCELLED');
  -- the second layer: with the row guard disabled (owner), the deferred check refuses at COMMIT; the readiness shows it.
  SET CONSTRAINTS zz_manufacturing_orders_done_commit_215 IMMEDIATE;
  SET CONSTRAINTS zz_manufacturing_orders_done_commit_215 DEFERRED;
  BEGIN
    ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_guard_215;
    v := pg_temp.sc('reader', 'readiness with a guard disabled', format('public.rpc_mfg_completion_readiness_215(%L)', current_setting('mc.org')));
    PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM jsonb_array_elements(v->'items') i WHERE i->>'code' = 'MFG_DONE_GUARD_NOT_ENABLED'), 'N4 readiness: guard not enabled');
    UPDATE public.manufacturing_orders SET status = 'done' WHERE id = v_g2;
    PERFORM pg_temp.raises('N4 deferred check at COMMIT', 'SET CONSTRAINTS zz_manufacturing_orders_done_commit_215 IMMEDIATE',
                           'MFG_DONE_REQUIRES_COMPLETION_215: commit');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.eq('N4 guard enabled again', (SELECT tgenabled FROM pg_trigger WHERE tgname = 'zz_manufacturing_orders_done_guard_215'), 'A'::"char");
  -- stage_costs: rows of 215 frozen; a client-shaped row with posting columns refused; the legacy upsert retired (42P10).
  PERFORM pg_temp.raises('stage_costs posted row updated', format('UPDATE public.stage_costs SET notes = ''x'' WHERE calc_id = %L', pg_temp.id('W.r')),
                         'STAGE_COSTS_POSTED_ROW_IMMUTABLE');
  PERFORM pg_temp.raises('stage_costs posted row deleted', format('DELETE FROM public.stage_costs WHERE calc_id = %L', pg_temp.id('W.r')),
                         'STAGE_COSTS_POSTED_ROW_IMMUTABLE');
  PERFORM pg_temp.raises('stage_costs truncate', 'TRUNCATE public.stage_costs', 'STAGE_COSTS_POSTED_ROW_IMMUTABLE');
  PERFORM pg_temp.raises('stage_costs row with a calc outside 215', format(
    'INSERT INTO public.stage_costs (org_id, manufacturing_order_id, stage_number, mode, calc_id) VALUES (%L, %L, 30, ''actual'', %L)',
    current_setting('mc.org'), pg_temp.id('A'), pg_temp.id('A.r')), 'STAGE_COSTS_ROW_REQUIRES_POSTING_215');
END
$n4$;

-- ---------------------------------------------------------------------
-- 6. C: on_completion (item FG-C). October: ROLL 100 units, materials 1,000.00, labor 10 h -> 1,100.00 to FORM;
--    FORM completes 80 (labor 9 h; 20 in WIP at 50%) -> 960.00 held, WIP 230.00. November: FORM completes the 20 (labor
--    1 h) -> 240.00. No receipt at either posting; the completion writes ONE receipt of 100 units = 1,200.00, one SLE.
-- ---------------------------------------------------------------------
DO $c$
DECLARE
  v jsonb;
  v_r uuid;
  v_l0 bigint;
  v_s text;
BEGIN
  PERFORM pg_temp.mo('C', 'C');
  PERFORM pg_temp.eq('C pinned on_completion at the 204 event', (SELECT option || '/' || pin_source FROM wardah_internal.mo_fg_receipt_pins_215
                                                                 WHERE mo_id = pg_temp.id('C')), 'on_completion/pin_event');
  PERFORM pg_temp.wip('C', 1, 2);
  PERFORM pg_temp.wip('C', 2, 2);
  PERFORM pg_temp.wip('C', 2, 1);
  PERFORM pg_temp.move('C', 'start', NULL, 1, 2, 100);
  v_r := pg_temp.rec('C', 1, 2, 100, 0);
  PERFORM pg_temp.mat('C', 1, 2, 1000, v_r, 100);
  PERFORM pg_temp.inp('C', 1, 2, 'labor_hours', 10);
  PERFORM pg_temp.count('C', 1, 2, 0, 0, 0);
  PERFORM pg_temp.costed('C.r', 'C', 1, 2);
  PERFORM pg_temp.move('C', 'transfer', 1, 2, 2, 100);
  v_r := pg_temp.rec('C', 2, 2, 80, 0);
  PERFORM pg_temp.mat('C', 2, 2, 0, v_r, 80);
  PERFORM pg_temp.inp('C', 2, 2, 'labor_hours', 9);
  PERFORM pg_temp.count('C', 2, 2, 20, 100, 50);
  PERFORM pg_temp.costed('C.f', 'C', 2, 2);
  v_r := pg_temp.rec('C', 2, 1, 20, 0);
  PERFORM pg_temp.mat('C', 2, 1, 0, v_r, 20);
  PERFORM pg_temp.inp('C', 2, 1, 'labor_hours', 1);
  PERFORM pg_temp.count('C', 2, 1, 0, 0, 0);
  PERFORM pg_temp.costed('C.f1', 'C', 2, 1);
  v_l0 := pg_temp.sles();
  PERFORM pg_temp.post('C rolling', pg_temp.id('C.r'), 'c-r');
  v := pg_temp.post('C forming October', pg_temp.id('C.f'), 'c-f');
  PERFORM pg_temp.ok(v->>'receipt_id' IS NULL AND (v->>'output')::numeric = 960.00 AND (v->>'ending_wip')::numeric = 230.00,
                     'C October: 960.00 held for the completion, WIP 230.00, no receipt');
  v := pg_temp.post('C forming November', pg_temp.id('C.f1'), 'c-f1');
  PERFORM pg_temp.ok(v->>'receipt_id' IS NULL AND (v->>'output')::numeric = 240.00, 'C November: 240.00, no receipt');
  PERFORM pg_temp.eq('C no SLE before the completion', pg_temp.sles(), v_l0);
  PERFORM pg_temp.eq('C FORM holds 1,200.00', (SELECT output_held_cents FROM wardah_internal.mfg_stage_recon_215(current_setting('mc.org')::uuid, pg_temp.id('C'))
                                                WHERE seq = 20), 120000::bigint);
  v_s := pg_temp.state();
  PERFORM pg_temp.complete('C completer without costing.post', 'C', 'c-done', 'MFG_COSTING_POST_DENIED', 'completer');
  PERFORM pg_temp.eq('C refusal leaves no trace', pg_temp.state(), v_s);
  v := pg_temp.complete('C completion', 'C', 'c-done');
  PERFORM pg_temp.eq('C one receipt of both months', (SELECT concat_ws('/', count(*), sum(units), sum(amount_cents), max(cardinality(source_calc_ids)), max(kind))
    FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = pg_temp.id('C')), '1/100/120000/2/completion');
  PERFORM pg_temp.eq('C one SLE row', pg_temp.sles() - v_l0, 1::bigint);
  PERFORM pg_temp.eq('C FG-C bin 100 units 1,200.00', concat_ws('/', pg_temp.fgqty('52150215-0000-0000-0000-0000000001a2'),
    pg_temp.fgbin('52150215-0000-0000-0000-0000000001a2')), '100.000000/1200.0000');
  PERFORM pg_temp.eq('C done 100 at 12.00', (SELECT concat_ws('/', status, trim_scale(completed_quantity), round(unit_cost, 2))
    FROM public.manufacturing_orders WHERE id = pg_temp.id('C')), 'done/100/12.00');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'C reconciliation zero');
END
$c$;

-- ---------------------------------------------------------------------
-- 7. R1, R2 (review 2): completion by units and by value; positive-quantity zero-value output refused.
-- ---------------------------------------------------------------------
DO $r$
DECLARE
  v jsonb;
  v_r uuid;
  v_s text;
BEGIN
  -- R1: 101 started, 100 complete, 1 unit in ROLL WIP with no material and no conversion (value 0.00).
  PERFORM pg_temp.mo('R1');
  PERFORM pg_temp.wip('R1', 1, 2);
  PERFORM pg_temp.wip('R1', 2, 2);
  PERFORM pg_temp.move('R1', 'start', NULL, 1, 2, 101);
  v_r := pg_temp.rec('R1', 1, 2, 100, 0);
  PERFORM pg_temp.mat('R1', 1, 2, 100, v_r, 100);
  PERFORM pg_temp.count('R1', 1, 2, 1, 0, 0);
  PERFORM pg_temp.costed('R1.r', 'R1', 1, 2);
  PERFORM pg_temp.move('R1', 'transfer', 1, 2, 2, 100);
  v_r := pg_temp.rec('R1', 2, 2, 100, 0);
  PERFORM pg_temp.mat('R1', 2, 2, 0, v_r, 100);
  PERFORM pg_temp.count('R1', 2, 2, 0, 0, 0);
  PERFORM pg_temp.costed('R1.f', 'R1', 2, 2);
  PERFORM pg_temp.post('R1 rolling', pg_temp.id('R1.r'), 'r1-r');
  PERFORM pg_temp.post('R1 forming', pg_temp.id('R1.f'), 'r1-f');
  PERFORM pg_temp.eq('R1 WIP value 0.00', (SELECT sum(engine_cents) FROM wardah_internal.mfg_stage_recon_215(current_setting('mc.org')::uuid, pg_temp.id('R1'))), 0::numeric);
  v_s := pg_temp.state();
  PERFORM pg_temp.complete('R1 one unit of zero value in ROLL', 'R1', 'r1-done', 'MFG_COMPLETE_WIP_REMAINS: ROLL');
  PERFORM pg_temp.eq('R1 no trace', pg_temp.state(), v_s);
  -- R2: Z completes 100 units of zero value in ROLL: refused; the completion sees the unposted calculation.
  PERFORM pg_temp.mo('Z');
  PERFORM pg_temp.wip('Z', 1, 1);
  PERFORM pg_temp.move('Z', 'start', NULL, 1, 1, 100);
  v_r := pg_temp.rec('Z', 1, 1, 100, 0);
  PERFORM pg_temp.mat('Z', 1, 1, 0, v_r, 100);
  PERFORM pg_temp.count('Z', 1, 1, 0, 0, 0);
  PERFORM pg_temp.costed('Z.r', 'Z', 1, 1);
  v_s := pg_temp.state();
  PERFORM pg_temp.post('R2 zero-value output', pg_temp.id('Z.r'), 'z-r', 'MFG_OUTPUT_ZERO_VALUE_UNSUPPORTED');
  PERFORM pg_temp.eq('R2 no entry, SLE, stage_costs row', pg_temp.state(), v_s);
  PERFORM pg_temp.complete('R2 completion', 'Z', 'z-done', 'MFG_COMPLETE_UNPOSTED_CALCULATION');
  -- an approved calculation set to posted outside 215 (the 209 state machine allows approved -> posted)
  PERFORM pg_temp.raises('calculation posted outside 215', format('UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET state = ''posted'' WHERE id = %L',
                         pg_temp.id('Z.r')), 'MFG_POSTED_REQUIRES_POSTING_215');
  -- Material on a WIP log that no posted calculation covers: the completion is refused (value apart from units).
  PERFORM pg_temp.wip('R1', 1, 1);
  PERFORM pg_temp.mat('R1', 1, 1, 50, pg_temp.rec('R1', 1, 1, 0.0001, 0), 0.0001);
  PERFORM pg_temp.complete('R1 materials 50.00 with no units', 'R1', 'r1-done2', 'MFG_COMPLETE_');
END
$r$;

-- ---------------------------------------------------------------------
-- 8. M1–M3: mappings (one WIP control), MATERIAL_NOT_IN_GL, foreign pending, WIP account pin. Order M: ROLL only (P(2)).
-- ---------------------------------------------------------------------
DO $m$
DECLARE
  v_r uuid;
  v_s text;
BEGIN
  PERFORM pg_temp.mo('M');
  PERFORM pg_temp.wip('M', 1, 2);
  PERFORM pg_temp.move('M', 'start', NULL, 1, 2, 10);
  v_r := pg_temp.rec('M', 1, 2, 9, 1);
  PERFORM pg_temp.mat('M', 1, 2, 100, v_r, 10);
  PERFORM pg_temp.inp('M', 1, 2, 'labor_hours', 1);
  PERFORM pg_temp.count('M', 1, 2, 0, 0, 0);
  PERFORM pg_temp.costed('M.r', 'M', 1, 2);
  v_s := pg_temp.state();
  UPDATE public.gl_event_mappings SET is_active = false WHERE org_id = current_setting('mc.org')::uuid AND event_code = 'ABNORMAL_SCRAP';
  PERFORM pg_temp.post('M1 abnormal loss without its mapping', pg_temp.id('M.r'), 'm-1', 'ABNORMAL_SCRAP_MAPPING_MISSING');
  UPDATE public.gl_event_mappings SET is_active = true WHERE org_id = current_setting('mc.org')::uuid AND event_code = 'ABNORMAL_SCRAP';
  UPDATE public.gl_event_mappings SET is_active = false WHERE org_id = current_setting('mc.org')::uuid AND event_code = 'LABOR_APPLIED';
  PERFORM pg_temp.post('M1 labor without its mapping', pg_temp.id('M.r'), 'm-2', 'LABOR_APPLIED_MAPPING_MISSING');
  UPDATE public.gl_event_mappings SET is_active = true WHERE org_id = current_setting('mc.org')::uuid AND event_code = 'LABOR_APPLIED';
  -- M2: a work-center row that debits another account than the WIP control (the seed-77 shape).
  INSERT INTO public.gl_event_mappings (org_id, event_code, work_center_code, debit_account_code, credit_account_code)
  VALUES (current_setting('mc.org')::uuid, 'OH_APPLIED', 'WC-R', '1310', '2520');
  PERFORM pg_temp.post('M2 divergent WIP account', pg_temp.id('M.r'), 'm-3', 'MFG_WIP_ACCOUNT_DIVERGENT: OH_APPLIED WC-R');
  DELETE FROM public.gl_event_mappings WHERE org_id = current_setting('mc.org')::uuid AND work_center_code = 'WC-R';
  -- M3: material in WIP that is not in the ledger (a fixture write without its entry).
  BEGIN
    PERFORM set_config('wardah.material_issue_wip_194', pg_temp.wip_id('M', 1, 2)::text, true);
    PERFORM wardah_internal.inventory_gl_gate_take_214(current_setting('mc.org')::uuid);
    UPDATE public.stage_wip_log SET cost_material = cost_material + 1 WHERE id = pg_temp.wip_id('M', 1, 2);
    DELETE FROM wardah_internal.inventory_gl_pending_214 WHERE xact = pg_current_xact_id();
    DELETE FROM wardah_internal.inventory_gl_txn_markers_214 WHERE xact = pg_current_xact_id();
    PERFORM pg_temp.post('M3 material not in the ledger', pg_temp.id('M.r'), 'm-4', 'STAGE_COST_MATERIAL_MISMATCH');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  BEGIN
    -- WIP control broken by another log of the organization (not this calculation's): the gap is refused before any write.
    PERFORM set_config('wardah.material_issue_wip_194', pg_temp.wip_id('R1', 1, 1)::text, true);
    PERFORM wardah_internal.inventory_gl_gate_take_214(current_setting('mc.org')::uuid);
    UPDATE public.stage_wip_log SET cost_material = cost_material + 1 WHERE id = pg_temp.wip_id('R1', 1, 1);
    DELETE FROM wardah_internal.inventory_gl_pending_214 WHERE xact = pg_current_xact_id();
    DELETE FROM wardah_internal.inventory_gl_txn_markers_214 WHERE xact = pg_current_xact_id();
    PERFORM pg_temp.post('M3 WIP control gap', pg_temp.id('M.r'), 'm-5', 'MFG_POSTING_MATERIAL_NOT_IN_GL: ledger - subledger = -1.00');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  BEGIN
    -- N3: a 214 source of another writer pending in the same transaction.
    PERFORM set_config('wardah.material_issue_wip_194', pg_temp.wip_id('R1', 1, 1)::text, true);
    PERFORM wardah_internal.inventory_gl_gate_take_214(current_setting('mc.org')::uuid);
    UPDATE public.stage_wip_log SET cost_material = cost_material + 1 WHERE id = pg_temp.wip_id('R1', 1, 1);
    PERFORM pg_temp.post('N3 foreign pending', pg_temp.id('M.r'), 'm-6', 'MFG_POSTING_FOREIGN_PENDING');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  BEGIN
    -- N3: the WIP account changed after the first 215 posting (pinned 1340).
    UPDATE public.gl_event_mappings SET debit_account_code = '1310' WHERE org_id = current_setting('mc.org')::uuid AND event_code = 'MATERIAL_ISSUE';
    UPDATE public.gl_event_mappings SET debit_account_code = '1310' WHERE org_id = current_setting('mc.org')::uuid AND event_code IN ('LABOR_APPLIED', 'OH_APPLIED');
    UPDATE public.gl_event_mappings SET credit_account_code = '1310' WHERE org_id = current_setting('mc.org')::uuid AND event_code IN ('ABNORMAL_SCRAP', 'MFG_PERIOD_VARIANCE', 'FG_RECEIPT');
    PERFORM pg_temp.post('N3 WIP account changed', pg_temp.id('M.r'), 'm-7', 'MFG_');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.eq('M refusals write nothing', pg_temp.state(), v_s);
  -- N3: an entry on the WIP control or the FG inventory account that no 215 (or 214) writer registered is refused at
  -- COMMIT by the 214 guard, unchanged (here SET CONSTRAINTS ... IMMEDIATE stands for the COMMIT).
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 IMMEDIATE;
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 DEFERRED;
  BEGIN
    INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
    VALUES ('52150215-0000-0000-0000-00000000e001', current_setting('mc.org')::uuid, 'MC-MANUAL', current_setting('mc.today')::date,
            'manual', 'draft', 10, 10, 'MANUAL');
    INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
      (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, '52150215-0000-0000-0000-00000000e001', 1, pg_temp.acc('1330'), 10, 0),
      (current_setting('mc.org')::uuid, current_setting('mc.org')::uuid, '52150215-0000-0000-0000-00000000e001', 2, pg_temp.acc('3200'), 0, 10);
    UPDATE public.gl_entries SET status = 'posted' WHERE id = '52150215-0000-0000-0000-00000000e001';
    PERFORM pg_temp.raises('N3 unregistered entry on the FG inventory account at COMMIT',
                           'SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 IMMEDIATE', 'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.post('M posting', pg_temp.id('M.r'), 'm-ok');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'M reconciliation zero');
END
$m$;

-- ---------------------------------------------------------------------
-- 9. D1–D4: the non-inventory entry is dated the costing period end when that accounting period is open (D1, W1 above),
--    else the first day of the first open period after it (D2); a missing period on the way refuses (D3); the receipt is
--    dated today (D4, W1 above) whatever the costing month.
-- ---------------------------------------------------------------------
DO $d$
DECLARE
  v jsonb;
  v_r uuid;
BEGIN
  PERFORM pg_temp.mo('D');
  PERFORM pg_temp.wip('D', 1, 2);
  PERFORM pg_temp.move('D', 'start', NULL, 1, 2, 10);
  v_r := pg_temp.rec('D', 1, 2, 10, 0);
  PERFORM pg_temp.mat('D', 1, 2, 100, v_r, 10);
  PERFORM pg_temp.inp('D', 1, 2, 'labor_hours', 1);
  PERFORM pg_temp.count('D', 1, 2, 0, 0, 0);
  PERFORM pg_temp.costed('D.r', 'D', 1, 2);
  BEGIN
    UPDATE public.accounting_periods SET status = 'closed' WHERE org_id = current_setting('mc.org')::uuid AND start_date = pg_temp.p(2);
    v := pg_temp.post('D2 costing month closed in accounting', pg_temp.id('D.r'), 'd-2');
    PERFORM pg_temp.eq('D2 dated the first open day after it', (v->>'entry_date')::date, pg_temp.p(1));
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM public.accounting_periods WHERE org_id = current_setting('mc.org')::uuid AND start_date = pg_temp.p(2);
    PERFORM pg_temp.post('D3 no accounting period', pg_temp.id('D.r'), 'd-3', 'ACCOUNTING_PERIOD_UNDEFINED');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  v := pg_temp.post('D1 open period', pg_temp.id('D.r'), 'd-1');
  PERFORM pg_temp.eq('D1 dated the costing period end', (v->>'entry_date')::date, pg_temp.pend(2));
END
$d$;

-- ---------------------------------------------------------------------
-- 10. FG warehouse (K7) and the FG receipt policy (K5-3).
-- ---------------------------------------------------------------------
DO $fg$
DECLARE
  v jsonb;
  v_r uuid;
  v_d jsonb;
  v_s text;
BEGIN
  -- the warehouse
  PERFORM pg_temp.sc('member', 'FG warehouse by a member', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''x'')',
    current_setting('mc.org'), pg_temp.id('M'), '52150215-0000-0000-0000-0000000000f3'), 'MFG_ORDER_UPDATE_DENIED');
  PERFORM pg_temp.sc('whset', 'FG warehouse without an account', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''x'')',
    current_setting('mc.org'), pg_temp.id('M'), '52150215-0000-0000-0000-0000000000f4'), 'INVENTORY_ACCOUNT_REQUIRED');
  PERFORM pg_temp.sc('whset', 'FG warehouse of another organization', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''x'')',
    current_setting('mc.org'), pg_temp.id('M'), '52150215-0000-0000-0000-0000000000f9'), 'MFG_FG_WAREHOUSE_REQUIRED');
  PERFORM pg_temp.sc('whset', 'FG warehouse changed without a reason', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, NULL)',
    current_setting('mc.org'), pg_temp.id('M'), '52150215-0000-0000-0000-0000000000f3'), 'MFG_FG_WAREHOUSE_CHANGE_REASON_REQUIRED');
  v := pg_temp.sc('whset', 'FG warehouse changed before any receipt', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''second store'')',
    current_setting('mc.org'), pg_temp.id('M'), '52150215-0000-0000-0000-0000000000f3'));
  PERFORM pg_temp.ok((v->>'changed')::boolean AND EXISTS (SELECT 1 FROM public.audit_logs WHERE action = 'manufacturing.order.fg_warehouse.set'
                     AND entity_id = pg_temp.id('M')::text AND metadata->>'reason' = 'second store'), 'FG warehouse change audited');
  PERFORM pg_temp.sc('whset', 'FG warehouse after the first receipt', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''x'')',
    current_setting('mc.org'), pg_temp.id('R1'), '52150215-0000-0000-0000-0000000000f3'), 'MFG_FG_WAREHOUSE_LOCKED');
  PERFORM pg_temp.raises('FG warehouse after the first receipt (owner)', format('UPDATE public.manufacturing_orders SET fg_warehouse_id = %L WHERE id = %L',
    '52150215-0000-0000-0000-0000000000f3', pg_temp.id('R1')), 'MFG_FG_WAREHOUSE_LOCKED');
  PERFORM pg_temp.sc('whset', 'FG warehouse of a done order', format('public.rpc_set_mo_fg_warehouse_215(%L, %L, %L, ''x'')',
    current_setting('mc.org'), pg_temp.id('W'), '52150215-0000-0000-0000-0000000000f3'), 'MFG_DONE_ORDER_IMMUTABLE');

  -- the late pin: L was pinned in 204 before 215 (no FG pin row).
  PERFORM pg_temp.mo('L', 'P', true, false);
  PERFORM pg_temp.eq('L has no FG pin', (SELECT count(*) FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = pg_temp.id('L')), 0::bigint);
  PERFORM pg_temp.wip('L', 1, 2);
  PERFORM pg_temp.wip('L', 2, 2);
  PERFORM pg_temp.move('L', 'start', NULL, 1, 2, 10);
  v_r := pg_temp.rec('L', 1, 2, 10, 0);
  PERFORM pg_temp.mat('L', 1, 2, 100, v_r, 10);
  PERFORM pg_temp.count('L', 1, 2, 0, 0, 0);
  PERFORM pg_temp.costed('L.r', 'L', 1, 2);
  PERFORM pg_temp.move('L', 'transfer', 1, 2, 2, 10);
  v_r := pg_temp.rec('L', 2, 2, 10, 0);
  PERFORM pg_temp.mat('L', 2, 2, 0, v_r, 10);
  PERFORM pg_temp.inp('L', 2, 2, 'labor_hours', 1);
  PERFORM pg_temp.count('L', 2, 2, 0, 0, 0);
  PERFORM pg_temp.costed('L.f', 'L', 2, 2);
  PERFORM pg_temp.post('L rolling (no pin needed)', pg_temp.id('L.r'), 'l-r');
  v_s := pg_temp.state();
  PERFORM pg_temp.post('L forming without a pin', pg_temp.id('L.f'), 'l-f', 'MFG_FG_POLICY_PIN_MISSING');
  PERFORM pg_temp.eq('L refusal leaves no trace', pg_temp.state(), v_s);
  PERFORM pg_temp.sc('member', 'late pin by a member', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, NULL, ''x'')',
    current_setting('mc.org'), pg_temp.id('L')), 'MFG_COST_POLICY_APPROVE_DENIED');
  PERFORM pg_temp.sc('admin2', 'late pin without a reason', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, NULL, ''  '')',
    current_setting('mc.org'), pg_temp.id('L')), 'MFG_FG_POLICY_PIN_REASON_REQUIRED');
  PERFORM pg_temp.sc('admin2', 'late pin against the version', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, ''on_completion'', ''x'')',
    current_setting('mc.org'), pg_temp.id('L')), 'MFG_FG_POLICY_OPTION_CONFLICTS_WITH_VERSION: on_period_costing');
  v := pg_temp.sc('admin2', 'late pin', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, NULL, ''order opened before 215'')',
    current_setting('mc.org'), pg_temp.id('L')));
  PERFORM pg_temp.eq('late pin: the 204 version and day', (SELECT concat_ws('/', p.option, p.pin_source, p.pinned_on = c.pinned_on, p.policy_version_id = c.policy_version_id)
    FROM wardah_internal.mo_fg_receipt_pins_215 p JOIN wardah_internal.mo_cost_policy_pins c ON c.mo_id = p.mo_id WHERE p.mo_id = pg_temp.id('L')),
    'on_period_costing/late_pin/t/t');
  PERFORM pg_temp.sc('admin2', 'late pin twice', format('public.rpc_pin_mo_fg_receipt_policy_215(%L, %L, NULL, ''again'')',
    current_setting('mc.org'), pg_temp.id('L')), 'MFG_FG_POLICY_PIN_EXISTS');
  PERFORM pg_temp.raises('pin row immutable', format('UPDATE wardah_internal.mo_fg_receipt_pins_215 SET option = ''on_completion'' WHERE mo_id = %L', pg_temp.id('L')),
                         '55000');
  v := pg_temp.post('L forming after the pin', pg_temp.id('L.f'), 'l-f');
  PERFORM pg_temp.ok(v->>'receipt_id' IS NOT NULL, 'L received at the posting (on_period_costing)');

  -- rules on a second draft (effective tomorrow): author only, once, one company row, no immediate_provisional before 217.
  v_d := pg_temp.sc('admin', 'second policy draft', format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, 1, gen_random_uuid())',
    current_setting('mc.org'), (SELECT payload || jsonb_build_object('effective_from', (current_setting('mc.today')::date + 1)::text)
                                FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = pg_temp.id('draft1'))));
  PERFORM pg_temp.keep('draft2', (v_d->>'draft_id')::uuid);
  PERFORM pg_temp.sc('admin2', 'rules by another than the author', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), '[{"level":"company","option":"on_completion"}]'), 'MFG_FG_POLICY_DRAFT_AUTHOR_ONLY');
  PERFORM pg_temp.sc('admin', 'rules without a company row', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), jsonb_build_array(jsonb_build_object('level', 'item_category', 'ref_id', '52150215-0000-0000-0000-0000000009c1',
    'option', 'on_completion'))), 'MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED');
  PERFORM pg_temp.sc('admin', 'rules with immediate_provisional', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), '[{"level":"company","option":"immediate_provisional"}]'), 'MFG_FG_POLICY_OPTION_NOT_AVAILABLE');
  PERFORM pg_temp.sc('admin', 'rules with a duplicate', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), '[{"level":"company","option":"on_completion"},{"level":"company","option":"on_completion"}]'),
    'MFG_FG_POLICY_RULES_INVALID');
  PERFORM pg_temp.sc('admin', 'rules with an item of another organization', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), jsonb_build_array(jsonb_build_object('level', 'company', 'option', 'on_completion'),
    jsonb_build_object('level', 'item', 'ref_id', gen_random_uuid(), 'option', 'on_completion'))), 'MFG_FG_POLICY_RULES_INVALID: item not in organization');
  PERFORM pg_temp.sc('admin', 'rules on an approved draft', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft1'), '[{"level":"company","option":"on_completion"}]'), 'MFG_FG_POLICY_DRAFT_NOT_PENDING');
  PERFORM pg_temp.sc('admin', 'rules on the draft', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), jsonb_build_array(jsonb_build_object('level', 'company', 'option', 'on_completion'),
    jsonb_build_object('level', 'item_category', 'ref_id', '52150215-0000-0000-0000-0000000009c1', 'option', 'on_period_costing'))));
  PERFORM pg_temp.sc('admin', 'rules twice', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)',
    current_setting('mc.org'), pg_temp.id('draft2'), '[{"level":"company","option":"on_completion"}]'), 'MFG_FG_POLICY_RULES_ALREADY_SET');
  -- 217 later: a version carrying immediate_provisional is refused at the 205 approval itself (rules written by the owner
  -- past the RPC), and the approval rolls back.
  BEGIN
    UPDATE wardah_internal.mfg_fg_receipt_draft_rules_215 SET rules = '[{"level":"company","option":"immediate_provisional"}]'
    WHERE draft_id = pg_temp.id('draft2');
    RAISE EXCEPTION 'MC215_UNEXPECTED_UPDATE';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'MC215_UNEXPECTED_UPDATE' THEN RAISE; END IF;
  END;
  BEGIN
    ALTER TABLE wardah_internal.mfg_fg_receipt_draft_rules_215 DISABLE TRIGGER USER;
    UPDATE wardah_internal.mfg_fg_receipt_draft_rules_215 SET rules = '[{"level":"company","option":"immediate_provisional"}]'
    WHERE draft_id = pg_temp.id('draft2');
    -- review 5: rules changed beside the RPC are not the approved revision's
    PERFORM pg_temp.sc('admin2', '217 later: forged rules outside the approved fingerprint', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
      current_setting('mc.org'), pg_temp.id('draft2'), (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = pg_temp.id('draft2'))),
      'MFG_FG_POLICY_RULES_NOT_IN_APPROVED_REVISION');
    -- the forgery carried into a new revision and fingerprint too: the rule validation still refuses the option
    UPDATE wardah_internal.mfg_cost_policy_drafts_205 SET payload_hash = 'forged', revision = revision + 1 WHERE id = pg_temp.id('draft2');
    PERFORM pg_temp.sc('admin2', '217 later: approval of immediate_provisional', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
      current_setting('mc.org'), pg_temp.id('draft2'), (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = pg_temp.id('draft2'))),
      'MFG_FG_POLICY_OPTION_NOT_AVAILABLE');
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  v := pg_temp.sc('admin2', 'second version approved with its rules', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)',
    current_setting('mc.org'), pg_temp.id('draft2'), (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = pg_temp.id('draft2'))));
  PERFORM pg_temp.eq('second version rules', (SELECT string_agg(level || ':' || option, ',' ORDER BY level) FROM wardah_internal.mfg_fg_receipt_rules_215 r
    JOIN wardah_internal.mfg_cost_policy_versions v ON v.id = r.policy_version_id WHERE v.idempotency_key = pg_temp.id('draft2')),
    'company:on_completion,item_category:on_period_costing');
END
$fg$;

-- ---------------------------------------------------------------------
-- 11. Readiness (read only) and the per-order read.
-- ---------------------------------------------------------------------
DO $ready$
DECLARE
  v jsonb;
  v_s text := pg_temp.state();
BEGIN
  PERFORM pg_temp.sc('member', 'readiness by a member', format('public.rpc_mfg_completion_readiness_215(%L)', current_setting('mc.org')),
                     'MFG_COMPLETION_READINESS_DENIED');
  v := pg_temp.sc('reader', 'readiness', format('public.rpc_mfg_completion_readiness_215(%L)', current_setting('mc.org')));
  PERFORM pg_temp.eq('readiness: no blocker', (v->>'blocking')::boolean, false);
  PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM jsonb_array_elements(v->'items') i WHERE i->>'code' = 'STAGE_COST_APPROVED_UNPOSTED'),
                     'readiness: approved calculations not posted (information)');
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'items') i WHERE i->>'code' IN ('MFG_WIP_STAGE_RECON_MISMATCH', 'MFG_WIP_RECON_UNEXPLAINED',
                     'MFG_DONE_WITHOUT_COMPLETION', 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER', 'MFG_POSTING_MAPPINGS')), 'readiness: reconciliation, guards and mappings clean');
  v := pg_temp.sc('reader', 'readiness of the other organization (not a member)', format('public.rpc_mfg_completion_readiness_215(%L)',
                  '52150215-0000-0000-0000-0000000000b1'), 'NOT_ORG_MEMBER');
  PERFORM pg_temp.eq('readiness writes nothing', pg_temp.state(), v_s);
  v := pg_temp.sc('whset', 'per-order read', format('public.rpc_get_mo_completion_215(%L, %L)', current_setting('mc.org'), pg_temp.id('W')));
  PERFORM pg_temp.eq('per-order read of W', concat_ws('/', v->>'status', jsonb_array_length(v->'postings'), jsonb_array_length(v->'receipts'),
    v->'completion'->>'idempotency_key'), 'done/4/2/w-done');
  PERFORM pg_temp.sc('member', 'per-order read by a member', format('public.rpc_get_mo_completion_215(%L, %L)', current_setting('mc.org'), pg_temp.id('W')),
                     'MFG_ORDER_READ_DENIED');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'final reconciliation zero');
END
$ready$;

SELECT 'MC215 COMPLETION: ALL PASS (' || count(*) || ' checks)' FROM mc_checks;
ROLLBACK;
