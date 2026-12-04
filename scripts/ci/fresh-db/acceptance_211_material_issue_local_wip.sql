-- Acceptance for Migration 211 on a fresh database through 211 (design docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_DESIGN.md,
-- runbook docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_RUNBOOK.md). Fixtures: acceptance_211_fixtures.sql (the local date of
-- organization A always differs from the UTC date at the time of the run). Everything is rolled back at the end.
--
-- 1. Local date (OPEN-208-1): on order A, with a one-day log for the UTC date (WU) and one for the local date (WL):
--    the issue screen, the manual issue, its 207 capture row, the automatic issue and a return all use WL; the
--    session TimeZone changes nothing; using an existing log needs no stage_costs.create.
-- 2. Auto-open (OPEN-208-3, owner decisions Q1 and Q1-b): the current local month's log is opened by the manual (B) and
--    the automatic (C) first issue of the month, once, audited once, in the issuing transaction (a failed issue rolls
--    it back), and only by a user holding manufacturing.stage_costs.create; never for the first log of a stage (D),
--    a month with a closed log (E) or an inactive stage (F). The issue screen shows the stage with opens_period.
-- 3. Month bounds (Q2) and open_stage_wip: a new log must be one whole calendar month (owner and client inserts);
--    open_stage_wip requires the local date, not the UTC date.
-- 4. No calendar (Q3): organization N is refused on the issue screen, the manual issue and open_stage_wip.
-- 5. Catalog: the replaced bodies, their date sources, ACLs, internal helpers and the trigger.
\set ON_ERROR_STOP on

DO $red$
BEGIN
  IF to_regprocedure('wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'AP211_NOT_APPLIED: wardah_internal.mfg_wip_open_current_211 is missing';
  END IF;
END
$red$;

BEGIN;
\o /dev/null
\ir acceptance_211_fixtures.sql
\o

CREATE TEMP TABLE ap_users (k text PRIMARY KEY, id uuid);
INSERT INTO ap_users VALUES
  ('planner',   '52110211-0000-0000-0000-000000000a01'), ('snapappr', '52110211-0000-0000-0000-000000000a02'),
  ('recorder',  '52110211-0000-0000-0000-000000000a03'), ('approver', '52110211-0000-0000-0000-000000000a04'),
  ('approver2', '52110211-0000-0000-0000-000000000a05'), ('issuer',   '52110211-0000-0000-0000-000000000a06'),
  ('issuer2',   '52110211-0000-0000-0000-000000000a07'), ('settings', '52110211-0000-0000-0000-000000000a08'),
  ('setup',     '52110211-0000-0000-0000-000000000a09');
GRANT SELECT ON ap_users TO authenticated;
CREATE TEMP TABLE ap_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT ON ap_ids TO authenticated;

-- Runs p_call as p_user and requires p_expected ('OK' or a fragment of the error). A refused call leaves no trace.
CREATE FUNCTION pg_temp.pr(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb;
BEGIN
  SELECT COALESCE((SELECT id::text FROM ap_users WHERE k = p_user), '') INTO v_uid;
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
    RAISE EXCEPTION 'AP211_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.mo(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM fx_mo WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.org(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT org FROM fx_mo WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'AP211_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.cost(p_wip uuid) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(cost_material, 0) FROM public.stage_wip_log WHERE id = p_wip $fn$;
CREATE FUNCTION pg_temp.logs(p_mo text) RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.stage_wip_log WHERE mo_id = pg_temp.mo(p_mo) $fn$;
CREATE FUNCTION pg_temp.audits(p_mo text) RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.audit_logs WHERE action = 'manufacturing.stage_wip.auto_open'
     AND new_data->>'mo_id' = pg_temp.mo(p_mo)::text $fn$;
CREATE FUNCTION pg_temp.sle() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.stock_ledger_entries
  WHERE org_id IN ('52110211-0000-0000-0000-0000000000a1', '52110211-0000-0000-0000-0000000000a3') $fn$;
-- A manual issue (M192) of p_qty kg of the film on order p_mo, stage p_stage (default E1 of the order's organization).
CREATE FUNCTION pg_temp.issue(p_user text, p_label text, p_mo text, p_qty numeric, p_expected text DEFAULT 'OK',
                              p_stage uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.pr(p_user, p_label, format(
    'public.rpc_consume_material_event(%L, %L, gen_random_uuid(), jsonb_build_array(jsonb_build_object(''item_id'', %L, ''reservation_id'', %L, ''warehouse_id'', %L, ''work_order_id'', %L, ''uom_id'', %L, ''quantity'', %s, ''consumption_type'', ''MANUAL'')))',
    pg_temp.mo(p_mo),
    COALESCE(p_stage, CASE WHEN p_mo = 'N' THEN '52110211-0000-0000-0000-0000000000e9' ELSE '52110211-0000-0000-0000-0000000000e1' END::uuid),
    r.product_id, r.id,
    CASE WHEN p_mo = 'N' THEN '52110211-0000-0000-0000-0000000000f3' ELSE '52110211-0000-0000-0000-0000000000f1' END,
    ('52110211-0000-0000-0000-0000000004' || substr(pg_temp.mo(p_mo)::text, 35, 2))::uuid,
    (SELECT base_uom_id FROM public.products WHERE id = r.product_id), p_qty), p_expected)
  FROM public.material_reservations r WHERE r.mo_id = pg_temp.mo(p_mo) $fn$;
CREATE FUNCTION pg_temp.context(p_user text, p_label text, p_mo text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE sql AS $fn$
  SELECT pg_temp.pr(p_user, p_label, format('public.rpc_get_material_issue_context(%L)', pg_temp.mo(p_mo)), p_expected) $fn$;
-- A submitted production record of p_good on order p_mo (operation 10), kept as p_k.
CREATE FUNCTION pg_temp.record(p_k text, p_mo text, p_good numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.pr('recorder', p_k || ' record', format(
    'public.rpc_record_production_206(%L, %L, 10, %L, %s, 0, now() - interval ''2 minutes'', now() - interval ''1 minute'', %L, gen_random_uuid())',
    pg_temp.org(p_mo), pg_temp.mo(p_mo), ('52110211-0000-0000-0000-0000000004' || substr(pg_temp.mo(p_mo)::text, 35, 2))::uuid, p_good, p_k));
  INSERT INTO ap_ids VALUES (p_k, (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', p_k || ' submit', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)', pg_temp.org(p_mo), v->>'id'));
END
$fn$;
CREATE FUNCTION pg_temp.approve(p_user text, p_k text, p_mo text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE sql AS $fn$
  SELECT pg_temp.pr(p_user, p_k || ' approve', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''approve'', ''shift sheet'')',
    pg_temp.org(p_mo), (SELECT id FROM ap_ids WHERE k = p_k)), p_expected) $fn$;
CREATE FUNCTION pg_temp.setup(p_user text, p_label text, p_org uuid, p_mo text, p_stage uuid, p_start date, p_end date,
                              p_expected text DEFAULT 'OK', p_event uuid DEFAULT gen_random_uuid()) RETURNS jsonb
LANGUAGE sql AS $fn$
  SELECT pg_temp.pr(p_user, p_label, format(
    'public.rpc_manage_material_issue_setup(%L, %L, jsonb_build_object(''operation'', ''open_stage_wip'', ''mo_id'', %L, ''stage_id'', %L, ''period_start'', %L, ''period_end'', %L), %L)',
    p_org, p_event, pg_temp.mo(p_mo), p_stage, p_start, p_end, (SELECT id FROM ap_users WHERE k = p_user)), p_expected) $fn$;

-- ---------------------------------------------------------------------
-- 1. The organization's local date (order A: WU holds the UTC date only, WL the local date only).
-- ---------------------------------------------------------------------
DO $local$
DECLARE
  WU uuid := '52110211-0000-0000-0000-0000000006a1';
  WL uuid := '52110211-0000-0000-0000-0000000006a2';
  v jsonb; v_mc uuid; v_c numeric; v_unit numeric;
BEGIN
  -- 1a. The issue screen lists E1 once, on its local-date log (not a log to open).
  v := pg_temp.context('issuer2', '1a context', 'A');
  IF jsonb_array_length(v->'stages') <> 1 OR v->'stages'->0->>'id' <> '52110211-0000-0000-0000-0000000000e1'
     OR (v->'stages'->0->>'opens_period')::boolean THEN
    RAISE EXCEPTION 'AP211_1A_CONTEXT: %', v->'stages';
  END IF;
  -- 1b. A manual issue by a user without stage_costs.create charges WL; the 207 capture row names WL.
  v := pg_temp.issue('issuer2', '1b manual', 'A', 4);
  v_mc := (v->'consumption_ids'->>0)::uuid;
  IF (v->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN
    RAISE EXCEPTION 'AP211_1B_MANUAL_LOG: charged % (UTC log %, local log %)', v->>'stage_wip_log_id', WU, WL;
  END IF;
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id = v_mc AND kind = 'manual')
     IS DISTINCT FROM WL THEN
    RAISE EXCEPTION 'AP211_1B_CAPTURE_ROW';
  END IF;
  PERFORM pg_temp.eq('1b local log charged', pg_temp.cost(WL), (v->>'material_cost_posted')::numeric);
  PERFORM pg_temp.eq('1b UTC log untouched', pg_temp.cost(WU), 0);
  PERFORM pg_temp.eq('1b no log opened', pg_temp.audits('A'), 0);
  RAISE NOTICE 'AP211_1B_MANUAL_LOCAL_LOG_OK';
  -- 1c. The automatic issue (approver without stage_costs.create) charges the same log.
  PERFORM pg_temp.record('RA', 'A', 100);
  v := pg_temp.approve('approver2', 'RA', 'A');
  IF (v->'backflush'->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN
    RAISE EXCEPTION 'AP211_1C_AUTOMATIC_LOG: %', v->'backflush';
  END IF;
  RAISE NOTICE 'AP211_1C_MANUAL_AND_AUTOMATIC_SAME_LOG_OK';
  -- 1d. The session TimeZone moves CURRENT_DATE, not the manual issue's log.
  PERFORM set_config('TimeZone', 'Pacific/Kiritimati', true);
  v := pg_temp.issue('issuer2', '1d manual +14', 'A', 1);
  IF (v->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN RAISE EXCEPTION 'AP211_1D_SESSION_TZ_PLUS14'; END IF;
  PERFORM set_config('TimeZone', 'Etc/GMT+12', true);
  v := pg_temp.issue('issuer2', '1d manual -12', 'A', 1);
  IF (v->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN RAISE EXCEPTION 'AP211_1D_SESSION_TZ_MINUS12'; END IF;
  PERFORM set_config('TimeZone', 'UTC', true);
  RAISE NOTICE 'AP211_1D_SESSION_TIMEZONE_INDEPENDENT_OK';
  -- 1e. A return of the 1b issue credits WL.
  v_unit := (SELECT total_cost / consumed_quantity FROM public.material_consumption WHERE id = v_mc);
  v_c := pg_temp.cost(WL);
  v := pg_temp.pr('issuer', '1e return', format('public.rpc_return_material_issue_207(%L, %L, 2, ''left over'', gen_random_uuid())',
    pg_temp.org('A'), v_mc));
  IF (v->>'stage_wip_log_id')::uuid IS DISTINCT FROM WL THEN RAISE EXCEPTION 'AP211_1E_RETURN_LOG: %', v; END IF;
  PERFORM pg_temp.eq('1e local log credited', pg_temp.cost(WL), v_c - 2 * v_unit);
  PERFORM pg_temp.eq('1e UTC log untouched', pg_temp.cost(WU), 0);
  RAISE NOTICE 'AP211_1E_RETURN_LOCAL_LOG_OK';
END
$local$;

-- ---------------------------------------------------------------------
-- 2. Auto-open of the current local month's log.
-- ---------------------------------------------------------------------
DO $open$
DECLARE
  MS date := current_setting('f.ms')::date;
  ME date := (current_setting('f.ms')::date + interval '1 month' - interval '1 day')::date;
  v jsonb; v_log uuid; v_sle bigint; v_mc uuid; w record; a record;
BEGIN
  -- 2a. The issue screen: B's stage is offered to open; D (no log), E (closed month), F (inactive stage) offer none.
  v := pg_temp.context('issuer2', '2a context B', 'B');
  IF jsonb_array_length(v->'stages') <> 1 OR NOT (v->'stages'->0->>'opens_period')::boolean THEN
    RAISE EXCEPTION 'AP211_2A_CONTEXT_B: %', v->'stages';
  END IF;
  FOR a IN SELECT unnest(ARRAY['D', 'E', 'F']) AS k LOOP
    v := pg_temp.context('issuer2', '2a context ' || a.k, a.k);
    IF jsonb_array_length(v->'stages') <> 0 THEN RAISE EXCEPTION 'AP211_2A_CONTEXT_%: %', a.k, v->'stages'; END IF;
  END LOOP;
  RAISE NOTICE 'AP211_2A_CONTEXT_OPENS_PERIOD_OK';

  -- 2b. One transaction: an issue that fails after the open leaves no log and no audit row.
  v_sle := pg_temp.sle();
  PERFORM pg_temp.issue('issuer', '2b exceeds reservation', 'B', 500, 'CONSUMPTION_EXCEEDS_RESERVATION');
  PERFORM pg_temp.eq('2b logs', pg_temp.logs('B'), 1);
  PERFORM pg_temp.eq('2b audit', pg_temp.audits('B'), 0);
  PERFORM pg_temp.eq('2b ledger', pg_temp.sle(), v_sle);
  RAISE NOTICE 'AP211_2B_FAILED_ISSUE_ROLLS_BACK_OPEN_OK';

  -- 2c. Creating a log needs manufacturing.stage_costs.create.
  PERFORM pg_temp.issue('issuer2', '2c no create key', 'B', 4, 'WIP_CREATE_PERMISSION_DENIED');
  PERFORM pg_temp.eq('2c logs', pg_temp.logs('B'), 1);
  PERFORM pg_temp.eq('2c audit', pg_temp.audits('B'), 0);
  PERFORM pg_temp.eq('2c ledger', pg_temp.sle(), v_sle);
  RAISE NOTICE 'AP211_2C_CREATE_KEY_REQUIRED_OK';

  -- 2d. The manual first issue of the month opens the month's log, audited once, and charges it.
  v := pg_temp.issue('issuer', '2d manual opens', 'B', 4);
  v_log := (v->>'stage_wip_log_id')::uuid;
  v_mc := (v->'consumption_ids'->>0)::uuid;
  SELECT * INTO w FROM public.stage_wip_log WHERE id = v_log;
  IF w.mo_id <> pg_temp.mo('B') OR w.period_start <> MS OR w.period_end <> ME OR w.is_closed THEN
    RAISE EXCEPTION 'AP211_2D_LOG: % % % %', w.mo_id, w.period_start, w.period_end, w.is_closed;
  END IF;
  SELECT * INTO a FROM public.audit_logs WHERE action = 'manufacturing.stage_wip.auto_open' AND entity_id = v_log::text;
  IF a.user_id <> (SELECT id FROM ap_users WHERE k = 'issuer') OR a.metadata->>'path' <> 'manual'
     OR (a.new_data->>'period_start')::date <> MS OR (a.metadata->>'migration')::int <> 211 THEN
    RAISE EXCEPTION 'AP211_2D_AUDIT: %', row_to_json(a);
  END IF;
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id = v_mc) <> v_log THEN
    RAISE EXCEPTION 'AP211_2D_CAPTURE_ROW';
  END IF;
  PERFORM pg_temp.eq('2d log charged', pg_temp.cost(v_log), (v->>'material_cost_posted')::numeric);
  PERFORM pg_temp.eq('2d audit', pg_temp.audits('B'), 1);
  -- 2e. The next issue uses the open log: no create key needed, no second audit row.
  v := pg_temp.issue('issuer2', '2e uses open log', 'B', 3);
  IF (v->>'stage_wip_log_id')::uuid <> v_log THEN RAISE EXCEPTION 'AP211_2E_LOG'; END IF;
  PERFORM pg_temp.eq('2e logs', pg_temp.logs('B'), 2);
  PERFORM pg_temp.eq('2e audit', pg_temp.audits('B'), 1);
  RAISE NOTICE 'AP211_2D_2E_MANUAL_OPEN_ONCE_OK';

  -- 2f. The automatic first issue of the month: refused for an approver without the create key (record stays
  --     submitted, nothing moves), then opened by one who holds it.
  PERFORM pg_temp.record('RC', 'C', 100);
  v_sle := pg_temp.sle();
  PERFORM pg_temp.approve('approver2', 'RC', 'C', 'WIP_CREATE_PERMISSION_DENIED');
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = (SELECT id FROM ap_ids WHERE k = 'RC')) <> 'submitted' THEN
    RAISE EXCEPTION 'AP211_2F_STATUS';
  END IF;
  PERFORM pg_temp.eq('2f logs', pg_temp.logs('C'), 1);
  PERFORM pg_temp.eq('2f audit', pg_temp.audits('C'), 0);
  PERFORM pg_temp.eq('2f ledger', pg_temp.sle(), v_sle);
  v := pg_temp.approve('approver', 'RC', 'C');
  v_log := (v->'backflush'->>'stage_wip_log_id')::uuid;
  SELECT * INTO w FROM public.stage_wip_log WHERE id = v_log;
  IF w.mo_id <> pg_temp.mo('C') OR w.period_start <> MS OR w.period_end <> ME THEN
    RAISE EXCEPTION 'AP211_2F_LOG: %', v->'backflush';
  END IF;
  IF (SELECT metadata->>'path' FROM public.audit_logs WHERE action = 'manufacturing.stage_wip.auto_open' AND entity_id = v_log::text)
     IS DISTINCT FROM 'automatic' THEN
    RAISE EXCEPTION 'AP211_2F_AUDIT';
  END IF;
  PERFORM pg_temp.eq('2f logs after', pg_temp.logs('C'), 2);
  PERFORM pg_temp.eq('2f audit after', pg_temp.audits('C'), 1);
  RAISE NOTICE 'AP211_2F_AUTOMATIC_OPEN_OK';

  -- 2g. Never opened: the first log of a stage (manual and automatic), a month with a closed log, an inactive stage.
  PERFORM pg_temp.issue('issuer', '2g first log manual', 'D', 4, 'OPEN_STAGE_WIP_LOG_NOT_FOUND');
  PERFORM pg_temp.record('RD', 'D', 100);
  PERFORM pg_temp.approve('approver', 'RD', 'D', 'OPEN_STAGE_WIP_LOG_NOT_FOUND');
  PERFORM pg_temp.eq('2g D logs', pg_temp.logs('D'), 0);
  PERFORM pg_temp.issue('issuer', '2g closed month', 'E', 4, 'MFG_WIP_PERIOD_CLOSED');
  PERFORM pg_temp.eq('2g E logs', pg_temp.logs('E'), 1);
  PERFORM pg_temp.issue('issuer', '2g inactive stage', 'F', 4, 'OPEN_STAGE_WIP_LOG_NOT_FOUND', '52110211-0000-0000-0000-0000000000e3');
  PERFORM pg_temp.eq('2g F logs', pg_temp.logs('F'), 1);
  PERFORM pg_temp.eq('2g audits', (SELECT count(*) FROM public.audit_logs WHERE action = 'manufacturing.stage_wip.auto_open'
                                    AND new_data->>'mo_id' IN (pg_temp.mo('D')::text, pg_temp.mo('E')::text, pg_temp.mo('F')::text)), 0);
  RAISE NOTICE 'AP211_2G_NEVER_OPENED_OK';

  -- 2h. Review P1: a stage whose only log is of a LATER month (next month, open) is not a continuing stage. The
  --     screen offers nothing to open and neither issue opens the current month. Rolled back afterwards, so D
  --     still has no log for section 3.
  BEGIN
    INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
    VALUES ('52110211-0000-0000-0000-0000000000a1', pg_temp.mo('D'), '52110211-0000-0000-0000-0000000000e1',
            (MS + interval '1 month')::date, (MS + interval '2 months' - interval '1 day')::date);
    v := pg_temp.context('issuer2', '2h context D', 'D');
    IF jsonb_array_length(v->'stages') <> 0 THEN RAISE EXCEPTION 'AP211_2H_CONTEXT: %', v->'stages'; END IF;
    PERFORM pg_temp.issue('issuer', '2h future-only manual', 'D', 4, 'OPEN_STAGE_WIP_LOG_NOT_FOUND');
    PERFORM pg_temp.approve('approver', 'RD', 'D', 'OPEN_STAGE_WIP_LOG_NOT_FOUND');
    PERFORM pg_temp.eq('2h D logs', pg_temp.logs('D'), 1);
    PERFORM pg_temp.eq('2h D audits', pg_temp.audits('D'), 0);
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'AP211_2H_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'AP211_2H_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.eq('2h D logs after rollback', pg_temp.logs('D'), 0);
  RAISE NOTICE 'AP211_2H_FUTURE_LOG_IS_NOT_CONTINUATION_OK';
END
$open$;

-- ---------------------------------------------------------------------
-- 3. Month bounds of every new log, and open_stage_wip by the local date (order D, which has no log yet).
-- ---------------------------------------------------------------------
DO $bounds$
DECLARE
  A uuid := '52110211-0000-0000-0000-0000000000a1';
  E1 uuid := '52110211-0000-0000-0000-0000000000e1';
  L date := current_setting('f.l')::date;
  U date := current_setting('f.u')::date;
  MS date := current_setting('f.ms')::date;
  ME date := (current_setting('f.ms')::date + interval '1 month' - interval '1 day')::date;
  v_got text; v jsonb; v_ev uuid := gen_random_uuid();
BEGIN
  -- 3a. The owner cannot insert a log that is not a whole month.
  BEGIN
    INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end) VALUES (A, pg_temp.mo('D'), E1, L, L);
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLERRM;
  END;
  IF v_got <> 'MFG_WIP_PERIOD_NOT_CALENDAR_MONTH' THEN RAISE EXCEPTION 'AP211_3A_OWNER_BOUNDS: %', v_got; END IF;
  -- 3b. Nor a client through the direct INSERT path (194 guard passes: the user holds stage_costs.create).
  PERFORM set_config('request.jwt.claim.sub', '52110211-0000-0000-0000-000000000a09', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', '52110211-0000-0000-0000-000000000a09', 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end) VALUES (A, pg_temp.mo('D'), E1, MS, ME - 1);
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN v_got := SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  IF v_got <> 'MFG_WIP_PERIOD_NOT_CALENDAR_MONTH' THEN RAISE EXCEPTION 'AP211_3B_CLIENT_BOUNDS: %', v_got; END IF;
  RAISE NOTICE 'AP211_3AB_MONTH_BOUNDS_OK';
  -- 3c. open_stage_wip: the UTC date alone is not today (local date), a past month neither; a one-day log of the
  --     local date is not a month; the local month opens, and its event replays.
  PERFORM pg_temp.setup('setup', '3c UTC day', A, 'D', E1, U, U, 'ISSUE_SETUP_WIP_SCOPE_OR_PERIOD_INVALID');
  PERFORM pg_temp.setup('setup', '3c past month', A, 'D', E1, current_setting('f.pm')::date, MS - 1, 'ISSUE_SETUP_WIP_SCOPE_OR_PERIOD_INVALID');
  PERFORM pg_temp.setup('setup', '3c local day', A, 'D', E1, L, L, 'MFG_WIP_PERIOD_NOT_CALENDAR_MONTH');
  v := pg_temp.setup('setup', '3c local month', A, 'D', E1, MS, ME, 'OK', v_ev);
  PERFORM pg_temp.setup('setup', '3c replay', A, 'D', E1, MS, ME, 'OK', v_ev);
  PERFORM pg_temp.eq('3c D logs', pg_temp.logs('D'), 1);
  IF NOT EXISTS (SELECT 1 FROM public.stage_wip_log WHERE mo_id = pg_temp.mo('D') AND period_start = MS AND period_end = ME) THEN
    RAISE EXCEPTION 'AP211_3C_LOG';
  END IF;
  RAISE NOTICE 'AP211_3C_OPEN_STAGE_WIP_LOCAL_MONTH_OK';
END
$bounds$;

-- ---------------------------------------------------------------------
-- 4. No 206 calendar in force (organization N): refused, nothing written.
-- ---------------------------------------------------------------------
DO $nocal$
DECLARE v_sle bigint := pg_temp.sle();
BEGIN
  PERFORM pg_temp.context('issuer', '4 context', 'N', 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
  PERFORM pg_temp.issue('issuer', '4 manual', 'N', 4, 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
  PERFORM pg_temp.setup('setup', '4 open', '52110211-0000-0000-0000-0000000000a3', 'N', '52110211-0000-0000-0000-0000000000e9',
    current_setting('f.ms')::date, (current_setting('f.ms')::date + interval '1 month' - interval '1 day')::date,
    'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
  PERFORM pg_temp.eq('4 logs', pg_temp.logs('N'), 0);
  PERFORM pg_temp.eq('4 ledger', pg_temp.sle(), v_sle);
  RAISE NOTICE 'AP211_4_NO_CALENDAR_REFUSED_OK';
  -- 4b. Review P2, the documented exception (runbook §5, design §3.7): the direct client INSERT path does not read
  --     the calendar, so a whole-month log is accepted without one (the month trigger reads the row alone; the 194
  --     guard checks membership and the create key). It does not make the organization operable: the screen, the
  --     manual issue and open_stage_wip still refuse, and no stock moves.
  PERFORM set_config('request.jwt.claim.sub', '52110211-0000-0000-0000-000000000a10', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', '52110211-0000-0000-0000-000000000a10', 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
  VALUES ('52110211-0000-0000-0000-0000000000a3', pg_temp.mo('N'), '52110211-0000-0000-0000-0000000000e9',
          current_setting('f.ms')::date, (current_setting('f.ms')::date + interval '1 month' - interval '1 day')::date);
  PERFORM set_config('role', 'none', true);
  PERFORM pg_temp.eq('4b direct month log', pg_temp.logs('N'), 1);
  PERFORM pg_temp.context('issuer', '4b context', 'N', 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
  PERFORM pg_temp.issue('issuer', '4b manual', 'N', 4, 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
  PERFORM pg_temp.eq('4b ledger', pg_temp.sle(), v_sle);
  RAISE NOTICE 'AP211_4B_DIRECT_INSERT_WITHOUT_CALENDAR_DOCUMENTED_OK';
END
$nocal$;

-- ---------------------------------------------------------------------
-- 5. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 1, true),
      ('public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)', 0, true),
      ('public.rpc_get_material_issue_context(uuid)', 0, true),
      ('wardah_internal.mfg_issue_capture_manual_207()', 0, false),
      ('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)', 0, false),
      ('wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)', 0, false),
      ('wardah_internal.stage_wip_month_bounds_211()', 0, false)) AS t(sig, n_current_date, client)
  LOOP
    IF (SELECT (length(prosrc) - length(replace(prosrc, 'CURRENT_DATE', ''))) / 12 FROM pg_proc WHERE oid = r.sig::regprocedure)
       <> r.n_current_date THEN
      RAISE EXCEPTION 'AP211_5_CURRENT_DATE: %', r.sig;
    END IF;
    IF has_function_privilege('authenticated', r.sig, 'EXECUTE') <> r.client
       OR has_function_privilege('anon', r.sig, 'EXECUTE')
       OR (NOT r.client AND has_function_privilege('service_role', r.sig, 'EXECUTE')) THEN
      RAISE EXCEPTION 'AP211_5_ACL: %', r.sig;
    END IF;
  END LOOP;
  -- The public RPCs keep their pre-211 ACL (the migration's postflight compares it); service_role keeps the manual
  -- issue only, as before.
  IF NOT has_function_privilege('service_role', 'public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.rpc_get_material_issue_context(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'AP211_5_SERVICE_ROLE_ACL';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.stage_wip_log'::regclass
                   AND tgname = 'zz_stage_wip_month_bounds_211' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'AP211_5_TRIGGER';
  END IF;
  RAISE NOTICE 'AP211_5_CATALOG_OK';
END
$catalog$;

\echo MATERIAL_ISSUE_LOCAL_WIP_211_ACCEPTANCE_OK
ROLLBACK;
