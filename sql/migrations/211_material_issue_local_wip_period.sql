-- 211: The manual material issue, its 207 capture, the issue screen and stage-WIP log maintenance choose the log by the
-- organization's local date; the current month's log is opened in the issuing transaction for a continuing stage.
--
-- Decision: docs/db/GROUP_E_230_DECISION_PAPER.md §4 and §5 (row 211: OPEN-208-1, OPEN-208-3), هـ7 option 1 (the
-- organization's local date), and the M211 design docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_DESIGN.md with the owner's
-- decisions of 2026-12-04: Q1 option (a) auto-open in the automatic and the manual issue; Q1-b the open needs
-- manufacturing.stage_costs.create, only when a log is CREATED; Q2 every new log is a whole calendar month; Q3 no
-- 206 calendar in force refuses. Runbook: docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_RUNBOOK.md.
--
-- Before 211 (after 208): the automatic issue (207) picks the open stage_wip_log by mfg_issue_local_date_208, while
--   * the manual issue public.rpc_consume_material_event (194 body) picks it by CURRENT_DATE (UTC on Supabase);
--   * the 207 capture trigger records the log of CURRENT_DATE on the manual issue's ledger movement;
--   * the issue screen public.rpc_get_material_issue_context (195) lists stages by CURRENT_DATE;
--   * open_stage_wip in public.rpc_manage_material_issue_setup (198) requires the new log to contain CURRENT_DATE.
-- Between local midnight and UTC midnight (00:00-03:00 in Riyadh) on the 1st, a manual and an automatic issue at the
-- same instant charge two different months, and the new month's log cannot be opened.
--
-- After 211:
--   1. The four paths use wardah_internal.mfg_issue_local_date_208(org, now()) (the 206 calendar in force, no UTC or
--      session fallback; MFG_PERIOD_CALENDAR_NOT_IN_FORCE when none). Each WRITE path takes the 206 shared calendar
--      lock first (mfg_production_lock_org_shared_206), in 206's order, so a calendar version cannot be committed
--      between its read and its commit. The issue screen is a read-only snapshot: it takes no lock; the send revalidates.
--   2. wardah_internal.mfg_wip_open_current_211 opens the current local month's log when none covers today, in the
--      caller's transaction (a failed issue rolls the open and its audit row back). Only for a continuing stage (the
--      order and stage already have a log; the first log of a stage stays an explicit open_stage_wip), an active
--      stage of the organization, and a month with no closed log (MFG_WIP_PERIOD_CLOSED: a closed log freezes its
--      period, هـ2). The permission manufacturing.stage_costs.create is checked only here, when a log is created;
--      using an existing open log needs no extra permission. One audit_logs row (manufacturing.stage_wip.auto_open).
--      Called by the manual issue and by mfg_issue_lock_wip_207 (automatic issue only; the originals path of a
--      reversal or return never opens a log).
--   3. A new BEFORE INSERT trigger on stage_wip_log (zz_stage_wip_month_bounds_211, after the 194 guard) requires
--      every new log to be one whole calendar month. It is SECURITY INVOKER and reads nothing: a month is checkable
--      from the row alone. The 206 calendar (Q3) is required on every path that needs today's local date (the
--      manual and automatic issue, auto-open, open_stage_wip, the issue screen). Existing rows are not read or
--      changed. 209 already refuses any other bounds when it costs a period.
--
-- Replaced function bodies (each pinned by md5(prosrc) below; CREATE OR REPLACE keeps owner and ACL):
--   public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)            194  textual edit of its own definition
--   public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)       198  textual edit of its own definition
--   public.rpc_get_material_issue_context(uuid)                         195  full body below
--   wardah_internal.mfg_issue_capture_manual_207()                      207  full body below
--   wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean) 208 full body below
--
-- Deliberately unchanged (212): posting_date of stock movements (the CURRENT_DATE argument the manual issue passes to
-- wardah_apply_stock_outgoing, and the ::date of consumption_date on the capture movement). Until 212 a 00:15 issue
-- on the 1st charges the new month's WIP log and carries the previous day's posting_date, as the automatic issue has
-- since 208. No GL, no stock movement, no grant, no data change; existing logs are untouched.
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regprocedure('wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)') IS NOT NULL
     OR to_regprocedure('wardah_internal.stage_wip_month_bounds_211()') IS NOT NULL THEN
    RAISE EXCEPTION 'M211_ALREADY_APPLIED';
  END IF;
  IF to_regprocedure('wardah_internal.accounting_period_require_explicit_210(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'M211_REQUIRES_M210';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_production_lock_org_shared_206(uuid)') IS NULL
     OR to_regprocedure('public.wardah_assert_stage_wip_editor_194(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'M211_PREREQUISITE_MISSING';
  END IF;
  FOR v_pin IN
    SELECT * FROM (VALUES
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', '949a7f880695a4d6b6cd78dde3ed1adc', 'M194_CONSUME'),
      ('public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)', 'b2576a5e9cf4dbab07be959434add8ab', 'M198_SETUP'),
      ('public.rpc_get_material_issue_context(uuid)', '2e5ee450d81f7bbb62e0a88fd18bc591', 'M195_CONTEXT'),
      ('wardah_internal.mfg_issue_capture_manual_207()', '537b4930c4f5e4004e03056cfedd1653', 'M207_CAPTURE'),
      ('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)', 'e804379d3dc32a6b6eccd82c72aa6437', 'M208_LOCK_WIP')
    ) AS t(sig, md5, tag)
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M211_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
END
$preflight$;

-- Owner, ACL, SECURITY DEFINER and search_path of the replaced functions, compared in the postflight. A plain session
-- temp table (not ON COMMIT DROP): the fresh-DB chain runner applies this file statement by statement in autocommit,
-- like 206-210, so it must outlive each statement; the postflight drops it.
DROP TABLE IF EXISTS pg_temp.m211_preimage;
CREATE TEMP TABLE m211_preimage AS
SELECT oid, proowner, proacl, prosecdef, proconfig
FROM pg_proc
WHERE oid IN (to_regprocedure('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'),
              to_regprocedure('public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)'),
              to_regprocedure('public.rpc_get_material_issue_context(uuid)'),
              to_regprocedure('wardah_internal.mfg_issue_capture_manual_207()'),
              to_regprocedure('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'));

-- ---------------------------------------------------------------------------
-- 0. The manual issue (194 body) and open_stage_wip (198 body): textual edits of each function's own definition
--    (pg_get_functiondef keeps owner, ACL, SECURITY DEFINER and search_path), each anchor required exactly once.
--    First, so that no dynamic statement follows the REVOKEs of the functions created below. The edited bodies call
--    mfg_wip_open_current_211 (section 1); PL/pgSQL resolves it at execution, and all of this is one transaction.
-- ---------------------------------------------------------------------------
DO $edits$
DECLARE
  v_sig text;
  v_src text;
  v_def text;
  v_new text;
  v_edit record;
  v_edits jsonb;
BEGIN
  FOR v_sig, v_edits IN
    SELECT * FROM (VALUES
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', jsonb_build_array(
        -- (a) 206 shared calendar lock first, before the event lock (206 order: calendar, then order).
        jsonb_build_array(E'  PERFORM pg_advisory_xact_lock(\n    hashtextextended(v_org::text||'':''||p_event_id::text,0)\n  );\n',
          E'  -- 211: the send reads the 206 calendar (WIP log by local date); calendar lock first, as 206 orders it.\n'
          || E'  PERFORM wardah_internal.mfg_production_lock_org_shared_206(v_org);\n'
          || E'  PERFORM pg_advisory_xact_lock(\n    hashtextextended(v_org::text||'':''||p_event_id::text,0)\n  );\n'),
        -- (b) the log of the organization's local date (two predicates: count and select).
        jsonb_build_array(E'      AND CURRENT_DATE BETWEEN period_start AND period_end;\n',
          E'      AND wardah_internal.mfg_issue_local_date_208(v_org,now()) BETWEEN period_start AND period_end;\n'),
        jsonb_build_array(E'      AND CURRENT_DATE BETWEEN period_start AND period_end\n    ORDER BY period_end DESC LIMIT 1 FOR UPDATE;\n',
          E'      AND wardah_internal.mfg_issue_local_date_208(v_org,now()) BETWEEN period_start AND period_end\n    ORDER BY period_end DESC LIMIT 1 FOR UPDATE;\n'),
        -- (c) none: open the current month's log for a continuing stage, in this transaction.
        jsonb_build_array(E'  IF NOT FOUND THEN RAISE EXCEPTION ''OPEN_STAGE_WIP_LOG_NOT_FOUND''; END IF;\n',
          E'  IF NOT FOUND THEN\n'
          || E'    -- 211 (owner decision Q1): open the current local month''s log for a continuing stage; same transaction.\n'
          || E'    v_wip_id:=wardah_internal.mfg_wip_open_current_211(v_org,p_mo_id,p_stage_id,''manual'');\n'
          || E'    IF v_wip_id IS NULL THEN RAISE EXCEPTION ''OPEN_STAGE_WIP_LOG_NOT_FOUND''; END IF;\n'
          || E'    PERFORM 1 FROM public.stage_wip_log WHERE id=v_wip_id FOR UPDATE;\n'
          || E'  END IF;\n'))),
      ('public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)', jsonb_build_array(
        -- (a) open_stage_wip takes the 206 shared calendar lock before the order row lock.
        jsonb_build_array(E'  RAISE EXCEPTION USING ERRCODE=''42501'',MESSAGE=''ISSUE_SETUP_IDENTITY_CHANGED''; END IF;\n',
          E'  RAISE EXCEPTION USING ERRCODE=''42501'',MESSAGE=''ISSUE_SETUP_IDENTITY_CHANGED''; END IF;\n'
          || E' -- 211: open_stage_wip reads the 206 calendar; calendar lock first, before the order row (206 order).\n'
          || E' IF op=''open_stage_wip'' THEN PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id); END IF;\n'),
        -- (b) the new log contains the organization's local date (its month bounds: the 211 insert trigger).
        jsonb_build_array(E'    OR CURRENT_DATE NOT BETWEEN (p_command->>''period_start'')::date AND (p_command->>''period_end'')::date THEN\n',
          E'    OR wardah_internal.mfg_issue_local_date_208(p_org_id,now()) NOT BETWEEN (p_command->>''period_start'')::date AND (p_command->>''period_end'')::date THEN\n')))
    ) AS t(sig, edits)
  LOOP
    SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'M211_BODY_UNEXPECTED: %', v_sig;
    END IF;
    v_new := v_src;
    FOR v_edit IN SELECT e->>0 AS old, e->>1 AS new FROM jsonb_array_elements(v_edits) e LOOP
      IF (length(v_new) - length(replace(v_new, v_edit.old, ''))) / length(v_edit.old) <> 1 THEN
        RAISE EXCEPTION 'M211_EDIT_ANCHOR_UNEXPECTED: % / %', v_sig, left(v_edit.old, 60);
      END IF;
      v_new := replace(v_new, v_edit.old, v_edit.new);
    END LOOP;
    EXECUTE replace(v_def, v_src, v_new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(v_sig)) IS DISTINCT FROM v_new THEN
      RAISE EXCEPTION 'M211_BODY_NOT_WRITTEN: %', v_sig;
    END IF;
  END LOOP;
END
$edits$;

-- ---------------------------------------------------------------------------
-- 1. Open the current local month's stage-WIP log for a continuing stage, in the caller's transaction.
--    Called only from SECURITY DEFINER writers that already hold the order row FOR UPDATE (taken again here: a
--    no-op then, and the serialization point for two first issues of the month). Returns the open log of the local
--    month (existing or created), or NULL when the stage has no earlier log on this order (first log: explicit open).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.mfg_wip_open_current_211(p_org uuid, p_mo uuid, p_stage uuid, p_path text)
RETURNS uuid LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_today date;
  v_start date;
  v_end date;
  v_id uuid;
BEGIN
  IF p_path IS NULL OR p_path NOT IN ('manual', 'automatic') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_WIP_OPEN_PATH_INVALID';
  END IF;
  PERFORM 1 FROM public.manufacturing_orders WHERE id = p_mo AND org_id = p_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
  END IF;
  v_today := wardah_internal.mfg_issue_local_date_208(p_org, now());
  v_start := date_trunc('month', v_today)::date;
  v_end := (v_start + interval '1 month' - interval '1 day')::date;
  -- Under the order lock: a log opened by a concurrent first issue that committed first is used, not duplicated.
  SELECT w.id INTO v_id FROM public.stage_wip_log w
  WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false) = false
    AND v_today BETWEEN w.period_start AND w.period_end
  ORDER BY w.id LIMIT 1;
  IF FOUND THEN
    RETURN v_id;
  END IF;
  -- A closed log in this month freezes the period (هـ2): never opened again automatically.
  IF EXISTS (SELECT 1 FROM public.stage_wip_log w
             WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false)
               AND w.period_start <= v_end AND w.period_end >= v_start) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_WIP_PERIOD_CLOSED',
      HINT = 'A closed stage WIP log covers the current month for this order and stage; it is not reopened.';
  END IF;
  -- Continuing stage only: a log of this order and stage that ENDED BEFORE the current month (open or closed). The
  -- first log of a stage on an order is an explicit open_stage_wip; a log of a later month alone is not a history.
  IF NOT EXISTS (SELECT 1 FROM public.stage_wip_log w
                 WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND w.period_end < v_start)
     OR NOT EXISTS (SELECT 1 FROM public.manufacturing_stages s
                    WHERE s.id = p_stage AND s.org_id = p_org AND s.is_active) THEN
    RETURN NULL;
  END IF;
  -- The permission of 196/198 open_stage_wip, checked only when a log is created (membership + exact key path).
  PERFORM public.wardah_assert_stage_wip_editor_194(p_org, 'create');
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end, created_by)
  VALUES (p_org, p_mo, p_stage, v_start, v_end, auth.uid())
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs (org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org, auth.uid(), 'manufacturing.stage_wip.auto_open', 'stage_wip_log', v_id::text, NULL,
          jsonb_build_object('mo_id', p_mo, 'stage_id', p_stage, 'period_start', v_start, 'period_end', v_end,
                             'local_date', v_today),
          jsonb_build_object('migration', 211, 'path', p_path, 'permission_key', 'manufacturing.stage_costs.create'));
  RETURN v_id;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text) IS
  'Migration 211: open the current local month''s stage WIP log for a continuing stage, in the caller''s transaction, audited. See docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_RUNBOOK.md.';

-- ---------------------------------------------------------------------------
-- 2. Every new stage_wip_log row is one whole calendar month. SECURITY INVOKER: the check uses the row alone, so
--    the direct client INSERT path (authenticated, guarded by 194/203) needs no extra privilege. EXECUTE is revoked
--    from every client role (a trigger function is checked at CREATE TRIGGER, not at firing).
--    Named to fire after zz_guard_stage_wip_write_194 (order row lock, org and permission checks first).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.stage_wip_month_bounds_211()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $fn$
BEGIN
  IF NEW.period_start IS NULL OR NEW.period_end IS NULL
     OR NEW.period_start <> date_trunc('month', NEW.period_start)::date
     OR NEW.period_end <> (NEW.period_start + interval '1 month' - interval '1 day')::date THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_WIP_PERIOD_NOT_CALENDAR_MONTH',
      HINT = 'A new stage WIP log must cover exactly one calendar month (first to last day).';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.stage_wip_month_bounds_211() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_stage_wip_month_bounds_211 BEFORE INSERT ON public.stage_wip_log
FOR EACH ROW EXECUTE FUNCTION wardah_internal.stage_wip_month_bounds_211();
COMMENT ON FUNCTION wardah_internal.stage_wip_month_bounds_211() IS
  'Migration 211: every new stage WIP log covers exactly one calendar month (first to last day).';

-- ---------------------------------------------------------------------------
-- 3. mfg_issue_lock_wip_207: the 208 body, with the current log opened by section 1 when none covers the local date
--    (automatic issue only: p_need_current). The originals path is verbatim.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION wardah_internal.mfg_issue_lock_wip_207(p_org uuid, p_mo uuid, p_stage uuid,
                                                       p_originals uuid[] DEFAULT '{}'::uuid[],
                                                       p_need_current boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
  v_id uuid;
  v_orig uuid[];
  v_w record;
  v_found integer := 0;
  v_today date;
BEGIN
  IF array_position(p_originals, NULL) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
      HINT = 'The stage WIP log charged by the original issue is not recorded; nothing was moved.';
  END IF;
  v_orig := ARRAY(SELECT DISTINCT u FROM unnest(p_originals) u ORDER BY u);
  IF p_need_current THEN
    v_today := wardah_internal.mfg_issue_local_date_208(p_org, now());
    SELECT count(*) INTO v_n FROM public.stage_wip_log
    WHERE org_id = p_org AND mo_id = p_mo AND stage_id = p_stage AND COALESCE(is_closed, false) = false
      AND v_today BETWEEN period_start AND period_end;
    IF v_n > 1 THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'AMBIGUOUS_OPEN_STAGE_WIP_LOG';
    END IF;
    SELECT id INTO v_id FROM public.stage_wip_log
    WHERE org_id = p_org AND mo_id = p_mo AND stage_id = p_stage AND COALESCE(is_closed, false) = false
      AND v_today BETWEEN period_start AND period_end;
    IF NOT FOUND THEN
      -- 211: the current local month's log for a continuing stage, in this transaction (owner decision Q1).
      v_id := wardah_internal.mfg_wip_open_current_211(p_org, p_mo, p_stage, 'automatic');
      IF v_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
      END IF;
    END IF;
  END IF;
  FOR v_w IN
    SELECT w.id, w.org_id, w.mo_id, w.stage_id, COALESCE(w.is_closed, false) AS is_closed
    FROM public.stage_wip_log w
    WHERE w.id = v_id OR w.id = ANY(v_orig)
    ORDER BY w.id
    FOR UPDATE
  LOOP
    IF v_w.id = v_id AND v_w.is_closed THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
    END IF;
    IF v_w.id = ANY(v_orig) THEN
      IF (v_w.org_id, v_w.mo_id, v_w.stage_id) IS DISTINCT FROM (p_org, p_mo, p_stage) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
          HINT = 'The recorded stage WIP log belongs to another order or stage; nothing was moved.';
      END IF;
      IF v_w.is_closed THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_CLOSED: ' || v_w.id::text,
          HINT = 'The issue was charged to a stage WIP period that is now closed; nothing was moved.';
      END IF;
      v_found := v_found + 1;
    END IF;
  END LOOP;
  IF v_found <> cardinality(v_orig) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
      HINT = 'The stage WIP log charged by the original issue no longer exists; nothing was moved.';
  END IF;
  RETURN v_id;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 4. The 207 capture trigger records the log M192 charged: the same local date, in the same transaction (now() is
--    transaction-stable and M192 holds the shared calendar lock), so the same row. Otherwise the 207 body verbatim.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION wardah_internal.mfg_issue_capture_manual_207()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  v_component uuid := NEW.product_id;
  v_factor numeric := 1;
  v_sub uuid;
  v_key uuid;
  v_wip uuid;
  s record;
BEGIN
  PERFORM 1 FROM public.manufacturing_orders WHERE id = NEW.mo_id FOR UPDATE;
  -- Codex P2 (cross-period): the log M192 charges in this same transaction (the one open log of the current
  -- period, already locked by M192), so a later return credits it and not a later period's log.
  -- 211: the current period is the organization's local date (as M192 after 211), not the database date.
  SELECT CASE WHEN count(*) = 1 THEN (array_agg(w.id))[1] END INTO v_wip FROM public.stage_wip_log w
  WHERE w.org_id = NEW.org_id AND w.mo_id = NEW.mo_id AND w.stage_id = NEW.stage_id
    AND COALESCE(w.is_closed, false) = false
    AND wardah_internal.mfg_issue_local_date_208(NEW.org_id, now()) BETWEEN w.period_start AND w.period_end;
  IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_lines_207(NEW.mo_id) l
                 WHERE l.stage_id = NEW.stage_id AND l.product_id = NEW.product_id) THEN
    SELECT * INTO s FROM wardah_internal.mfg_issue_substitute_for_207(NEW.org_id, NEW.mo_id, NEW.stage_id, NEW.product_id,
                                                                      COALESCE(NEW.consumption_date, now()));
    IF FOUND THEN
      v_component := s.component_id;
      v_factor := s.factor;
      v_sub := s.substitute_id;
    END IF;
  END IF;
  PERFORM wardah_internal.mfg_issue_lock_keys_207(NEW.org_id, NEW.mo_id, NEW.stage_id, ARRAY[v_component]);
  v_key := wardah_internal.mfg_issue_key_id_207(NEW.mo_id, NEW.stage_id, v_component);
  INSERT INTO wardah_internal.mfg_issue_movements_207 (org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id,
    stock_quantity, equivalence_factor, value, warehouse_id, reservation_id, material_consumption_id, substitute_id,
    stage_wip_log_id, posting_date, created_by)
  VALUES (NEW.org_id, NEW.mo_id, NEW.stage_id, v_key, 'manual', NEW.consumed_quantity * v_factor, NEW.product_id,
    NEW.consumed_quantity, v_factor, COALESCE(NEW.total_cost, 0), NEW.warehouse_id, NEW.reservation_id, NEW.id, v_sub,
    v_wip, COALESCE(NEW.consumption_date, now())::date, NEW.created_by);
  RETURN NULL;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 5. The issue screen: stages by the local date, plus continuing stages whose current month's log the send would
--    open (opens_period: true). A read-only snapshot: no lock, no write; the send revalidates under its locks.
--    Otherwise the 195 body verbatim.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rpc_get_material_issue_context(p_mo_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_org uuid; v_result jsonb; v_today date; v_month_start date; v_month_end date;
BEGIN
 SELECT org_id INTO v_org FROM public.manufacturing_orders WHERE id=p_mo_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'MANUFACTURING_ORDER_NOT_FOUND'; END IF;
 PERFORM public.wardah_assert_org_member(v_org);
 IF NOT public.has_permission(auth.uid(),v_org,'manufacturing.material_consumption.consume') THEN
   RAISE EXCEPTION 'MATERIAL_CONSUMPTION_PERMISSION_DENIED';
 END IF;
 -- 211: the organization's local date (206 calendar in force), as the send uses.
 v_today:=wardah_internal.mfg_issue_local_date_208(v_org,now());
 v_month_start:=date_trunc('month',v_today)::date;
 v_month_end:=(v_month_start+interval '1 month'-interval '1 day')::date;
 -- One statement snapshot. These choices do not authorize a write; M192 locks
 -- and revalidates every selected identity, current status and policy on send.
 SELECT jsonb_build_object('org_id',m.org_id,'mo_id',m.id,
  'scope_valid',
    NOT EXISTS(SELECT 1 FROM public.material_reservations r WHERE r.mo_id=m.id AND r.org_id IS DISTINCT FROM m.org_id)
    AND NOT EXISTS(SELECT 1 FROM public.work_orders w WHERE w.mo_id=m.id AND w.org_id IS DISTINCT FROM m.org_id)
    AND NOT EXISTS(SELECT 1 FROM public.stage_wip_log l LEFT JOIN public.manufacturing_stages s ON s.id=l.stage_id
      WHERE l.mo_id=m.id AND (l.org_id IS DISTINCT FROM m.org_id OR s.org_id IS DISTINCT FROM m.org_id))
    AND NOT EXISTS(SELECT 1 FROM public.stage_wip_log l WHERE l.mo_id=m.id AND NOT l.is_closed
      AND v_today BETWEEN l.period_start AND l.period_end GROUP BY l.stage_id HAVING count(*)>1)
    AND NOT EXISTS(SELECT 1 FROM public.material_reservations r
      LEFT JOIN public.items i ON i.id=r.item_id AND i.org_id=m.org_id
      LEFT JOIN public.products p ON p.id=r.product_id AND p.org_id=m.org_id
      LEFT JOIN public.uoms u ON u.id=p.base_uom_id AND u.is_active AND (u.org_id IS NULL OR u.org_id=m.org_id)
      WHERE r.mo_id=m.id AND r.status='reserved'
        AND r.quantity_reserved-COALESCE(r.quantity_consumed,0)-COALESCE(r.quantity_released,0)>0
        AND (i.id IS NULL OR p.id IS NULL OR u.id IS NULL)),
  'stages',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',s.id,'label',s.name,'opens_period',x.opens)
      ORDER BY s.order_sequence,s.id)
    FROM public.manufacturing_stages s
    CROSS JOIN LATERAL (SELECT
      (SELECT count(*) FROM public.stage_wip_log l WHERE l.mo_id=m.id AND l.org_id=m.org_id AND l.stage_id=s.id
        AND NOT l.is_closed AND v_today BETWEEN l.period_start AND l.period_end) AS n_open,
      (s.is_active
        AND EXISTS(SELECT 1 FROM public.stage_wip_log l WHERE l.mo_id=m.id AND l.org_id=m.org_id AND l.stage_id=s.id
          AND l.period_end<v_month_start)
        AND NOT EXISTS(SELECT 1 FROM public.stage_wip_log l WHERE l.mo_id=m.id AND l.org_id=m.org_id AND l.stage_id=s.id
          AND l.period_start<=v_month_end AND l.period_end>=v_month_start)) AS opens) x
    WHERE s.org_id=m.org_id AND (x.n_open=1 OR x.opens)),'[]'::jsonb),
  'work_orders',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',w.id,'label',w.work_order_number||' — '||w.status)
    ORDER BY w.work_order_number,w.id) FROM public.work_orders w
    JOIN wardah_internal.material_issue_wo_policies policy ON policy.org_id=m.org_id
    WHERE w.mo_id=m.id AND w.org_id=m.org_id AND w.status=ANY(policy.allowed_statuses)),'[]'::jsonb),
  'reservations',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',r.id,'label',i.name,
    'item_id',r.item_id,'product_id',r.product_id,'uom_id',u.id,'uom_label',u.code,
    'remaining',r.quantity_reserved-COALESCE(r.quantity_consumed,0)-COALESCE(r.quantity_released,0)) ORDER BY r.id)
    FROM public.material_reservations r JOIN public.items i ON i.id=r.item_id AND i.org_id=m.org_id
    JOIN public.products p ON p.id=r.product_id AND p.org_id=m.org_id
    JOIN public.uoms u ON u.id=p.base_uom_id AND u.is_active AND (u.org_id IS NULL OR u.org_id=m.org_id)
    WHERE r.mo_id=m.id AND r.org_id=m.org_id AND r.status='reserved'
    AND r.quantity_reserved-COALESCE(r.quantity_consumed,0)-COALESCE(r.quantity_released,0)>0),'[]'::jsonb),
  'warehouses',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',w.id,'label',w.name,
    'product_ids',(SELECT jsonb_agg(DISTINCT b.product_id) FROM public.bins b
      WHERE b.warehouse_id=w.id AND b.org_id=m.org_id AND b.actual_qty>0
      AND EXISTS(SELECT 1 FROM public.material_reservations r WHERE r.mo_id=m.id AND r.org_id=m.org_id
        AND r.product_id=b.product_id AND r.status='reserved'
        AND r.quantity_reserved-COALESCE(r.quantity_consumed,0)-COALESCE(r.quantity_released,0)>0))) ORDER BY w.id)
    FROM public.warehouses w WHERE w.org_id=m.org_id AND EXISTS(SELECT 1 FROM public.bins b
      JOIN public.material_reservations r ON r.product_id=b.product_id AND r.mo_id=m.id AND r.org_id=m.org_id
      WHERE b.warehouse_id=w.id AND b.org_id=m.org_id AND b.actual_qty>0 AND r.status='reserved'
      AND r.quantity_reserved-COALESCE(r.quantity_consumed,0)-COALESCE(r.quantity_released,0)>0)),'[]'::jsonb))
 INTO v_result FROM public.manufacturing_orders m WHERE m.id=p_mo_id AND m.org_id=v_org AND m.status='in_progress';
 IF v_result IS NULL THEN RAISE EXCEPTION 'MO_NOT_ELIGIBLE_FOR_MATERIAL_ISSUE'; END IF;
 IF (v_result->>'scope_valid')::boolean IS DISTINCT FROM true THEN
   RAISE EXCEPTION 'MATERIAL_ISSUE_OPTIONS_SCOPE_INCOMPLETE';
 END IF;
 RETURN v_result-'scope_valid';
END $$;

-- ---------------------------------------------------------------------------
-- 6. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_sig text;
  v_src text;
  v_n integer;
BEGIN
  -- Owner, ACL, SECURITY DEFINER and search_path of every replaced function are those before 211.
  IF EXISTS (SELECT 1 FROM m211_preimage a JOIN pg_proc p ON p.oid = a.oid
             WHERE (p.proowner, p.proacl, p.prosecdef, p.proconfig) IS DISTINCT FROM
                   (a.proowner, a.proacl, a.prosecdef, a.proconfig))
     OR (SELECT count(*) FROM m211_preimage) <> 5 THEN
    RAISE EXCEPTION 'M211_POSTFLIGHT_ACL_OR_SECURITY_DRIFT';
  END IF;
  -- CURRENT_DATE stays only as the manual issue's posting_date argument (212); none elsewhere.
  FOR v_sig, v_n IN SELECT * FROM (VALUES
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 1),
      ('public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)', 0),
      ('public.rpc_get_material_issue_context(uuid)', 0),
      ('wardah_internal.mfg_issue_capture_manual_207()', 0),
      ('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)', 0)) AS t(s, n)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_src) - length(replace(v_src, 'CURRENT_DATE', ''))) / length('CURRENT_DATE') <> v_n
       OR position('mfg_issue_local_date_208' IN v_src) = 0 THEN
      RAISE EXCEPTION 'M211_POSTFLIGHT_DATE_SOURCE: %', v_sig;
    END IF;
  END LOOP;
  SELECT prosrc INTO v_src FROM pg_proc
  WHERE oid = 'public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'::regprocedure;
  IF position('''Material Consumption'',p_mo_id,v_mo_number,CURRENT_DATE,v_consumption_id' IN v_src) = 0
     OR position('mfg_wip_open_current_211(v_org,p_mo_id,p_stage_id,''manual'')' IN v_src) = 0
     OR position('mfg_production_lock_org_shared_206(v_org)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'M211_POSTFLIGHT_CONSUME_BODY';
  END IF;
  IF position('mfg_wip_open_current_211(p_org, p_mo, p_stage, ''automatic'')' IN
       (SELECT prosrc FROM pg_proc WHERE oid = 'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'M211_POSTFLIGHT_LOCK_WIP_BODY';
  END IF;
  -- Internal helpers: no client EXECUTE.
  FOREACH v_sig IN ARRAY ARRAY['wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)',
                               'wardah_internal.stage_wip_month_bounds_211()',
                               'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)',
                               'wardah_internal.mfg_issue_capture_manual_207()'] LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'M211_POSTFLIGHT_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.stage_wip_log'::regclass
                   AND tgname = 'zz_stage_wip_month_bounds_211' AND tgenabled = 'O'
                   AND tgfoid = 'wardah_internal.stage_wip_month_bounds_211()'::regprocedure)
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.stage_wip_log'::regclass
                      AND tgname = 'zz_guard_stage_wip_write_194' AND tgenabled = 'O')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.material_consumption'::regclass
                      AND tgname = 'zz_mfg_issue_capture_manual_207' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'M211_POSTFLIGHT_TRIGGERS';
  END IF;
END
$postflight$;
DROP TABLE pg_temp.m211_preimage;
