-- Acceptance for Migration 209 (stage cost engine, design docs/db/STAGE_COST_ENGINE_208_DESIGN.md, owner decisions
-- D1=2, D2=1, D3=1, D4=2, R1-R6, C7 period classification) on a fresh database through 209.
--
-- Fixtures (production records and inputs, BOM snapshots, M207 issue movements, stage WIP logs) are written as the
-- table owner, as earlier phases would have written them; every 209 action goes through its public RPC as an
-- authenticated user. Expected amounts are the reference calculator's (docs/db/stage-cost-208/reference_208.py),
-- to the halala. Sections:
--    1. catalog: private storage, RPC ACL, nothing seeded, template exclusion
--    2. permissions, separation of duties (R2/R3/R4), tenant isolation, idempotency
--    3. E1/A2: weighted average, C7 at the period end, stale dependency, recalculation
--    4. T1 (R3): transfer of 640 of 800 units; 160 held in the layer; unbalanced units; overdraw
--    5. M1/M2/M2b/M2c (D1, D2, D3, R1): scrap rules by level, snapshot at the period end
--    6. A1/M3/M3b/A4 (D4, R2, R4, R5): period variances step by step; negative cost; missing count
--    7. A3/A3b/A3c (C7 by period, both directions; pair binding)
--    8. contract §10 ledger: posted source, downstream posted; group E late entries (fail-closed)
--    9. R6: stage_wip_log and stage_costs never written by 209
-- Rolled back at the end.
\set ON_ERROR_STOP on

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_t text;
  v_fn text;
BEGIN
  FOR v_t IN SELECT 'wardah_internal.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname = 'wardah_internal' AND c.relkind = 'r' AND c.relname LIKE '%\_209' ESCAPE '\' LOOP
    IF has_table_privilege('authenticated', v_t, 'SELECT') OR has_table_privilege('authenticated', v_t, 'INSERT')
       OR has_table_privilege('authenticated', v_t, 'UPDATE') OR has_table_privilege('anon', v_t, 'SELECT')
       OR has_table_privilege('service_role', v_t, 'SELECT') OR has_table_privilege('service_role', v_t, 'INSERT') THEN
      RAISE EXCEPTION 'SC209_TABLE_EXPOSED: %', v_t;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'wardah_internal' AND c.relkind = 'r' AND c.relname LIKE '%\_209' ESCAPE '\') <> 14 THEN
    RAISE EXCEPTION 'SC209_TABLE_COUNT';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY[
    'public.rpc_set_scrap_rule_209(uuid,text,uuid,uuid,uuid,uuid,numeric,numeric,date,text,uuid)',
    'public.rpc_record_stage_period_count_209(uuid,uuid,uuid,date,numeric,numeric,numeric,date,uuid,text,uuid)',
    'public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)',
    'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)',
    'public.rpc_decide_stage_move_209(uuid,uuid,text,text)',
    'public.rpc_calculate_stage_cost_209(uuid,uuid,uuid,date,uuid)',
    'public.rpc_approve_stage_cost_209(uuid,uuid,uuid)',
    'public.rpc_add_stage_period_variance_reason_209(uuid,text,text)',
    'public.rpc_classify_stage_period_variance_209(uuid,uuid,uuid,text,uuid)',
    'public.rpc_approve_stage_period_variance_209(uuid,uuid,numeric,uuid)',
    'public.rpc_classify_issue_variance_period_209(uuid,uuid,uuid,uuid,date,numeric,numeric,uuid,text,uuid)',
    'public.rpc_get_stage_cost_209(uuid,uuid)'] LOOP
    IF NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') OR has_function_privilege('anon', v_fn, 'EXECUTE')
       OR has_function_privilege('service_role', v_fn, 'EXECUTE') OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_fn::regprocedure) THEN
      RAISE EXCEPTION 'SC209_RPC_ACL_UNEXPECTED: %', v_fn;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'wardah_internal.mfg_sc_stage_wa_209(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'SC209_INTERNAL_EXPOSED';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_scrap_rules_209) OR EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_reasons_209) THEN
    RAISE EXCEPTION 'SC209_SEEDED';
  END IF;
  RAISE NOTICE 'SC209_CATALOG_OK';
END
$catalog$;

-- The two explicit-grant keys never reach a role through template wildcard expansion (design §7.3).
DO $template$
DECLARE
  v_src text := (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure);
BEGIN
  IF position('''manufacturing.period_variances.classify''' IN v_src) = 0 OR position('''manufacturing.period_variances.approve''' IN v_src) = 0
     OR position('''manufacturing.material_variances.classify''' IN v_src) = 0 THEN
    RAISE EXCEPTION 'SC209_TEMPLATE_EXCLUSION';
  END IF;
  RAISE NOTICE 'SC209_TEMPLATE_OK';
END
$template$;

\ir acceptance_209_fixtures.sql

-- ---------------------------------------------------------------------
-- 2 + 3. E1 / A2 on order E: stage 1 in P(5) (empty, zero count) then P(4) (contract E1), with a FILM line (1 kg/unit).
-- ---------------------------------------------------------------------
DO $e1$
DECLARE
  v jsonb;
  v_c0 uuid;
  v_c1 uuid;
  v_r uuid;
  v_cnt uuid;
  v_key uuid := gen_random_uuid();
  v_key2 uuid := gen_random_uuid();
BEGIN
  PERFORM pg_temp.mo('E', 1, '[[10,1,"WC-E1"],[20,2,"WC-M1"],[30,3,"WC-M3"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('E', 1, 5);
  PERFORM pg_temp.wip('E', 1, 4);
  PERFORM pg_temp.wip('E', 2, 4);
  PERFORM pg_temp.wip('E', 3, 4);

  -- R2: no count, no draft.
  PERFORM pg_temp.calc('E P5 without count', 'E', 1, 5, 'STAGE_COST_PERIOD_COUNT_MISSING');
  -- Permissions and separation of duties (R2).
  PERFORM pg_temp.sc('member', 'member records a count', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, 0, 100, 100, %L, NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), pg_temp.pend(5)),
    'STAGE_COST_PERMISSION_DENIED: manufacturing.stage_counts.record');
  v := pg_temp.sc('checker', 'checker records', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, 0, 100, 100, %L, NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), pg_temp.pend(5)));
  PERFORM pg_temp.sc('checker', 'checker approves own count', format('public.rpc_decide_stage_period_count_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v->>'id'), 'STAGE_COST_SELF_APPROVAL_DENIED');
  PERFORM pg_temp.sc('admin', 'org admin approves a count it did not record', format('public.rpc_decide_stage_period_count_209(%L, %L, ''reject'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v->>'id'), 'STAGE_COST_REASON_REQUIRED');
  PERFORM pg_temp.sc('admin', 'reject with a reason', format('public.rpc_decide_stage_period_count_209(%L, %L, ''reject'', ''wrong bin'')',
    '52090209-0000-0000-0000-0000000000a1', v->>'id'));
  PERFORM pg_temp.sc('counter', 'count dated in the future', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, 0, 100, 100, %L, NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), current_date + 400), 'STAGE_COST_COUNT_DATE_INVALID');
  PERFORM pg_temp.sc('counter', 'count of a month with no WIP log', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, 0, 100, 100, %L, NULL, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(6), pg_temp.pend(6)), 'STAGE_COST_PERIOD_MISMATCH');
  PERFORM pg_temp.calc('E P5 with only a rejected count', 'E', 1, 5, 'STAGE_COST_PERIOD_COUNT_MISSING');
  -- Zero is a count (R2).
  PERFORM pg_temp.keep('E.cnt5', pg_temp.count('E', 1, 5, 0, 100, 100));
  PERFORM pg_temp.sc('member', 'member calculates', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5)), 'STAGE_COST_PERMISSION_DENIED: manufacturing.costing.calculate');
  PERFORM pg_temp.sc('b_admin', 'other org calculates', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5)), 'NOT_ORG_MEMBER');
  PERFORM pg_temp.sc('b_admin', 'other org names A''s order through B', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000b1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5)), 'MFG_PRODUCTION_MO_NOT_FOUND');
  PERFORM pg_temp.sc('b_admin', 'other org reads A', format('public.rpc_get_stage_cost_209(%L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E')), 'NOT_ORG_MEMBER');
  -- Idempotency: the same key replays; the same key for another key conflicts.
  v := pg_temp.sc('calc', 'E P5 calc', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), v_key));
  v_c0 := (v->>'id')::uuid;
  PERFORM pg_temp.eq('E P5 zero calc', (v->'outputs'->>'accounted')::numeric, 0::numeric);
  PERFORM pg_temp.eq('E P5 replay', (pg_temp.sc('calc', 'E P5 replay', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), v_key))->>'replayed')::boolean, true);
  PERFORM pg_temp.sc('calc', 'E P5 key reused', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(4), v_key), 'STAGE_COST_IDEMPOTENCY_CONFLICT');
  v := pg_temp.calc('E P5 unchanged', 'E', 1, 5);
  PERFORM pg_temp.eq('E P5 unchanged keeps the version', (v->>'id')::uuid, v_c0);
  PERFORM pg_temp.eq('E P5 unchanged flag', (v->>'unchanged')::boolean, true);
  -- Review P2: a key that found the inputs unchanged is still bound to the version it returned.
  v := pg_temp.sc('calc', 'E P5 unchanged with key 2', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), v_key2));
  PERFORM pg_temp.eq('E P5 key 2 unchanged', (v->>'unchanged')::boolean || '/' || (v->>'replayed') || '/' || ((v->>'id')::uuid = v_c0), 'true/false/true');
  PERFORM pg_temp.eq('E P5 key 2 recorded', (SELECT calc_id::text || '/' || created_new FROM wardah_internal.mfg_stage_cost_calc_requests_209
                                             WHERE idempotency_key = v_key2), v_c0::text || '/false');
  v := pg_temp.sc('calc', 'E P5 key 2 replay', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), v_key2));
  PERFORM pg_temp.eq('E P5 key 2 replay', (v->>'replayed') || '/' || (v->>'unchanged') || '/' || ((v->>'id')::uuid = v_c0), 'true/true/true');
  PERFORM pg_temp.approve('E P5 approve by the drafter (no approve key)', v_c0, 'STAGE_COST_PERMISSION_DENIED: manufacturing.costing.approve', 'calc');
  PERFORM pg_temp.approve('E P5 approve by member', v_c0, 'STAGE_COST_PERMISSION_DENIED: manufacturing.costing.approve', 'member');
  PERFORM pg_temp.approve('E P5 approve', v_c0);
  PERFORM pg_temp.approve('E P5 approve twice', v_c0, 'STAGE_COST_STATE_INVALID: approved');

  -- P(4), contract E1: 1,000 started, 800 completed, 200 in WIP at 100% material / 50% conversion; material 10,000.00;
  -- WC-E1 100 labor h + 100 machine h. The FILM key: expected 800 kg, issued 805 kg (a surplus, unclassified).
  PERFORM pg_temp.move('E', 'start', NULL, 1, 4, 1000);
  v_r := pg_temp.rec('E', 1, 4, 800, 0);
  PERFORM pg_temp.keep('E.r4', v_r);
  PERFORM pg_temp.mv('E', 1, 4, 'backflush', 805, 10000.00, v_r);
  PERFORM pg_temp.inp('E', 1, 4, 'WC-E1', 'labor_hours', 100);
  PERFORM pg_temp.inp('E', 1, 4, 'WC-E1', 'machine_hours', 100);
  v_cnt := pg_temp.count('E', 1, 4, 200, 100, 50);
  v := pg_temp.calc('E1 calc', 'E', 1, 4);
  v_c1 := (v->>'id')::uuid;
  PERFORM pg_temp.keep('E.c4', v_c1);
  PERFORM pg_temp.eq('E1 to', (v->'outputs'->>'to')::numeric, 1244444::numeric);
  PERFORM pg_temp.eq('E1 ewip', (v->'outputs'->>'ewip')::numeric, 255556::numeric);
  PERFORM pg_temp.eq('E1 abnormal', (v->'outputs'->>'abnormal')::numeric, 0::numeric);
  PERFORM pg_temp.eq('E1 material split', pg_temp.split(v_c1, 'material'), 'material:800000/0/200000');
  PERFORM pg_temp.eq('E1 conversion split', pg_temp.split(v_c1, 'conversion'), 'labor:177778/0/22222 MACHINE_OH:266666/0/33334');
  PERFORM pg_temp.eq('E1 layer', (SELECT string_agg(category || '/' || component || '=' || amount_cents, ' ' ORDER BY origin_seq, category DESC, component)
                                   FROM wardah_internal.mfg_stage_cost_layers_209 WHERE calc_id = v_c1),
                     'material/material=800000 conversion/labor=177778 conversion/MACHINE_OH=266666');
  PERFORM pg_temp.eq('E1 load lines', (SELECT string_agg(component || '=' || amount_cents, ' ' ORDER BY component COLLATE "C")
                                        FROM wardah_internal.mfg_stage_cost_lines_209 WHERE calc_id = v_c1 AND line_kind = 'load'),
                     'MACHINE_OH=300000 labor=200000');
  PERFORM pg_temp.eq('E1 sources', (SELECT string_agg(kind || ':' || (source_calc_id = v_c0), ',') FROM wardah_internal.mfg_stage_cost_calc_sources_209
                                     WHERE calc_id = v_c1), 'beginning:true');
  -- A2 / C7: the draft saved; approval names the unclassified component.
  PERFORM pg_temp.eq('A2 gates at save', v->'gates', '["STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED: FILM"]'::jsonb);
  PERFORM pg_temp.approve('A2 approve unclassified', v_c1, 'STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED: FILM');
  PERFORM pg_temp.sc('admin', 'A2 org admin classifies', format(
    'public.rpc_classify_issue_variance_period_209(%L, %L, %L, %L, %L, 800, 805, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), '52090209-0000-0000-0000-0000000002f1', pg_temp.p(4),
    current_setting('sc.surplus')), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.sc('mvc', 'A2 wrong reason kind', format(
    'public.rpc_classify_issue_variance_period_209(%L, %L, %L, %L, %L, 800, 805, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), '52090209-0000-0000-0000-0000000002f1', pg_temp.p(4),
    current_setting('sc.short')), 'MFG_VARIANCE_REASON_KIND_MISMATCH');
  PERFORM pg_temp.sc('mvc', 'A2 classify', format(
    'public.rpc_classify_issue_variance_period_209(%L, %L, %L, %L, %L, 800, 805, %L, %L, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), '52090209-0000-0000-0000-0000000002f1', pg_temp.p(4),
    current_setting('sc.surplus'), 'trial roll'));
  PERFORM pg_temp.eq('A2 gates classified', pg_temp.gates(v_c1), '');
  -- A2 stale: the P(5) count is corrected (still zero, a new approved count) -> a new P(5) version -> E1 becomes stale.
  PERFORM pg_temp.count('E', 1, 5, 0, 100, 100, pg_temp.id('E.cnt5'));
  v := pg_temp.calc('E P5 v2', 'E', 1, 5);
  PERFORM pg_temp.eq('E P5 v2 version', (v->>'version_no')::integer, 2);
  -- Review P2: after the inputs changed, replaying key 2 returns version 1 again and creates nothing.
  PERFORM pg_temp.eq('E P5 key 2 replay after change', (SELECT (x->>'replayed') || '/' || ((x->>'id')::uuid = v_c0) || '/' || (x->>'version_no')
    FROM pg_temp.sc('calc', 'E P5 key 2 replay after change', format('public.rpc_calculate_stage_cost_209(%L, %L, %L, %L, %L)',
      '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.p(5), v_key2)) x), 'true/true/1');
  PERFORM pg_temp.eq('E P5 versions after key 2 replay', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_calcs_209
                                                           WHERE mo_id = pg_temp.id('E') AND stage_id = pg_temp.st(1) AND period_start = pg_temp.p(5)), 2::bigint);
  PERFORM pg_temp.eq('E P5 v1 superseded', (SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_c0), 'superseded');
  PERFORM pg_temp.eq('E1 stale', (SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_c1), 'stale');
  PERFORM pg_temp.eq('A2 gates classified but stale', pg_temp.gates(v_c1), 'STAGE_COST_DEPENDENCY_STALE');
  PERFORM pg_temp.approve('A2 approve stale', v_c1, 'STAGE_COST_DEPENDENCY_STALE');
  PERFORM pg_temp.calc('E1 recalc on an unapproved source', 'E', 1, 4, 'STAGE_COST_SOURCE_NOT_APPROVED: beginning WIP');
  PERFORM pg_temp.approve('E P5 v2 approve', (v->>'id')::uuid);
  v := pg_temp.calc('E1 v2', 'E', 1, 4);
  PERFORM pg_temp.eq('E1 v2 version', (v->>'version_no')::integer, 2);
  PERFORM pg_temp.eq('E1 v2 to', (v->'outputs'->>'to')::numeric, 1244444::numeric);
  PERFORM pg_temp.approve('E1 v2 approve', (v->>'id')::uuid);
  PERFORM pg_temp.keep('E.c4', (v->>'id')::uuid);
  RAISE NOTICE 'SC209_E1_A2_OK';
END
$e1$;

-- ---------------------------------------------------------------------
-- 3b. Review P1: a source approved on inputs that later changed. Order S1, stage 1: P(5) "November" (contract E1
-- numbers), P(4) "December" (the 200 in WIP complete), P(3) "January" (nothing). November's count is corrected
-- (conversion 50% -> 40%) and the replacement approved, but November is not recalculated: December and January
-- (an indirect dependant) must not be approved on November's old ending WIP.
-- ---------------------------------------------------------------------
DO $p1$
DECLARE
  v jsonb;
  v_nov uuid;
  v_dec uuid;
  v_jan uuid;
  v_cnt uuid;
  v_r uuid;
  v_dec_to numeric;
BEGIN
  PERFORM pg_temp.mo('S1', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('S1', 1, 5);
  PERFORM pg_temp.wip('S1', 1, 4);
  PERFORM pg_temp.wip('S1', 1, 3);
  PERFORM pg_temp.move('S1', 'start', NULL, 1, 5, 1000);
  v_r := pg_temp.rec('S1', 1, 5, 800, 0);
  PERFORM pg_temp.mv('S1', 1, 5, 'backflush', 800, 10000.00, v_r);
  PERFORM pg_temp.inp('S1', 1, 5, 'WC-E1', 'labor_hours', 100);
  PERFORM pg_temp.inp('S1', 1, 5, 'WC-E1', 'machine_hours', 100);
  v_cnt := pg_temp.count('S1', 1, 5, 200, 100, 50);
  v := pg_temp.calc('S1 Nov', 'S1', 1, 5);
  v_nov := (v->>'id')::uuid;
  PERFORM pg_temp.eq('S1 Nov to', (v->'outputs'->>'to')::numeric, 1244444::numeric);
  PERFORM pg_temp.approve('S1 Nov approve', v_nov);
  v_r := pg_temp.rec('S1', 1, 4, 200, 0);
  PERFORM pg_temp.mv('S1', 1, 4, 'backflush', 200, 2500.00, v_r);
  PERFORM pg_temp.count('S1', 1, 4, 0, 100, 100);
  v := pg_temp.calc('S1 Dec', 'S1', 1, 4);
  v_dec := (v->>'id')::uuid;
  v_dec_to := (v->'outputs'->>'to')::numeric;
  PERFORM pg_temp.eq('S1 Dec gates before the correction', pg_temp.gates(v_dec), '');
  PERFORM pg_temp.approve('S1 Dec approve', v_dec);
  PERFORM pg_temp.count('S1', 1, 3, 0, 100, 100);
  v := pg_temp.calc('S1 Jan', 'S1', 1, 3);
  v_jan := (v->>'id')::uuid;
  PERFORM pg_temp.eq('S1 Jan gates before the correction', pg_temp.gates(v_jan), '');

  -- The correction: a replacement November count, approved; November stays approved and is not recalculated.
  PERFORM pg_temp.count('S1', 1, 5, 200, 100, 40, v_cnt);
  PERFORM pg_temp.eq('S1 Nov still approved', (SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_nov), 'approved');
  PERFORM pg_temp.eq('S1 Jan gate names November (indirect)', pg_temp.gates(v_jan),
                     'STAGE_COST_SOURCE_INPUTS_CHANGED: source ' || v_nov || ' (period ' || pg_temp.p(5) || ')');
  PERFORM pg_temp.approve('S1 Jan approve on a changed indirect source', v_jan, 'STAGE_COST_SOURCE_INPUTS_CHANGED: source ' || v_nov);
  -- December was approved before the correction and keeps that state until November is recalculated (which makes it
  -- stale, contract §10); its live gate already names November.
  PERFORM pg_temp.eq('S1 Dec approved before the correction stays approved', (SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209
                                                                                WHERE id = v_dec), 'approved');
  PERFORM pg_temp.eq('S1 Dec gate names November (direct)', pg_temp.gates(v_dec),
                     'STAGE_COST_SOURCE_INPUTS_CHANGED: source ' || v_nov || ' (period ' || pg_temp.p(5) || ')');

  -- The way out: recalculate November (a new version, its dependants stale), approve it, then December and January.
  v := pg_temp.calc('S1 Nov v2', 'S1', 1, 5);
  PERFORM pg_temp.eq('S1 Nov v2 version', (v->>'version_no')::integer, 2);
  PERFORM pg_temp.eq('S1 Dec and Jan stale', (SELECT string_agg(state, ',' ORDER BY period_start DESC) FROM wardah_internal.mfg_stage_cost_calcs_209
                                              WHERE id IN (v_dec, v_jan)), 'stale,stale');
  PERFORM pg_temp.eq('S1 Nov v2 ewip moved', (v->'outputs'->>'ewip')::numeric < 255556, true);
  PERFORM pg_temp.approve('S1 Nov v2 approve', (v->>'id')::uuid);
  v := pg_temp.calc('S1 Dec v2', 'S1', 1, 4);
  PERFORM pg_temp.eq('S1 Dec v2 follows the corrected November', (v->'outputs'->>'to')::numeric <> v_dec_to, true);
  PERFORM pg_temp.eq('S1 Dec v2 gates', pg_temp.gates((v->>'id')::uuid), '');
  PERFORM pg_temp.approve('S1 Dec v2 approve', (v->>'id')::uuid);
  v := pg_temp.calc('S1 Jan v2', 'S1', 1, 3);
  PERFORM pg_temp.approve('S1 Jan v2 approve', (v->>'id')::uuid);
  RAISE NOTICE 'SC209_SOURCE_INPUTS_CHANGED_OK';
END
$p1$;

-- ---------------------------------------------------------------------
-- 4. T1 (R3): 640 of E1's 800 completed units move to stage 2 in P(4); 160 stay held in stage 1's layer.
-- ---------------------------------------------------------------------
DO $t1$
DECLARE
  v jsonb;
  v_mv uuid;
  v_cnt uuid;
  v_c2 uuid;
BEGIN
  PERFORM pg_temp.sc('counter', 'start into stage 2', format(
    'public.rpc_record_stage_move_209(%L, %L, ''start'', NULL, %L, %L, 10, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(2), pg_temp.p(4), pg_temp.p(4) + 3), 'STAGE_COST_START_NOT_FIRST_STAGE');
  PERFORM pg_temp.sc('counter', 'backward transfer', format(
    'public.rpc_record_stage_move_209(%L, %L, ''transfer'', %L, %L, %L, 10, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(2), pg_temp.st(1), pg_temp.p(4), pg_temp.p(4) + 3),
    'STAGE_COST_TRANSFER_DIRECTION_INVALID');
  PERFORM pg_temp.sc('counter', 'move dated outside the period', format(
    'public.rpc_record_stage_move_209(%L, %L, ''transfer'', %L, %L, %L, 10, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E'), pg_temp.st(1), pg_temp.st(2), pg_temp.p(4), pg_temp.p(3) + 3),
    'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD');
  v_mv := pg_temp.move('E', 'transfer', 1, 2, 4, 640, false);
  PERFORM pg_temp.sc('counter', 'recorder approves own move', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_mv), 'STAGE_COST_PERMISSION_DENIED: manufacturing.stage_moves.approve');
  PERFORM pg_temp.sc('checker', 'move approve', format('public.rpc_decide_stage_move_209(%L, %L, ''approve'', NULL)',
    '52090209-0000-0000-0000-0000000000a1', v_mv));
  -- Unbalanced: 640 received, 0 completed, 600 counted.
  v_cnt := pg_temp.count('E', 2, 4, 600, 0, 0);
  PERFORM pg_temp.calc('T1 unbalanced', 'E', 2, 4, 'STAGE_COST_UNITS_UNBALANCED: beginning 0 + received 640 <> completed 0 + ending WIP 600 + spoiled 0');
  PERFORM pg_temp.count('E', 2, 4, 640, 0, 0, v_cnt);
  v := pg_temp.calc('T1 receiver', 'E', 2, 4);
  v_c2 := (v->>'id')::uuid;
  PERFORM pg_temp.keep('E.c2', v_c2);
  PERFORM pg_temp.eq('T1 moved', (SELECT sum(total_cents) FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE receiving_calc_id = v_c2), 995555::numeric);
  PERFORM pg_temp.eq('T1 moved components', (SELECT string_agg((c->>'cents'), ',' ORDER BY o) FROM wardah_internal.mfg_stage_transfer_lines_209 l,
    jsonb_array_elements(l.components) WITH ORDINALITY t(c, o) WHERE l.receiving_calc_id = v_c2), '640000,142222,213333');
  PERFORM pg_temp.eq('T1 line source', (SELECT source_calc_id FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE receiving_calc_id = v_c2), pg_temp.id('E.c4'));
  PERFORM pg_temp.eq('T1 in receiver WIP', (v->'outputs'->>'ewip')::numeric, 995555::numeric);
  -- Held: what the layer keeps after the live lines (the next transfer draws from here).
  PERFORM pg_temp.eq('T1 held', (SELECT sum(y.amount_cents) FROM wardah_internal.mfg_stage_cost_layers_209 y WHERE y.calc_id = pg_temp.id('E.c4'))
                                - (SELECT sum(total_cents) FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE source_calc_id = pg_temp.id('E.c4')),
                     248889::numeric);
  PERFORM pg_temp.eq('T1 sources', (SELECT string_agg(kind, ',') FROM wardah_internal.mfg_stage_cost_calc_sources_209 WHERE calc_id = v_c2), 'transfer');
  -- Overdraw: a further 200 when 160 are left is refused (probe rolled back).
  BEGIN
    PERFORM pg_temp.move('E', 'transfer', 1, 2, 4, 200);
    PERFORM pg_temp.count('E', 2, 4, 840, 0, 0, pg_temp.id('none'));
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%STAGE_COST_COUNT_REPLACES_MISMATCH%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM pg_temp.move('E', 'transfer', 1, 2, 4, 200);
    PERFORM pg_temp.count('E', 2, 4, 840, 0, 0, (pg_temp.cur('E', 2, 4)).count_id);
    PERFORM pg_temp.calc('T1 overdraw', 'E', 2, 4, 'STAGE_COST_TRANSFER_EXCEEDS_COMPLETED');
    RAISE EXCEPTION 'SC209_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'SC209_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  -- Approve the receiver; stage 3 cannot draw from a stage that is not costed in the period chain yet.
  PERFORM pg_temp.approve('T1 receiver approve', v_c2);
  RAISE NOTICE 'SC209_T1_OK';
END
$t1$;

-- ---------------------------------------------------------------------
-- 4b. Review of #342 (Codex): two receivers drawing from one layer. Order CX: stage 1 in P(5) completes 4 units
-- costing 0.03 (3 cents); in P(4) stage 2 receives 2 units (A) and then stage 3 receives 1 unit (B), both from that
-- layer. A draws 2 cents, B draws 1 of the 1 cent left for 2 units. Validating A must replay A's draw (before B), not
-- redraw A after B (2 units of 3 with 2 cents = 1 cent), or A would read as changed while none of its inputs did.
-- ---------------------------------------------------------------------
DO $two_receivers$
DECLARE
  v jsonb;
  v_a uuid;
  v_b uuid;
  v_r uuid;
BEGIN
  PERFORM pg_temp.mo('CX', 1, '[[10,1,"WC-E1"],[20,2,"WC-M1"],[30,3,"WC-M3"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('CX', 1, 5);
  PERFORM pg_temp.wip('CX', 2, 4);
  PERFORM pg_temp.wip('CX', 3, 4);
  PERFORM pg_temp.move('CX', 'start', NULL, 1, 5, 4);
  v_r := pg_temp.rec('CX', 1, 5, 4, 0);
  PERFORM pg_temp.mv('CX', 1, 5, 'backflush', 4, 0.03, v_r);
  PERFORM pg_temp.count('CX', 1, 5, 0, 100, 100);
  v := pg_temp.calc('CX stage 1', 'CX', 1, 5);
  PERFORM pg_temp.eq('CX layer', (v->'outputs'->>'to')::numeric, 3::numeric);
  PERFORM pg_temp.approve('CX stage 1 approve', (v->>'id')::uuid);
  PERFORM pg_temp.move('CX', 'transfer', 1, 2, 4, 2);
  PERFORM pg_temp.move('CX', 'transfer', 1, 3, 4, 1);
  PERFORM pg_temp.count('CX', 2, 4, 2, 100, 100);
  PERFORM pg_temp.count('CX', 3, 4, 1, 100, 100);
  v := pg_temp.calc('CX receiver A', 'CX', 2, 4);
  v_a := (v->>'id')::uuid;
  PERFORM pg_temp.eq('CX A draws 2 cents', (SELECT sum(total_cents) FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE receiving_calc_id = v_a), 2::numeric);
  v := pg_temp.calc('CX receiver B', 'CX', 3, 4);
  v_b := (v->>'id')::uuid;
  PERFORM pg_temp.eq('CX B draws 1 cent', (SELECT sum(total_cents) FROM wardah_internal.mfg_stage_transfer_lines_209 WHERE receiving_calc_id = v_b), 1::numeric);
  PERFORM pg_temp.eq('CX A unchanged after B drew', pg_temp.gates(v_a), '');
  PERFORM pg_temp.eq('CX B gates', pg_temp.gates(v_b), '');
  PERFORM pg_temp.eq('CX A recalculation finds its inputs unchanged', (pg_temp.calc('CX A again', 'CX', 2, 4)->>'unchanged')::boolean, true);
  PERFORM pg_temp.approve('CX A approve', v_a);
  PERFORM pg_temp.approve('CX B approve', v_b);
  PERFORM pg_temp.eq('CX layer fully allocated', (SELECT sum(total_cents) FROM wardah_internal.mfg_stage_transfer_lines_209 l
                                                   JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = l.receiving_calc_id
                                                   WHERE c.mo_id = pg_temp.id('CX') AND c.state = 'approved'), 3::numeric);
  RAISE NOTICE 'SC209_TWO_RECEIVERS_OK';
END
$two_receivers$;

-- ---------------------------------------------------------------------
-- 5. M1/M2/M2b/M2c (D1, D2, D3, R1) on contract E4: 1,000 started, 900 completed, 60 spoiled, 40 in WIP (100% / 50%);
--    material 9,000.00, WC-M1 100 h + 100 h. Each order has its own BOM header (rule keys).
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.e4(p_k text, p_bom integer, p_n integer, p_completed numeric, p_spoiled numeric, p_ewip numeric,
                           p_scrap numeric DEFAULT 0) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.mo(p_k, p_bom, '[[10,1,"WC-M1"]]', jsonb_build_array(jsonb_build_array(10, 1, p_scrap)));
  PERFORM pg_temp.wip(p_k, 1, p_n);
  PERFORM pg_temp.move(p_k, 'start', NULL, 1, p_n, 1000);
  v_r := pg_temp.rec(p_k, 1, p_n, p_completed, p_spoiled);
  PERFORM pg_temp.mv(p_k, 1, p_n, 'backflush', p_completed + p_spoiled, 9000.00, v_r);
  PERFORM pg_temp.inp(p_k, 1, p_n, 'WC-M1', 'labor_hours', 100);
  PERFORM pg_temp.inp(p_k, 1, p_n, 'WC-M1', 'machine_hours', 100);
  PERFORM pg_temp.count(p_k, 1, p_n, p_ewip, 100, 50);
END
$fn$;
DO $m$
DECLARE
  v jsonb;
  v_c uuid;
BEGIN
  PERFORM pg_temp.e4('M', 3, 3, 900, 60, 40, 2);   -- the stage's film line has scrap_factor 2% (D1)
  PERFORM pg_temp.e4('M2B', 4, 3, 900, 60, 40);
  PERFORM pg_temp.e4('M2C', 5, 3, 960, 0, 40);
  -- M2 (D3): no rule at any level -> the draft saves with the split pending; approval refused.
  v := pg_temp.calc('M2 no rule', 'M', 1, 3);
  v_c := (v->>'id')::uuid;
  PERFORM pg_temp.eq('M2 state', v->>'outputs_state', 'pending_scrap_rule');
  PERFORM pg_temp.eq('M2 accounted', (v->'outputs'->>'accounted')::numeric, 1356000::numeric);
  PERFORM pg_temp.eq('M2 no layer', (SELECT count(*) FROM wardah_internal.mfg_stage_cost_layers_209 WHERE calc_id = v_c), 0::bigint);
  PERFORM pg_temp.eq('M2 no warning without a rule', v->'warnings', '[]'::jsonb);
  PERFORM pg_temp.approve('M2 approve', v_c, 'STAGE_COST_SCRAP_POLICY_UNSET');
  -- M2c: no spoiled units and no rule -> approvable.
  v := pg_temp.calc('M2c', 'M2C', 1, 3);
  PERFORM pg_temp.eq('M2c state', v->>'outputs_state', 'computed');
  PERFORM pg_temp.approve('M2c approve', (v->>'id')::uuid);
  -- Rules (R1, M201 settings guard): a member cannot; levels are validated; one version per (level, key, date).
  PERFORM pg_temp.sc('member', 'member sets a rule', format('public.rpc_set_scrap_rule_209(%L, ''company'', NULL, NULL, NULL, NULL, 3, 100, %L, ''x'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.p(12)), 'MANUFACTURING_SETTINGS_UPDATE_DENIED');
  PERFORM pg_temp.sc('admin', 'bom_stage without a stage', format('public.rpc_set_scrap_rule_209(%L, ''bom_stage'', %L, NULL, NULL, NULL, 3, 100, %L, ''x'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-000000000103', pg_temp.p(12)), 'STAGE_COST_SCRAP_RULE_KEY_INVALID');
  PERFORM pg_temp.sc('admin', 'rate above 100', format('public.rpc_set_scrap_rule_209(%L, ''company'', NULL, NULL, NULL, NULL, 101, 100, %L, ''x'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.p(12)), 'STAGE_COST_SCRAP_RULE_VALUE_INVALID');
  PERFORM pg_temp.sc('admin', 'company 3%', format('public.rpc_set_scrap_rule_209(%L, ''company'', NULL, NULL, NULL, NULL, 3, 100, %L, ''company default'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.p(12)));
  PERFORM pg_temp.sc('admin', 'company 3% same date', format('public.rpc_set_scrap_rule_209(%L, ''company'', NULL, NULL, NULL, NULL, 4, 100, %L, ''dup'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.p(12)), 'STAGE_COST_SCRAP_RULE_OVERLAP');
  PERFORM pg_temp.sc('admin', 'stage 2% (BOM-3)', format('public.rpc_set_scrap_rule_209(%L, ''bom_stage'', %L, %L, NULL, NULL, 2, 100, %L, ''film line'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-000000000103', pg_temp.st(1), pg_temp.p(12)));
  -- R1: a later version effective after the period end is not the rule of the period.
  PERFORM pg_temp.sc('admin', 'stage 5% after the period', format('public.rpc_set_scrap_rule_209(%L, ''bom_stage'', %L, %L, NULL, NULL, 5, 100, %L, ''later'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-000000000103', pg_temp.st(1), pg_temp.pend(3) + 1));
  PERFORM pg_temp.sc('admin', 'BOM-4 version 0%', format('public.rpc_set_scrap_rule_209(%L, ''bom_version'', %L, NULL, NULL, NULL, 0, 100, %L, ''explicit zero'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', '52090209-0000-0000-0000-000000000104', pg_temp.p(12)));
  -- The M2 draft is now stale through its inputs (a rule now applies): approval says so first.
  PERFORM pg_temp.eq('M2 gates after the rules', pg_temp.gates(v_c), 'STAGE_COST_DEPENDENCY_STALE | STAGE_COST_SCRAP_POLICY_UNSET');
  -- M1: the bom_stage rule (2%) applies whole; normal 18 = 2% x 900, abnormal 42; D1 warning; exact split.
  v := pg_temp.calc('M1', 'M', 1, 3);
  v_c := (v->>'id')::uuid;
  PERFORM pg_temp.eq('M1 units', format('%s/%s', trim_scale((v->'outputs'->'units'->>'normal')::numeric), trim_scale((v->'outputs'->'units'->>'abnormal')::numeric)), '18/42');
  PERFORM pg_temp.eq('M1 to', (v->'outputs'->>'to')::numeric, 1253351::numeric);
  PERFORM pg_temp.eq('M1 abnormal', (v->'outputs'->>'abnormal')::numeric, 57343::numeric);
  PERFORM pg_temp.eq('M1 ewip', (v->'outputs'->>'ewip')::numeric, 45306::numeric);
  PERFORM pg_temp.eq('M1 conversion split', pg_temp.split(v_c, 'conversion'),
                     'labor:177980/8143/3877 LABOR_OH:71192/3257/1551 MACHINE_OH:177979/8143/3878');
  PERFORM pg_temp.eq('M1 material split', pg_temp.split(v_c, 'material'), 'material:826200/37800/36000');
  PERFORM pg_temp.eq('M1 warning (D1)', v->'warnings', '["STAGE_COST_LOSS_BOUNDARY_REVIEW"]'::jsonb);
  PERFORM pg_temp.eq('M1 rule (R1)', (SELECT r.level || '/' || trim_scale(r.rate_pct)::text || '/v' || c.scrap_rule_version
                                       FROM wardah_internal.mfg_stage_cost_calcs_209 c JOIN wardah_internal.mfg_scrap_rules_209 r ON r.id = c.scrap_rule_id
                                       WHERE c.id = v_c), 'bom_stage/2/v1');
  PERFORM pg_temp.eq('M1 gates', pg_temp.gates(v_c), '');
  PERFORM pg_temp.approve('M1 approve', v_c);
  -- M2b: an explicit 0% rule -> all 60 abnormal; approvable.
  v := pg_temp.calc('M2b', 'M2B', 1, 3);
  PERFORM pg_temp.eq('M2b', format('%s/%s/%s/%s', trim_scale((v->'outputs'->'units'->>'abnormal')::numeric), v->'outputs'->>'to',
                                   v->'outputs'->>'abnormal', v->'outputs'->>'ewip'), '60/1228776/81918/45306');
  PERFORM pg_temp.eq('M2b no warning', v->'warnings', '[]'::jsonb);
  PERFORM pg_temp.approve('M2b approve', (v->>'id')::uuid);
  RAISE NOTICE 'SC209_M1_M2_OK';
END
$m$;

-- ---------------------------------------------------------------------
-- 6. A1 / M3 / M3b / A4 (D4, R2, R4, R5).
-- ---------------------------------------------------------------------
DO $d4$
DECLARE
  v jsonb;
  v_c uuid;
  v_var uuid;
  v_reason uuid;
  v_r uuid;
  v_m uuid;
BEGIN
  -- A4: a missing count refuses; an explicit zero count with 0.01 SAR of labor (WC-D4, 1 h) is a pending variance.
  PERFORM pg_temp.mo('A1', 6, '[[10,1,"WC-D4"]]');
  PERFORM pg_temp.wip('A1', 1, 2);
  PERFORM pg_temp.inp('A1', 1, 2, 'WC-D4', 'labor_hours', 1);
  PERFORM pg_temp.calc('A4 no count', 'A1', 1, 2, 'STAGE_COST_PERIOD_COUNT_MISSING', 'both');
  PERFORM pg_temp.count('A1', 1, 2, 0, 0, 0);
  v := pg_temp.calc('A1 save draft', 'A1', 1, 2, 'OK', 'both');
  v_c := (v->>'id')::uuid;
  PERFORM pg_temp.eq('A1 variance', v->'variances'->0->>'amount_cents' || '/' || (v->'variances'->0->>'category') || '/' || (v->'variances'->0->>'state'),
                     '1/conversion/pending');
  PERFORM pg_temp.eq('A1 accounted with variance', (v->'outputs'->>'accounted_with_variances')::numeric, 1::numeric);
  PERFORM pg_temp.eq('A1 step 0', pg_temp.gates(v_c),
    'STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED | STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED: conversion | STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED: conversion');
  v_var := (v->'variances'->0->>'id')::uuid;
  -- Step 1: map the production-variance account (as M200 would: owner fixture).
  INSERT INTO public.gl_event_mappings (org_id, event_code, work_center_code, debit_account_code, credit_account_code, description)
  VALUES ('52090209-0000-0000-0000-0000000000a1', 'MFG_PERIOD_VARIANCE', NULL, '5901', '1401', 'SC209 period variance');
  PERFORM pg_temp.eq('A1 step 1', pg_temp.gates(v_c),
    'STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED: conversion | STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED: conversion');
  -- Step 2 (R5): the list is empty when applied, so classification needs a reason the org adds; org admin lacks the explicit grant.
  PERFORM pg_temp.sc('pvc', 'A1 classify with no list', format('public.rpc_classify_stage_period_variance_209(%L, %L, %L, ''late labor'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var, gen_random_uuid()), 'STAGE_COST_VARIANCE_REASON_NOT_FOUND');
  PERFORM pg_temp.sc('pvc', 'pvc adds a reason', format('public.rpc_add_stage_period_variance_reason_209(%L, ''X'', ''x'')',
    '52090209-0000-0000-0000-0000000000a1'), 'MANUFACTURING_SETTINGS_UPDATE_DENIED');
  v_reason := (pg_temp.sc('admin', 'admin adds a reason', format('public.rpc_add_stage_period_variance_reason_209(%L, ''TEST-LATE-LABOR'', ''Late labor'')',
    '52090209-0000-0000-0000-0000000000a1'))->>'id')::uuid;
  PERFORM pg_temp.sc('admin', 'A1 org admin classifies', format('public.rpc_classify_stage_period_variance_209(%L, %L, %L, ''late labor'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var, v_reason), 'STAGE_COST_EXPLICIT_GRANT_REQUIRED: manufacturing.period_variances.classify');
  PERFORM pg_temp.sc('pvc', 'A1 classify without a reason text', format('public.rpc_classify_stage_period_variance_209(%L, %L, %L, ''  '', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var, v_reason), 'STAGE_COST_REASON_REQUIRED');
  PERFORM pg_temp.sc('pva', 'A1 approve before classification', format('public.rpc_approve_stage_period_variance_209(%L, %L, 0.01, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var), 'STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED: conversion');
  PERFORM pg_temp.sc('pvc', 'A1 classify', format('public.rpc_classify_stage_period_variance_209(%L, %L, %L, ''labor booked after the order was emptied'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var, v_reason));
  PERFORM pg_temp.eq('A1 step 2', pg_temp.gates(v_c), 'STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED: conversion');
  -- Step 3 (R4): never the drafter; bound to the amount; then approved explicitly.
  PERFORM pg_temp.sc('both', 'A1 drafter approves the variance', format('public.rpc_approve_stage_period_variance_209(%L, %L, 0.01, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var), 'STAGE_COST_SELF_APPROVAL_DENIED');
  PERFORM pg_temp.sc('admin', 'A1 org admin approves the variance', format('public.rpc_approve_stage_period_variance_209(%L, %L, 0.01, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var), 'STAGE_COST_EXPLICIT_GRANT_REQUIRED: manufacturing.period_variances.approve');
  PERFORM pg_temp.sc('pva', 'A1 approve another amount', format('public.rpc_approve_stage_period_variance_209(%L, %L, 0.02, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var), 'STAGE_COST_PERIOD_VARIANCE_AMOUNT_CHANGED: 0.01');
  PERFORM pg_temp.sc('pva', 'A1 approve the variance', format('public.rpc_approve_stage_period_variance_209(%L, %L, 0.01, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', v_var));
  PERFORM pg_temp.eq('A1 step 3', pg_temp.gates(v_c), '');
  PERFORM pg_temp.approve('A1 drafter approves the calculation', v_c, 'STAGE_COST_SELF_APPROVAL_DENIED', 'both');
  -- R4: the same person approves the variance and the calculation; each approval is its own row.
  PERFORM pg_temp.approve('A1 approve', v_c, 'OK', 'pva');
  PERFORM pg_temp.eq('A1 two approval rows', (SELECT a.approved_by = c.approved_by FROM wardah_internal.mfg_stage_period_variance_approvals_209 a
                                                JOIN wardah_internal.mfg_stage_period_variances_209 x ON x.id = a.variance_id
                                                JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = x.calc_id WHERE a.variance_id = v_var), true);
  -- A1z: zero cost, zero units -> no variance.
  PERFORM pg_temp.mo('A1Z', 6, '[[10,1,"WC-D4"]]');
  PERFORM pg_temp.wip('A1Z', 1, 2);
  PERFORM pg_temp.count('A1Z', 1, 2, 0, 0, 0);
  v := pg_temp.calc('A1z', 'A1Z', 1, 2);
  PERFORM pg_temp.eq('A1z no variance', v->'variances', '[]'::jsonb);
  PERFORM pg_temp.eq('A1z gates', v->'gates', '[]'::jsonb);

  -- M3: no units, 500.00 of labor (WC-M3, 100 h) -> one conversion variance of 50,000 halalas.
  PERFORM pg_temp.mo('M3', 7, '[[10,1,"WC-M3"]]');
  PERFORM pg_temp.wip('M3', 1, 2);
  PERFORM pg_temp.inp('M3', 1, 2, 'WC-M3', 'labor_hours', 100);
  PERFORM pg_temp.count('M3', 1, 2, 0, 0, 0);
  v := pg_temp.calc('M3', 'M3', 1, 2);
  PERFORM pg_temp.eq('M3 variance', (SELECT string_agg(x->>'category' || '=' || (x->>'amount_cents'), ',') FROM jsonb_array_elements(v->'variances') x),
                     'conversion=50000');
  -- M3b: 100 units all in WIP at 0% conversion; material 300.00, labor 40.00 (8 h) -> conversion is the only variance.
  -- (The issue is carried by a record of the order's stage 2: stage 1 itself completes nothing.)
  PERFORM pg_temp.mo('M3B', 8, '[[10,1,"WC-M3"],[20,2,"WC-M3"]]');
  PERFORM pg_temp.wip('M3B', 1, 2);
  PERFORM pg_temp.move('M3B', 'start', NULL, 1, 2, 100);
  v_r := pg_temp.rec('M3B', 2, 2, 1, 0);
  PERFORM pg_temp.mv('M3B', 1, 2, 'backflush', 30, 300.00, v_r);
  PERFORM pg_temp.inp('M3B', 1, 2, 'WC-M3', 'labor_hours', 8);
  PERFORM pg_temp.count('M3B', 1, 2, 100, 100, 0);
  v := pg_temp.calc('M3b', 'M3B', 1, 2);
  PERFORM pg_temp.eq('M3b variance', (SELECT string_agg(x->>'category' || '=' || (x->>'amount_cents'), ',') FROM jsonb_array_elements(v->'variances') x),
                     'conversion=4000');
  PERFORM pg_temp.eq('M3b outputs', format('%s/%s/%s', v->'outputs'->>'to', v->'outputs'->>'abnormal', v->'outputs'->>'ewip'), '0/0/30000');

  -- A4 negative (D4 sign): a negative category cost cannot be stored (stage_wip_log.cost_material >= 0, 206 quantities
  -- > 0); a material ledger that does not match its WIP log is refused, and the computation refuses a negative
  -- category (the reference's -0.01 SAR of labor) rather than turning it into a variance.
  PERFORM pg_temp.mo('NEG', 9, '[[10,1,"WC-M3"]]');
  PERFORM pg_temp.wip('NEG', 1, 2);
  PERFORM pg_temp.count('NEG', 1, 2, 0, 0, 0);
  v_r := pg_temp.rec('NEG', 1, 2, 1, 0);
  PERFORM pg_temp.move('NEG', 'start', NULL, 1, 2, 1);
  v_m := pg_temp.mv('NEG', 1, 2, 'backflush', 1, 5.00, v_r);
  PERFORM pg_temp.mv('NEG', 1, 2, 'backflush_reversal', 1, 5.01, v_r, v_m, false);
  PERFORM pg_temp.calc('A4 ledger / WIP mismatch', 'NEG', 1, 2, 'STAGE_COST_MATERIAL_MISMATCH: movements -0.010000 / WIP log 5.000000');
  BEGIN
    PERFORM wardah_internal.mfg_sc_compute_209(jsonb_build_object(
      'stage_id', pg_temp.st(1), 'stage_seq', 10, 'units', jsonb_build_object('bwip', 0, 'received', 0, 'completed', 0, 'ewip', 0, 'spoiled', 0),
      'count', jsonb_build_object('material_pct', 0, 'conversion_pct', 0), 'material', jsonb_build_object('cents', 0),
      'loads', jsonb_build_array(jsonb_build_object('labor', -1, 'pools', '{}'::jsonb)), 'transfer_lines', '[]'::jsonb));
    RAISE EXCEPTION 'SC209_NEGATIVE_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'STAGE_COST_NEGATIVE_COST: conversion' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'SC209_D4_OK';
END
$d4$;

-- ---------------------------------------------------------------------
-- 7. A3 / A3b / A3c: C7 at the end of each period, by the classification path bound to key + period + pair.
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.c7(p_mo text, p_n integer) RETURNS text LANGUAGE sql AS $fn$
  SELECT string_agg(format('%s/%s:%s', trim_scale(x.expected), trim_scale(x.net), x.state), ',')
  FROM wardah_internal.mfg_sc_issue_period_209('52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), pg_temp.p(p_n)) x $fn$;
CREATE FUNCTION pg_temp.c7_classify(p_label text, p_user text, p_mo text, p_n integer, p_exp numeric, p_net numeric,
                                    p_expect text DEFAULT 'OK') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.sc(p_user, p_label, format(
    'public.rpc_classify_issue_variance_period_209(%L, %L, %L, %L, %L, %s, %s, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), '52090209-0000-0000-0000-0000000002f1', pg_temp.p(p_n),
    p_exp, p_net, current_setting('sc.surplus')), p_expect) $fn$;
DO $a3$
DECLARE
  v_rn uuid;
  v_rd uuid;
  v_m uuid;
BEGIN
  -- A3, key 1: records N 40, D 10; movements N 40, D 15 -> N none, D unclassified (a December variance is December's).
  PERFORM pg_temp.mo('A3K1', 1, '[[10,1,"WC-M3"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('A3K1', 1, 3);
  PERFORM pg_temp.wip('A3K1', 1, 2);
  v_rn := pg_temp.rec('A3K1', 1, 3, 40, 0);
  v_rd := pg_temp.rec('A3K1', 1, 2, 10, 0);
  PERFORM pg_temp.mv('A3K1', 1, 3, 'backflush', 40, 40, v_rn);
  PERFORM pg_temp.mv('A3K1', 1, 2, 'backflush', 15, 15, v_rd);
  PERFORM pg_temp.eq('A3 k1 N', pg_temp.c7('A3K1', 3), '40/40:none');
  PERFORM pg_temp.eq('A3 k1 D', pg_temp.c7('A3K1', 2), '50/55:unclassified');
  -- A3, key 2 / A3b: N 43, D 12; an M207 classification (no period) of (50, 55) classifies December only.
  PERFORM pg_temp.mo('A3K2', 1, '[[10,1,"WC-M3"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('A3K2', 1, 3);
  PERFORM pg_temp.wip('A3K2', 1, 2);
  v_rn := pg_temp.rec('A3K2', 1, 3, 40, 0);
  v_rd := pg_temp.rec('A3K2', 1, 2, 10, 0);
  PERFORM pg_temp.mv('A3K2', 1, 3, 'backflush', 43, 43, v_rn);
  PERFORM pg_temp.mv('A3K2', 1, 2, 'backflush', 12, 12, v_rd);
  PERFORM pg_temp.eq('A3b before N', pg_temp.c7('A3K2', 3), '40/43:unclassified');
  PERFORM pg_temp.eq('A3b before D', pg_temp.c7('A3K2', 2), '50/55:unclassified');
  PERFORM pg_temp.c7_classify('A3b admin without explicit grant', 'admin', 'A3K2', 3, 40, 43, 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.c7_classify('A3b stale reviewed pair', 'mvc', 'A3K2', 3, 40, 42, 'STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED: 40/43');
  PERFORM pg_temp.c7_classify('A3b classify N', 'mvc', 'A3K2', 3, 40, 43);
  PERFORM pg_temp.eq('A3b after N', pg_temp.c7('A3K2', 3) || ' ' || pg_temp.c7('A3K2', 2), '40/43:classified 50/55:unclassified');
  INSERT INTO wardah_internal.mfg_issue_variance_classifications_207 (org_id, key_id, expected_qty, net_qty, reason_id, classified_by, idempotency_key)
  VALUES ('52090209-0000-0000-0000-0000000000a1',
          wardah_internal.mfg_issue_key_id_207(pg_temp.id('A3K2'), pg_temp.st(1), '52090209-0000-0000-0000-0000000002f1'),
          50, 55, current_setting('sc.surplus')::uuid, pg_temp.uid('mvc'), gen_random_uuid());
  PERFORM pg_temp.eq('A3 nov kept / dec by M207', pg_temp.c7('A3K2', 3) || ' ' || pg_temp.c7('A3K2', 2), '40/43:classified 50/55:classified');
  -- A later approved change moves November to (40, 44): both periods are unclassified again.
  PERFORM pg_temp.mv('A3K2', 1, 3, 'backflush', 1, 1, v_rn);
  PERFORM pg_temp.eq('A3b N becomes 40/44', pg_temp.c7('A3K2', 3) || ' ' || pg_temp.c7('A3K2', 2), '40/44:unclassified 50/56:unclassified');
  PERFORM pg_temp.c7_classify('A3b no variance', 'mvc', 'A3K1', 3, 40, 40, 'MFG_VARIANCE_NONE');
  -- A3c: the same pair (40, 43) stands at the end of N and D; classifying N does not classify D.
  PERFORM pg_temp.mo('A3C', 1, '[[10,1,"WC-M3"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('A3C', 1, 3);
  PERFORM pg_temp.wip('A3C', 1, 2);
  v_rn := pg_temp.rec('A3C', 1, 3, 40, 0);
  PERFORM pg_temp.mv('A3C', 1, 3, 'backflush', 43, 43, v_rn);
  v_m := pg_temp.mv('A3C', 1, 2, 'backflush', 2, 2, v_rn);
  PERFORM pg_temp.mv('A3C', 1, 2, 'backflush_reversal', 2, 2, v_rn, v_m);
  PERFORM pg_temp.eq('A3c before', pg_temp.c7('A3C', 3) || ' ' || pg_temp.c7('A3C', 2), '40/43:unclassified 40/43:unclassified');
  PERFORM pg_temp.c7_classify('A3c classify N', 'mvc', 'A3C', 3, 40, 43);
  PERFORM pg_temp.eq('A3c after', pg_temp.c7('A3C', 3) || ' ' || pg_temp.c7('A3C', 2), '40/43:classified 40/43:unclassified');
  RAISE NOTICE 'SC209_A3_OK';
END
$a3$;

-- ---------------------------------------------------------------------
-- 8. Contract §10 (posted) and group E (late entries): fail-closed.
-- ---------------------------------------------------------------------
DO $ledger$
DECLARE
  v_c uuid;
BEGIN
  -- #230 would post; the transition is simulated as the owner. A posted receiver blocks a recalculation of its source.
  UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET state = 'posted' WHERE id = pg_temp.id('E.c2');
  BEGIN
    UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET outputs = '{}'::jsonb WHERE id = pg_temp.id('E.c2');
    RAISE EXCEPTION 'SC209_CALC_NOT_IMMUTABLE';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'STAGE_COST_HISTORY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.count('E', 1, 4, 200, 100, 50, (pg_temp.cur('E', 1, 4)).count_id);
  PERFORM pg_temp.calc('downstream posted', 'E', 1, 4, 'STAGE_COST_DOWNSTREAM_POSTED');
  PERFORM pg_temp.count('E', 2, 4, 640, 0, 0, (pg_temp.cur('E', 2, 4)).count_id);
  PERFORM pg_temp.calc('already posted', 'E', 2, 4, 'STAGE_COST_ALREADY_POSTED');
  -- Group E: an entry approved after the period's calculation was approved has no decided period: refused, not placed.
  PERFORM pg_temp.inp('M', 1, 3, 'WC-M1', 'labor_hours', 1, now() + interval '1 minute');
  PERFORM pg_temp.calc('late after approval', 'M', 1, 3, 'STAGE_COST_LATE_PERIOD_UNDECIDED');
  v_c := (pg_temp.cur('M', 1, 3)).id;
  PERFORM pg_temp.eq('late keeps the approved version', (SELECT state FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_c), 'approved');
  -- Group E: an entry recorded on a closed order.
  PERFORM pg_temp.rec('M2C', 1, 3, 1, 0, now() - interval '1 day', true);
  PERFORM pg_temp.calc('late after close', 'M2C', 1, 3, 'STAGE_COST_LATE_PERIOD_UNDECIDED');
  RAISE NOTICE 'SC209_LEDGER_GROUP_E_OK';
END
$ledger$;

-- The read RPC: member without a read key is refused; the calculator reads, with live gates on drafts only.
DO $read$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.sc('member', 'member reads', format('public.rpc_get_stage_cost_209(%L, %L)', '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E')),
                     'STAGE_COST_PERMISSION_DENIED');
  v := pg_temp.sc('calc', 'calc reads', format('public.rpc_get_stage_cost_209(%L, %L)', '52090209-0000-0000-0000-0000000000a1', pg_temp.id('E')));
  PERFORM pg_temp.eq('read: versions of E', jsonb_array_length(v->'calculations'), 5);
  PERFORM pg_temp.eq('read: no inputs or keys leak', (SELECT bool_or(c ? 'inputs' OR c ? 'idempotency_key') FROM jsonb_array_elements(v->'calculations') c), false);
  PERFORM pg_temp.sc('pvc', 'explicit-key holder reads', format('public.rpc_get_stage_cost_209(%L, %L)', '52090209-0000-0000-0000-0000000000a1', pg_temp.id('A1')));
  RAISE NOTICE 'SC209_READ_OK';
END
$read$;

-- ---------------------------------------------------------------------
-- 9. R6: 209 never wrote stage_wip_log or stage_costs; history is append-only.
-- ---------------------------------------------------------------------
DO $r6$
BEGIN
  -- (order NEG keeps its deliberate ledger / WIP mismatch of section 6)
  IF EXISTS (SELECT 1 FROM public.stage_wip_log w WHERE w.org_id = '52090209-0000-0000-0000-0000000000a1' AND w.mo_id <> pg_temp.id('NEG')
             AND (w.cost_labor <> 0 OR w.cost_overhead <> 0 OR w.cost_transferred_in <> 0 OR COALESCE(w.is_closed, false)
                  OR w.cost_material <> (SELECT COALESCE(sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.value ELSE -m.value END), 0)
                                         FROM wardah_internal.mfg_issue_movements_207 m WHERE m.stage_wip_log_id = w.id))) THEN
    RAISE EXCEPTION 'SC209_R6_WIP_LOG_WRITTEN';
  END IF;
  IF to_regclass('public.stage_costs') IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.stage_costs WHERE org_id = '52090209-0000-0000-0000-0000000000a1') THEN
    RAISE EXCEPTION 'SC209_R6_STAGE_COSTS_WRITTEN';
  END IF;
  BEGIN
    DELETE FROM wardah_internal.mfg_stage_period_counts_209 WHERE org_id = '52090209-0000-0000-0000-0000000000a1';
    RAISE EXCEPTION 'SC209_COUNT_DELETED';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'STAGE_COST_HISTORY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE wardah_internal.mfg_stage_period_variance_approvals_209 SET amount_cents = 0;
    RAISE EXCEPTION 'SC209_APPROVAL_CHANGED';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'STAGE_COST_HISTORY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE wardah_internal.mfg_stage_cost_calc_requests_209 SET created_new = NOT created_new;
    RAISE EXCEPTION 'SC209_REQUEST_CHANGED';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'STAGE_COST_HISTORY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'SC209_R6_HISTORY_OK';
END
$r6$;

SELECT 'SC209_ACCEPTANCE_PASS' AS result;
ROLLBACK;
