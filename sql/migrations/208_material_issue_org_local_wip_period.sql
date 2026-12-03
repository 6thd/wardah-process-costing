-- 208: Material issue (207) chooses the stage WIP log by the organization's local date, not the database date.
--
-- Precondition recorded in docs/db/STAGE_COST_ENGINE_208_DESIGN.md §12 (owner-approved, merged 05e80392): before 207
-- is applied to Staging, the WIP-log choice of the automatic issue must follow the 206 period calendar.
--
-- The defect. wardah_internal.mfg_issue_lock_wip_207 picks the one open public.stage_wip_log row of the stage with
-- `CURRENT_DATE BETWEEN period_start AND period_end`. CURRENT_DATE is the date of the database session (UTC on
-- Supabase), while 206 periods are in the organization's timezone. At 00:15 on 1 December in Riyadh it is still
-- 30 November in UTC, so a new issue and its value both land on the November log. Because the movement and its
-- value go to the same log, the 208 amount reconciliation would still pass; it cannot detect the wrong month.
--
-- The fix. One new internal helper, wardah_internal.mfg_issue_local_date_208(org, instant), returns the local date
-- of the instant in the 206 calendar version in force (that version's own timezone), and refuses with
-- MFG_PERIOD_CALENDAR_NOT_IN_FORCE when the organization has none: no fallback to UTC or to the session timezone
-- (as 206 removed its UTC fallback). mfg_issue_lock_wip_207 is replaced (CREATE OR REPLACE; 207 itself is not
-- edited) with its 207 body, pinned below, changed in one place only: the date that selects the CURRENT log is
-- the local date of now(). Everything else is carried verbatim, including the originals path: a reversal or a
-- return still credits the log the original issue charged, and a closed one still refuses
-- (MFG_ISSUE_ORIGINAL_WIP_CLOSED). The current log is needed only by the automatic issue
-- (mfg_backflush_on_approve_207), reached from the approval in rpc_transition_production_entry_206.
-- That approval (206/207) took only the per-order advisory lock: it never read the calendar before 208.
-- Now that it does, section 3 makes it take the 206 shared calendar lock (mfg_production_lock_org_shared_206)
-- first, in 206's documented order (shared calendar lock, then order lock), so a calendar version cannot be
-- committed between the approval's read of the calendar and its commit (independent review, 2026-12-03).
--
-- Deliberately unchanged (out of scope; listed in docs/db/MATERIAL_ISSUE_LOCAL_PERIOD_208_RUNBOOK.md):
--   * the manual issue of M192/M194 (rpc_consume_material_event), already applied to Production, which still picks
--     its log by CURRENT_DATE, and the 207 capture trigger, which must record the log M192 actually charged;
--   * the stock ledger posting_date of 207 movements (CURRENT_DATE, as every other stock writer), so stock
--     ledger ordering is not split between two date conventions;
--   * the WIP-log maintenance of 196-198, which still checks CURRENT_DATE when a log is opened.
-- Consequence, stated not hidden: in the window between local midnight and UTC midnight at any period boundary
-- (its length is the UTC offset), if the new period's log does not exist yet, the automatic issue refuses
-- (OPEN_STAGE_WIP_LOG_NOT_FOUND) and the approval rolls back, instead of charging the other period. Nothing is
-- moved. The manual M192 issue stays on the UTC period in that window (previous period ahead of UTC, next
-- period behind UTC): OPEN-208-1 in the runbook.
--
-- Two function bodies change (lock_wip_207 and the transition's lock step); no table, grant, trigger or data
-- changes. No GL. Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
BEGIN
  IF to_regprocedure('wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)') IS NOT NULL THEN
    RAISE EXCEPTION 'M208_ALREADY_APPLIED';
  END IF;
  IF to_regclass('wardah_internal.mfg_issue_movements_207') IS NULL
     OR to_regprocedure('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION 'M208_REQUIRES_M207';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_period_calendar_at_206(uuid,timestamp with time zone)') IS NULL THEN
    RAISE EXCEPTION 'M208_REQUIRES_M206_CALENDAR';
  END IF;
  -- The 207 body this file carries. Any other body (a later replacement) stops the migration.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'))
     IS DISTINCT FROM '84bb03e50dbeed0225aa7a8cbff5b690' THEN
    RAISE EXCEPTION 'M208_FROZEN_M207_LOCK_WIP_DRIFT';
  END IF;
  -- The 207 body of the transition, edited in section 3.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'))
     IS DISTINCT FROM '47367d3d10daa85c87e5642ea8b517b2' THEN
    RAISE EXCEPTION 'M208_FROZEN_M207_TRANSITION_DRIFT';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_production_lock_org_shared_206(uuid)') IS NULL THEN
    RAISE EXCEPTION 'M208_REQUIRES_M206_CALENDAR';
  END IF;
END
$preflight$;

-- ---------------------------------------------------------------------------
-- 1. The organization's local date at an instant, from the 206 calendar in force. Fail-closed.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.mfg_issue_local_date_208(p_org uuid, p_at timestamptz)
RETURNS date LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE
  v_cal wardah_internal.mfg_period_calendars_206;
BEGIN
  v_cal := wardah_internal.mfg_period_calendar_at_206(p_org, p_at);
  IF v_cal.id IS NULL OR p_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE',
      HINT = 'The stage WIP log is chosen by the organization''s period calendar (206); none is in force.';
  END IF;
  RETURN (p_at AT TIME ZONE v_cal.timezone)::date;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_issue_local_date_208(uuid, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION wardah_internal.mfg_issue_local_date_208(uuid, timestamptz) IS
  'Migration 208: local date of an instant in the 206 period calendar in force (its own timezone); MFG_PERIOD_CALENDAR_NOT_IN_FORCE when none. See docs/db/MATERIAL_ISSUE_LOCAL_PERIOD_208_RUNBOOK.md.';

-- ---------------------------------------------------------------------------
-- 2. mfg_issue_lock_wip_207: the 207 body with the current log chosen by the local date (two predicates,
--    one new variable). CREATE OR REPLACE keeps the owner and the ACL (no client EXECUTE, as in 207).
-- ---------------------------------------------------------------------------
-- The one open WIP log of the stage for the organization's local today, locked (as M192/M195).
-- The stage WIP logs a write touches, locked together in id order (one lock step, after the order row):
--   * the open log of the current period, which receives new issues (unless p_need_current is false);
--     208: the current period is the one holding the organization's local date of now() (206 calendar);
--   * p_originals: the logs that bore the issues being reversed or returned (Codex P2, cross-period). A
--     reversal or return credits the log that was charged, never the current period's log, so a log is
--     never credited more than it was charged. An original log that is closed, or that cannot be named,
--     refuses the whole write; nothing is moved.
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
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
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
-- 3. rpc_transition_production_entry_206: take the 206 shared calendar lock before the order lock.
--    The approval now reads the calendar (section 2). The body is the 207 body (pinned in the preflight)
--    with one line inserted on the pinned text; owner, ACL, SECURITY DEFINER and search_path are those of
--    the existing function (CREATE OR REPLACE from its own pg_get_functiondef), as 207 did for 206.
--    Every action (submit, withdraw, approve, reject) takes it: shared locks do not block each other, only
--    a calendar or late-window write (exclusive), which is what 206 intends for every attributing path.
-- ---------------------------------------------------------------------------
DO $transition$
DECLARE
  c_sig CONSTANT text := 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)';
  c_old CONSTANT text := E'  PERFORM wardah_internal.mfg_production_lock_mo_206(v_mo);\n';
  c_new CONSTANT text := E'  -- 208: the approval reads the 206 calendar (WIP log by local date); calendar lock first, as 206 orders it.\n'
                      || E'  PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id);\n'
                      || E'  PERFORM wardah_internal.mfg_production_lock_mo_206(v_mo);\n';
  v_src text;
  v_new text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_old, ''))) / length(c_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M208_TRANSITION_BODY_UNEXPECTED';
  END IF;
  v_new := replace(v_src, c_old, c_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M208_TRANSITION_BODY_NOT_WRITTEN';
  END IF;
END
$transition$;

-- ---------------------------------------------------------------------------
-- 4. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_src text;
  v_sig text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
  WHERE oid = 'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure;
  IF position('CURRENT_DATE' IN v_src) > 0
     OR position('wardah_internal.mfg_issue_local_date_208(p_org, now())' IN v_src) = 0 THEN
    RAISE EXCEPTION 'M208_POSTFLIGHT_LOCK_WIP_BODY';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc
  WHERE oid = 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure;
  IF position(E'PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id);\n  PERFORM wardah_internal.mfg_production_lock_mo_206(v_mo);' IN v_src) = 0
     OR v_src NOT LIKE '%mfg_backflush_on_approve_207%'
     OR NOT has_function_privilege('authenticated', 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', 'EXECUTE')
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure) THEN
    RAISE EXCEPTION 'M208_POSTFLIGHT_TRANSITION';
  END IF;
  FOREACH v_sig IN ARRAY ARRAY['wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)',
                               'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'] LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE')
       OR (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'M208_POSTFLIGHT_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
END
$postflight$;
