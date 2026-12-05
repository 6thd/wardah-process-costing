-- 212: Organization-local date and time for every stock movement and journal entry that defaults to "today"; a
-- server-generated insertion sequence for stock-ledger ordering; as-of stock balances by summation.
--
-- Decision: docs/db/GROUP_E_230_DECISION_PAPER.md هـ7 option 1 (OPEN-208-2) and the approved M212 design
-- docs/db/ORG_LOCAL_DATE_212_DESIGN.md (owner approval 2026-12-04 on e18556c5: Q1-Q5, entry_seq, the stricter
-- adjustment cancel, as-of balances by summing movements at their recorded values with no retroactive revaluation).
-- Runbook: docs/db/ORG_LOCAL_DATE_212_RUNBOOK.md.
--
-- Before 212 (after 211): Supabase sessions run with TimeZone = UTC, so every CURRENT_DATE / CURRENT_TIME fallback in
-- the stock and GL writers is the UTC day. A movement at 00:15 on the 1st in Riyadh is dated the previous day and
-- month, and is refused PERIOD_CLOSED once that month is closed. The stock-ledger posting_time defaults to the UTC
-- time, and the "latest row" readers order by posting_datetime, which is not the order the running balance was built in.
--
-- After 212:
--   1. wardah_internal.org_local_now_212(org, at) / org_local_date_212(org, at): the 206 calendar in force at `at`,
--      else organizations.timezone; refused when the calendar zone differs from the organization's
--      (ORG_TIMEZONE_CALENDAR_MISMATCH), when the zone is missing or not recognised (ORG_TIMEZONE_INVALID), or when
--      the organization does not exist (ORG_TIMEZONE_ORG_MISSING). No UTC or session-zone fallback. Recognised means
--      one thing everywhere (org_timezone_name_212): the trimmed name is in pg_timezone_names.
--      wardah_internal.mfg_issue_local_date_208 keeps its contract (the 206 calendar is required) and gains the
--      mismatch check by delegating to the 212 helper.
--   2. organizations.timezone is frozen (ORG_TIMEZONE_CHANGE_FROZEN). One exception: from a missing or unrecognised
--      zone to a recognised one, for an organization with no 206 calendar version. The calendar copies the
--      organization's zone, so a consistent change needs one concurrent operation; that path is a separate design.
--   3. stock_ledger_entries.entry_seq: nullable, set by a BEFORE INSERT trigger from a sequence on every insert (a
--      supplied value is ignored), unique, immutable (SLE_ENTRY_SEQ_IMMUTABLE); gaps are expected. Existing rows stay
--      NULL. Every insert happens inside a writer's product lock (191), so per product and warehouse the sequence
--      follows the order in which qty_after_transaction was computed. The same trigger sets posting_time to the
--      organization-local time.
--   4. Stock and GL writers use the organization's local date when the caller omits the date. The helper
--      org_posting_date_212 validates the zone even when it preserves an explicit date. Direct journal writes
--      also pass through zz_gl_entry_org_zone_guard_212 on INSERT and on UPDATE OF entry_date, org_id. The public
--      routes into G1/G3/G4 that defaulted their date to CURRENT_DATE (178: rpc_post_manual_event_journal,
--      rpc_post_manual_work_center_oh, rpc_reverse_manual_journal_entry) default to NULL instead (runbook §11).
--   5. rpc_cancel_stock_adjustment checks insertion order per product and warehouse. Historical rows (NULL
--      entry_seq) come first, ordered by posting_datetime and id. New rows follow in entry_seq order. A later
--      movement blocks cancellation (LATER_STOCK_MOVEMENT_EXISTS) even if its posting date is earlier.
--   6. For an as-of balance, posting_date determines which rows count. get_stock_balance_at_date sums actual_qty
--      and stock_value_difference through the requested date. At zero quantity it returns a zero rate and keeps
--      any residual value. The stock_ledger_entries block of rpc_subledger_gl_reconciliation sums the same values.
--      Both include cancelled originals and their reversals on their respective posting dates.
--      OPEN-212-3 tracks rounding drift (runbook §10). This migration preserves recorded values and does not
--      revalue earlier issues or change rounding.
--
-- Replaced function bodies (each pinned by md5(prosrc); textual edits keep owner, ACL, SECURITY DEFINER, search_path):
--   S1/S2 public.wardah_apply_stock_incoming (9 and 10 args), public.wardah_apply_stock_outgoing (8 and 9 args)
--   S3/G6 public.rpc_cancel_stock_adjustment(uuid,text)
--   S4    public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)                      (211 body)
--   S5    wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)
--   S6    public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)
--   S7    wardah_internal.mfg_issue_capture_manual_207()                               (211 body)
--   S8    public.rpc_manual_stock_movement_v2(jsonb)
--   S9    public.rpc_post_goods_receipt(jsonb)
--   S10   public.rpc_post_delivery_note(jsonb)
--   S11   public.rpc_create_stock_adjustment(jsonb)
--   G1    public.rpc_create_journal_entry(jsonb)                                       (179 contract kept)
--   G2    public.wardah_create_posted_voucher_gl(...)                                  (169 contract kept)
--   G3/G4 public.rpc_post_event_journal(...), public.rpc_post_work_center_oh(...)
--   G5    public.rpc_post_settlement(jsonb)
--   G7    public.rpc_create_matched_supplier_invoice_v149(jsonb)
--         wardah_internal.mfg_issue_local_date_208(uuid,timestamptz)                    full body
--         public.get_stock_balance_at_date(uuid,uuid,date)                             full body
--         public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])              (81/183 chain; one block)
--         public.rpc_post_manual_event_journal(...), public.rpc_post_manual_work_center_oh(...)  (178; date default only)
--         public.rpc_reverse_manual_journal_entry(uuid,text,date)                      (178; date default + one line)
-- Deliberately unchanged: column defaults (OPEN-212-1), non-accounting dates (payroll run_date, settlement
-- termination_date), the UI (separate PR after apply). No data change: no row is read-and-rewritten; existing
-- stock-ledger rows keep entry_seq NULL.
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regprocedure('wardah_internal.org_local_now_212(uuid,timestamp with time zone)') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.stock_ledger_entries'::regclass
                  AND attname = 'entry_seq' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'M212_ALREADY_APPLIED';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'M212_REQUIRES_M211';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_period_calendar_at_206(uuid,timestamp with time zone)') IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.organizations'::regclass
                      AND attname = 'timezone' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'M212_PREREQUISITE_MISSING';
  END IF;
  FOR v_pin IN
    SELECT * FROM (VALUES
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)', 'a3e6268c27d4069147335c37315c1d1d', 'S1_IN9'),
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)', '1a6d9f573266cf7c54c54041adddb5e4', 'S1_IN10'),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)', '8a26b1af651951203e57f4232dbbf74e', 'S2_OUT8'),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)', '2f5e86d40b332a0faf49a9b4761af683', 'S2_OUT9'),
      ('public.rpc_cancel_stock_adjustment(uuid,text)', 'a0f15a98ae2827830ddc24f271546847', 'S3_CANCEL_ADJ'),
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', '47d1565e25308507c2634c9677956f8e', 'S4_CONSUME'),
      ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', '99de3c5b04934ab97c943bdfff90d0a7', 'S5_BACKFLUSH'),
      ('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)', '8b8c8e585a6a7a9e7d61fea0de2aa970', 'S6_RETURN'),
      ('wardah_internal.mfg_issue_capture_manual_207()', 'f7018d7f868e7a9478e7445683110af2', 'S7_CAPTURE'),
      ('public.rpc_manual_stock_movement_v2(jsonb)', '249996c7446cb4a2e209e77e30951458', 'S8_MANUAL'),
      ('public.rpc_post_goods_receipt(jsonb)', 'b736483c01da88f45f5b7cd62107c1ff', 'S9_RECEIPT'),
      ('public.rpc_post_delivery_note(jsonb)', '75e018cdcfe6925de627dac44107175d', 'S10_DELIVERY'),
      ('public.rpc_create_stock_adjustment(jsonb)', 'b7b9e2c3623ad4ea053e19576e30f4e2', 'S11_CREATE_ADJ'),
      ('public.rpc_create_journal_entry(jsonb)', '9850606ba8212a9a04cd8b2c0ac2c482', 'G1_JOURNAL'),
      ('public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid)', '4d4b5ae839b5a89c3e8ca362b1d31a1c', 'G2_VOUCHER_GL'),
      ('public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)', '73444c7a60aad147ae2aab3170f1aeb7', 'G3_EVENT'),
      ('public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)', '19f07f06765875480c409c606407fb0a', 'G4_OH'),
      ('public.rpc_post_settlement(jsonb)', '33e4f6c7e35995d36c1fd0688d121d03', 'G5_SETTLEMENT'),
      ('public.rpc_create_matched_supplier_invoice_v149(jsonb)', 'fbd11d2df6b381b2eba2df1f9ae3c136', 'G7_SUPPLIER_INVOICE'),
      ('wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)', '358274a98bde744d17619c6c1648a692', 'LOCAL_DATE_208'),
      ('public.get_stock_balance_at_date(uuid,uuid,date)', '2c56d6d68cb44462fca49a8ad853e16d', 'BALANCE_AT_DATE'),
      ('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])', '4b08d6549a477ea44756307f7e687fec', 'RECONCILIATION'),
      ('public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)', '69bc46fa731ee6e5fd8b8286b3797f11', 'G3_PUBLIC_EVENT'),
      ('public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)', '37d8350b8f49b5810ddca27745d15f9c', 'G4_PUBLIC_OH'),
      ('public.rpc_reverse_manual_journal_entry(uuid,text,date)', '709bfc3a408aa8664d4cc87d98b3eaee', 'G1_PUBLIC_REVERSAL')
    ) AS t(sig, md5, tag)
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M212_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
END
$preflight$;

-- Owner, ACL, SECURITY DEFINER and search_path of the replaced functions, compared in the postflight. A plain session
-- temp table (the fresh-DB chain runner applies 206+ statement by statement in autocommit); the postflight drops it.
DROP TABLE IF EXISTS pg_temp.m212_preimage;
CREATE TEMP TABLE m212_preimage AS
SELECT p.oid, p.proowner, p.proacl, p.prosecdef, p.proconfig
FROM pg_proc p
WHERE p.oid IN (
  to_regprocedure('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)'),
  to_regprocedure('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)'),
  to_regprocedure('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)'),
  to_regprocedure('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)'),
  to_regprocedure('public.rpc_cancel_stock_adjustment(uuid,text)'),
  to_regprocedure('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'),
  to_regprocedure('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)'),
  to_regprocedure('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)'),
  to_regprocedure('wardah_internal.mfg_issue_capture_manual_207()'),
  to_regprocedure('public.rpc_manual_stock_movement_v2(jsonb)'),
  to_regprocedure('public.rpc_post_goods_receipt(jsonb)'),
  to_regprocedure('public.rpc_post_delivery_note(jsonb)'),
  to_regprocedure('public.rpc_create_stock_adjustment(jsonb)'),
  to_regprocedure('public.rpc_create_journal_entry(jsonb)'),
  to_regprocedure('public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid)'),
  to_regprocedure('public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)'),
  to_regprocedure('public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)'),
  to_regprocedure('public.rpc_post_settlement(jsonb)'),
  to_regprocedure('public.rpc_create_matched_supplier_invoice_v149(jsonb)'),
  to_regprocedure('wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)'),
  to_regprocedure('public.get_stock_balance_at_date(uuid,uuid,date)'),
  to_regprocedure('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])'),
  to_regprocedure('public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)'),
  to_regprocedure('public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)'),
  to_regprocedure('public.rpc_reverse_manual_journal_entry(uuid,text,date)'));

-- ---------------------------------------------------------------------------
-- 1. The organization-local clock. Callers are SECURITY DEFINER writers (and the 208 helper); no client EXECUTE.
--    One criterion for a usable zone (design §4.1; review of 2026-12-05, R2): the name with blanks trimmed is a name in
--    pg_catalog.pg_timezone_names. The same rule is in the 204/206 writers, the 212 freeze trigger (written inline
--    there, see §2) and the readiness report. AT TIME ZONE alone is not the rule: it also accepts POSIX specifications
--    ('UTC+3' is three hours WEST of UTC) and other spellings of a listed name ('asia/riyadh').
--    Cost: one scan of pg_timezone_names per call (about 7 ms on PostgreSQL 17; runbook §10).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.org_timezone_name_212(p_tz text)
RETURNS text LANGUAGE sql STABLE SET search_path = ''
AS $fn$ SELECT z.name FROM pg_catalog.pg_timezone_names z WHERE z.name = NULLIF(pg_catalog.btrim(p_tz), '') $fn$;
REVOKE ALL ON FUNCTION wardah_internal.org_timezone_name_212(text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION wardah_internal.org_local_now_212(p_org uuid, p_at timestamptz)
RETURNS timestamp LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE
  v_org_tz text;
  v_cal wardah_internal.mfg_period_calendars_206;
  v_tz text;
  v_local timestamp;
BEGIN
  IF p_org IS NULL OR p_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ORG_TIMEZONE_ORG_MISSING';
  END IF;
  SELECT NULLIF(btrim(o.timezone), '') INTO v_org_tz FROM public.organizations o WHERE o.id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ORG_TIMEZONE_ORG_MISSING';
  END IF;
  v_cal := wardah_internal.mfg_period_calendar_at_206(p_org, p_at);
  IF v_cal.id IS NOT NULL THEN
    IF v_cal.timezone IS DISTINCT FROM v_org_tz THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ORG_TIMEZONE_CALENDAR_MISMATCH',
        HINT = 'The 206 calendar version in force and organizations.timezone name different zones.';
    END IF;
    v_tz := v_cal.timezone;
  ELSE
    v_tz := v_org_tz;
  END IF;
  IF v_tz IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ORG_TIMEZONE_INVALID',
      HINT = 'organizations.timezone is empty; there is no UTC fallback (decision E7).';
  END IF;
  IF wardah_internal.org_timezone_name_212(v_tz) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ORG_TIMEZONE_INVALID',
      HINT = 'organizations.timezone is not a name in pg_timezone_names; there is no UTC fallback (decision E7).';
  END IF;
  v_local := p_at AT TIME ZONE v_tz;
  RETURN v_local;
END
$fn$;

CREATE FUNCTION wardah_internal.org_local_date_212(p_org uuid, p_at timestamptz)
RETURNS date LANGUAGE sql STABLE SET search_path = ''
AS $fn$ SELECT (wardah_internal.org_local_now_212(p_org, p_at))::date $fn$;

REVOKE ALL ON FUNCTION wardah_internal.org_local_now_212(uuid, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.org_local_date_212(uuid, timestamptz) FROM PUBLIC, anon, authenticated, service_role;

-- The posting date of a writer: the caller's explicit date, or the organization-local "today". The zone is checked in
-- both cases (review R1): an explicit date never bypasses ORG_TIMEZONE_INVALID or ORG_TIMEZONE_CALENDAR_MISMATCH.
-- Every writer edited in §4 resolves its date through this function instead of COALESCE(explicit, helper).
CREATE FUNCTION wardah_internal.org_posting_date_212(p_org uuid, p_date date)
RETURNS date LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE
  v_today date;
BEGIN
  v_today := wardah_internal.org_local_date_212(p_org, now());
  RETURN COALESCE(p_date, v_today);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.org_posting_date_212(uuid, date) FROM PUBLIC, anon, authenticated, service_role;

-- The 208 helper keeps its contract (the 206 calendar is required: the WIP log is a calendar period) and returns the
-- same day as the 212 helper, which adds the calendar/organization zone check.
CREATE OR REPLACE FUNCTION wardah_internal.mfg_issue_local_date_208(p_org uuid, p_at timestamp with time zone)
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
  -- 212: the zone check (calendar = organization) and the date come from the one organization-local clock.
  RETURN wardah_internal.org_local_date_212(p_org, p_at);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 2. Freeze organizations.timezone (design §4.2).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.org_timezone_freeze_212()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $fn$
BEGIN
  IF NEW.timezone IS NOT DISTINCT FROM OLD.timezone THEN
    RETURN NEW;
  END IF;
  -- The one exception: an organization whose zone is missing or unrecognised (all its stock and GL writes are refused)
  -- and that has no 206 calendar version may be given a recognised zone. Checked step by step so that a change of a
  -- valid zone is refused before anything outside pg_catalog is read: a client session (which has no access to
  -- wardah_internal) gets ORG_TIMEZONE_CHANGE_FROZEN, never a privilege error.
  -- The §1 criterion, written inline (wardah_internal.org_timezone_name_212 is not readable by a client session).
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name = NULLIF(pg_catalog.btrim(OLD.timezone), '')) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ORG_TIMEZONE_CHANGE_FROZEN',
      HINT = 'The organization''s zone dates its stock movements, entries and 206 calendar; a change needs the separate concurrent change path (M212 design §9.3).';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name = NULLIF(pg_catalog.btrim(NEW.timezone), '')) THEN
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_period_calendars_206 c WHERE c.org_id = OLD.id) THEN
        RETURN NEW;
      END IF;
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;  -- a client session cannot prove there is no calendar: refused below (the operator path is the owner's)
    END;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ORG_TIMEZONE_CHANGE_FROZEN',
    HINT = 'The organization''s zone dates its stock movements, entries and 206 calendar; a change needs the separate concurrent change path (M212 design §9.3).';
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.org_timezone_freeze_212() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER zz_org_timezone_freeze_212
  BEFORE UPDATE OF timezone ON public.organizations
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.org_timezone_freeze_212();

-- ---------------------------------------------------------------------------
-- 3. stock_ledger_entries.entry_seq and the local posting_time (design §4.3).
--    Added with no default, so no existing row is written; every new row gets its number from the BEFORE INSERT trigger.
-- ---------------------------------------------------------------------------
CREATE SEQUENCE wardah_internal.sle_entry_seq_212 AS bigint NO CYCLE;
REVOKE ALL ON SEQUENCE wardah_internal.sle_entry_seq_212 FROM PUBLIC, anon, authenticated, service_role;

ALTER TABLE public.stock_ledger_entries ADD COLUMN entry_seq bigint;
COMMENT ON COLUMN public.stock_ledger_entries.entry_seq IS
  'M212: server-generated insertion order (BEFORE INSERT trigger, under the writer''s product lock). Unique, immutable, gaps expected; NULL for rows before 212.';
CREATE UNIQUE INDEX stock_ledger_entries_entry_seq_212_uq
  ON public.stock_ledger_entries (entry_seq) WHERE entry_seq IS NOT NULL;
CREATE INDEX stock_ledger_entries_bin_entry_seq_212_idx
  ON public.stock_ledger_entries (org_id, product_id, warehouse_id, entry_seq) WHERE entry_seq IS NOT NULL;

CREATE FUNCTION wardah_internal.sle_entry_seq_local_time_212()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $fn$
BEGIN
  NEW.entry_seq := nextval('wardah_internal.sle_entry_seq_212');
  NEW.posting_time := (wardah_internal.org_local_now_212(NEW.org_id, now()))::time;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.sle_entry_seq_local_time_212() FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION wardah_internal.sle_entry_seq_immutable_212()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $fn$
BEGIN
  IF NEW.entry_seq IS DISTINCT FROM OLD.entry_seq THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'SLE_ENTRY_SEQ_IMMUTABLE';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.sle_entry_seq_immutable_212() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER zz_sle_entry_seq_local_time_212
  BEFORE INSERT ON public.stock_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.sle_entry_seq_local_time_212();
CREATE TRIGGER zz_sle_entry_seq_immutable_212
  BEFORE UPDATE ON public.stock_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.sle_entry_seq_immutable_212();

-- ---------------------------------------------------------------------------
-- 4. Writers: textual edits of each function's own definition (pg_get_functiondef keeps owner, ACL, SECURITY
--    DEFINER and search_path). Each edit is [old, new, expected occurrences]; any other count stops 212.
-- ---------------------------------------------------------------------------
DO $edits$
DECLARE
  v_sig text;
  v_src text;
  v_def text;
  v_new text;
  v_edit record;
  v_edits jsonb;
  v_today_in constant text := 'COALESCE(p_posting_date, CURRENT_DATE)';
  v_today_in_new constant text := 'wardah_internal.org_posting_date_212(p_org, p_posting_date)';
BEGIN
  FOR v_sig, v_edits IN
    SELECT * FROM (VALUES
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)',
        jsonb_build_array(jsonb_build_array(v_today_in, v_today_in_new, 2))),
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)',
        jsonb_build_array(jsonb_build_array(v_today_in, v_today_in_new, 2))),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)',
        jsonb_build_array(jsonb_build_array(v_today_in, v_today_in_new, 1))),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)',
        jsonb_build_array(jsonb_build_array(v_today_in, v_today_in_new, 1))),
      ('public.rpc_cancel_stock_adjustment(uuid,text)', jsonb_build_array(
        jsonb_build_array('v_sle.product_id, v_sle.warehouse_id, CURRENT_DATE,',
                          'v_sle.product_id, v_sle.warehouse_id, wardah_internal.org_local_date_212(v_adj.org_id, now()),', 1),
        jsonb_build_array('''entry_date'', CURRENT_DATE,',
                          '''entry_date'', wardah_internal.org_local_date_212(v_adj.org_id, now()),', 1),
        jsonb_build_array('    ORDER BY posting_datetime DESC, id DESC',
                          '    ORDER BY (entry_seq IS NOT NULL) DESC, COALESCE(entry_seq, 0) DESC, posting_datetime DESC, id DESC', 1),
        jsonb_build_array('AND (later.posting_datetime, later.id) > (v_sle.posting_datetime, v_sle.id)',
                          'AND (later.entry_seq IS NOT NULL, COALESCE(later.entry_seq, 0), later.posting_datetime, later.id)'
                          || ' > (v_sle.entry_seq IS NOT NULL, COALESCE(v_sle.entry_seq, 0), v_sle.posting_datetime, v_sle.id)', 1),
        jsonb_build_array('AND (prev.posting_datetime, prev.id) < (v_sle.posting_datetime, v_sle.id)',
                          'AND (prev.entry_seq IS NOT NULL, COALESCE(prev.entry_seq, 0), prev.posting_datetime, prev.id)'
                          || ' < (v_sle.entry_seq IS NOT NULL, COALESCE(v_sle.entry_seq, 0), v_sle.posting_datetime, v_sle.id)', 1),
        jsonb_build_array('ORDER BY prev.posting_datetime DESC, prev.id DESC',
                          'ORDER BY (prev.entry_seq IS NOT NULL) DESC, COALESCE(prev.entry_seq, 0) DESC, prev.posting_datetime DESC, prev.id DESC', 1))),
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', jsonb_build_array(
        jsonb_build_array('''Material Consumption'',p_mo_id,v_mo_number,CURRENT_DATE,v_consumption_id',
                          '''Material Consumption'',p_mo_id,v_mo_number,wardah_internal.org_local_date_212(v_org,now()),v_consumption_id', 1))),
      ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', jsonb_build_array(
        jsonb_build_array('CURRENT_DATE', 'wardah_internal.org_local_date_212(p_org, now())', 4))),
      ('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)', jsonb_build_array(
        jsonb_build_array('CURRENT_DATE', 'wardah_internal.org_local_date_212(p_org_id, now())', 2))),
      ('wardah_internal.mfg_issue_capture_manual_207()', jsonb_build_array(
        jsonb_build_array('COALESCE(NEW.consumption_date, now())::date',
                          'wardah_internal.org_local_date_212(NEW.org_id, COALESCE(NEW.consumption_date, now()))', 1))),
      ('public.rpc_manual_stock_movement_v2(jsonb)', jsonb_build_array(
        jsonb_build_array(',CURRENT_DATE);', ',wardah_internal.org_local_date_212(v_org,now()));', 2))),
      ('public.rpc_post_goods_receipt(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload->>''receipt_date'','''')::date,CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org,NULLIF(p_payload->>''receipt_date'','''')::date)', 1))),
      ('public.rpc_post_delivery_note(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload->>''delivery_date'','''')::date,CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org,NULLIF(p_payload->>''delivery_date'','''')::date)', 1))),
      ('public.rpc_create_stock_adjustment(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload ->> ''adjustment_date'', '''')::date, CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org, NULLIF(p_payload ->> ''adjustment_date'', '''')::date)', 1))),
      ('public.rpc_create_journal_entry(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload ->> ''entry_date'', '''')::date, CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org, NULLIF(p_payload ->> ''entry_date'', '''')::date)', 1))),
      ('public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid)', jsonb_build_array(
        jsonb_build_array('coalesce(p_entry_date, current_date)',
                          'wardah_internal.org_posting_date_212(p_org, p_entry_date)', 5))),
      ('public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)', jsonb_build_array(
        jsonb_build_array('COALESCE(p_jv_date, CURRENT_DATE)', 'wardah_internal.org_posting_date_212(v_org, p_jv_date)', 1))),
      ('public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)', jsonb_build_array(
        jsonb_build_array('COALESCE(p_jv_date, CURRENT_DATE)', 'wardah_internal.org_posting_date_212(v_org, p_jv_date)', 1))),
      ('public.rpc_post_settlement(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload->>''entry_date'','''')::date, CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org, NULLIF(p_payload->>''entry_date'','''')::date)', 1))),
      ('public.rpc_create_matched_supplier_invoice_v149(jsonb)', jsonb_build_array(
        jsonb_build_array('COALESCE(NULLIF(p_payload ->> ''invoice_date'', '''')::date, CURRENT_DATE)',
                          'wardah_internal.org_posting_date_212(v_org, NULLIF(p_payload ->> ''invoice_date'', '''')::date)', 1))),
      -- As-of inventory value for the reconciliation: the sum of recorded value changes dated on or before the date.
      ('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])', jsonb_build_array(
        jsonb_build_array(
          E'            SELECT COALESCE(SUM(stock_value), 0), ''stock_ledger_entries''\n'
          || E'            INTO v_sub_inventory, v_sub_inventory_source\n'
          || E'            FROM (\n'
          || E'                SELECT DISTINCT ON (product_id, warehouse_id) stock_value\n'
          || E'                FROM stock_ledger_entries\n'
          || E'                WHERE org_id = v_org\n'
          || E'                  AND posting_date <= p_as_of_date\n'
          || E'                  AND COALESCE(is_cancelled, FALSE) = FALSE\n'
          || E'                ORDER BY product_id, warehouse_id, posting_datetime DESC\n'
          || E'            ) latest;',
          E'            -- 212: the as-of value is the sum of the recorded value changes dated on or before the date, over\n'
          || E'            -- every row (a cancelled original is offset by its active reversal row); no "latest row" reading.\n'
          || E'            SELECT COALESCE(SUM(stock_value_difference), 0), ''stock_ledger_entries''\n'
          || E'            INTO v_sub_inventory, v_sub_inventory_source\n'
          || E'            FROM stock_ledger_entries\n'
          || E'            WHERE org_id = v_org\n'
          || E'              AND posting_date <= p_as_of_date;', 1)))
    ) AS t(sig, edits)
  LOOP
    SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'M212_BODY_UNEXPECTED: %', v_sig;
    END IF;
    v_new := v_src;
    FOR v_edit IN SELECT e->>0 AS old, e->>1 AS new, (e->>2)::int AS n FROM jsonb_array_elements(v_edits) e LOOP
      IF (length(v_new) - length(replace(v_new, v_edit.old, ''))) / length(v_edit.old) <> v_edit.n THEN
        RAISE EXCEPTION 'M212_EDIT_ANCHOR_UNEXPECTED: % / %', v_sig, left(v_edit.old, 60);
      END IF;
      v_new := replace(v_new, v_edit.old, v_edit.new);
    END LOOP;
    EXECUTE replace(v_def, v_src, v_new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(v_sig)) IS DISTINCT FROM v_new THEN
      RAISE EXCEPTION 'M212_BODY_NOT_WRITTEN: %', v_sig;
    END IF;
  END LOOP;
END
$edits$;

-- ---------------------------------------------------------------------------
-- 4b. Public routes into the GL writers (official review of 08f4187d, C1): an omitted date must reach the writer as
--     NULL, not as the UTC day. The 178 adapters rpc_post_manual_event_journal / rpc_post_manual_work_center_oh declared
--     p_jv_date DEFAULT CURRENT_DATE and passed it to G3/G4 as an explicit date; rpc_reverse_manual_journal_entry
--     declared p_reversal_date DEFAULT CURRENT_DATE, checked the period with it and passed it to G1. The defaults become
--     NULL (same signatures, so callers and grants are unchanged), and the reversal resolves its date once through
--     org_posting_date_212 (explicit kept, zone validated) before the period check. Each edit is [old, new, expected
--     occurrences] on the header (outside the body) or the body; any other count stops 212.
-- ---------------------------------------------------------------------------
DO $public_dates$
DECLARE
  v_sig text;
  v_src text;
  v_def text;
  v_new text;
  v_head text;
  v_edit record;
  v_head_edits jsonb;
  v_body_edits jsonb;
  c_jv constant jsonb := jsonb_build_array(jsonb_build_array('p_jv_date date DEFAULT CURRENT_DATE', 'p_jv_date date DEFAULT NULL::date', 1));
BEGIN
  FOR v_sig, v_head_edits, v_body_edits IN
    SELECT * FROM (VALUES
      ('public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)', c_jv, '[]'::jsonb),
      ('public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)', c_jv, '[]'::jsonb),
      ('public.rpc_reverse_manual_journal_entry(uuid,text,date)',
        jsonb_build_array(jsonb_build_array('p_reversal_date date DEFAULT CURRENT_DATE', 'p_reversal_date date DEFAULT NULL::date', 1)),
        jsonb_build_array(jsonb_build_array(
          E'  PERFORM public.assert_period_open(v_original.org_id,p_reversal_date);',
          E'  -- 212: an omitted date is the organization-local day; an explicit one is kept (the zone is validated either way).\n'
          || E'  p_reversal_date := wardah_internal.org_posting_date_212(v_original.org_id, p_reversal_date);\n'
          || E'  PERFORM public.assert_period_open(v_original.org_id,p_reversal_date);', 1)))
    ) AS t(sig, head_edits, body_edits)
  LOOP
    SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'M212_BODY_UNEXPECTED: %', v_sig;
    END IF;
    v_head := replace(v_def, v_src, chr(1));
    FOR v_edit IN SELECT e->>0 AS old, e->>1 AS new, (e->>2)::int AS n FROM jsonb_array_elements(v_head_edits) e LOOP
      IF (length(v_head) - length(replace(v_head, v_edit.old, ''))) / length(v_edit.old) <> v_edit.n THEN
        RAISE EXCEPTION 'M212_EDIT_ANCHOR_UNEXPECTED: % / %', v_sig, left(v_edit.old, 60);
      END IF;
      v_head := replace(v_head, v_edit.old, v_edit.new);
    END LOOP;
    v_new := v_src;
    FOR v_edit IN SELECT e->>0 AS old, e->>1 AS new, (e->>2)::int AS n FROM jsonb_array_elements(v_body_edits) e LOOP
      IF (length(v_new) - length(replace(v_new, v_edit.old, ''))) / length(v_edit.old) <> v_edit.n THEN
        RAISE EXCEPTION 'M212_EDIT_ANCHOR_UNEXPECTED: % / %', v_sig, left(v_edit.old, 60);
      END IF;
      v_new := replace(v_new, v_edit.old, v_edit.new);
    END LOOP;
    EXECUTE replace(v_head, chr(1), v_new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(v_sig)) IS DISTINCT FROM v_new
       OR pg_get_function_arguments(to_regprocedure(v_sig)) ~* 'CURRENT_DATE' THEN
      RAISE EXCEPTION 'M212_BODY_NOT_WRITTEN: %', v_sig;
    END IF;
  END LOOP;
END
$public_dates$;

-- ---------------------------------------------------------------------------
-- 5. Balance at a date: the sum of the movements dated on or before it, at their recorded values (design §4.3 item 4).
--    Same signature, language, SECURITY INVOKER, search_path and ACL as before. No row when the product has no
--    movement in the warehouse up to the date (as before). The rate is value / quantity; with a zero quantity the rate
--    is 0 and the value is returned as summed, so a residual value is never hidden and nothing divides by zero.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_stock_balance_at_date(p_product_id uuid, p_warehouse_id uuid, p_posting_date date)
 RETURNS TABLE(quantity numeric, valuation_rate numeric, stock_value numeric)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
    -- 212: sum, not the "latest" row. qty_after_transaction is cumulative in insertion order, while a balance at a
    -- date is a question in posting-date order; a movement dated earlier but entered later makes any single row wrong.
    -- Every row counts, a cancelled original included: its cancel inserted an active reversal row that offsets it.
    RETURN QUERY
    SELECT
        SUM(sle.actual_qty) AS quantity,
        CASE WHEN SUM(sle.actual_qty) = 0 THEN 0::numeric
             ELSE SUM(sle.stock_value_difference) / SUM(sle.actual_qty) END AS valuation_rate,
        SUM(sle.stock_value_difference) AS stock_value
    FROM stock_ledger_entries sle
    WHERE sle.product_id = p_product_id
      AND sle.warehouse_id = p_warehouse_id
      AND sle.posting_date <= p_posting_date
    HAVING count(*) > 0;
END;
$function$;

-- ---------------------------------------------------------------------------
-- 5b. Every journal entry, whatever writer inserts it and whether its date is explicit (review R1): the organization's zone
-- must be usable when an entry is written or its date or organization changes. The stock ledger has the same check
-- through zz_sle_entry_seq_local_time_212. SECURITY DEFINER so that any inserting role gets the ORG_TIMEZONE_* error
-- itself (gl_entries is writable by authenticated and service_role under 178's guards), not a privilege error. Defined
-- after the dynamic writer edits of §4 so that its REVOKE is the last word on its ACL.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.gl_entry_org_zone_guard_212()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
BEGIN
  PERFORM wardah_internal.org_local_now_212(NEW.org_id, now());
  RETURN NEW;
END
$fn$;
CREATE TRIGGER zz_gl_entry_org_zone_guard_212
  BEFORE INSERT OR UPDATE OF entry_date, org_id ON public.gl_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.gl_entry_org_zone_guard_212();
-- The REVOKE follows the CREATE TRIGGER (same transaction) so that it is the last statement on the function's ACL.
REVOKE ALL ON FUNCTION wardah_internal.gl_entry_org_zone_guard_212() FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_sig text;
  v_src text;
  v_n integer;
BEGIN
  IF EXISTS (SELECT 1 FROM m212_preimage a JOIN pg_proc p ON p.oid = a.oid
             WHERE (p.proowner, p.proacl, p.prosecdef, p.proconfig) IS DISTINCT FROM
                   (a.proowner, a.proacl, a.prosecdef, a.proconfig))
     OR (SELECT count(*) FROM m212_preimage) <> 25 THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_ACL_OR_SECURITY_DRIFT';
  END IF;
  -- No UTC "today" left in the writers; the settlement keeps one (termination_date, non-accounting).
  FOR v_sig, v_n IN SELECT * FROM (VALUES
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)', 0),
      ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)', 0),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)', 0),
      ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)', 0),
      ('public.rpc_cancel_stock_adjustment(uuid,text)', 0),
      ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 0),
      ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', 0),
      ('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)', 0),
      ('wardah_internal.mfg_issue_capture_manual_207()', 0),
      ('public.rpc_manual_stock_movement_v2(jsonb)', 0),
      ('public.rpc_post_goods_receipt(jsonb)', 0),
      ('public.rpc_post_delivery_note(jsonb)', 0),
      ('public.rpc_create_stock_adjustment(jsonb)', 0),
      ('public.rpc_create_journal_entry(jsonb)', 0),
      ('public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid)', 0),
      ('public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)', 0),
      ('public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)', 0),
      ('public.rpc_post_settlement(jsonb)', 1),
      ('public.rpc_create_matched_supplier_invoice_v149(jsonb)', 0)) AS t(s, n)
  LOOP
    SELECT upper(prosrc) INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_src) - length(replace(v_src, 'CURRENT_DATE', ''))) / length('CURRENT_DATE') <> v_n
       OR position('NOW())::DATE' IN v_src) > 0
       OR (position('WARDAH_INTERNAL.ORG_LOCAL_DATE_212(' IN v_src) = 0 AND position('WARDAH_INTERNAL.ORG_POSTING_DATE_212(' IN v_src) = 0)
       -- Review R1: no explicit date may short-circuit the zone guard (COALESCE(explicit, helper)).
       OR v_src ~ 'COALESCE\((?:[^()]|\([^()]*\))*,\s*WARDAH_INTERNAL\.ORG_LOCAL_DATE_212\(' THEN
      RAISE EXCEPTION 'M212_POSTFLIGHT_DATE_SOURCE: %', v_sig;
    END IF;
  END LOOP;
  -- Official review C1: no public route into the GL writers defaults its date to the UTC day.
  FOREACH v_sig IN ARRAY ARRAY['public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)',
                               'public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)',
                               'public.rpc_reverse_manual_journal_entry(uuid,text,date)'] LOOP
    IF pg_get_function_arguments(to_regprocedure(v_sig)) ~* 'CURRENT_DATE' THEN
      RAISE EXCEPTION 'M212_POSTFLIGHT_PUBLIC_DATE_DEFAULT: %', v_sig;
    END IF;
  END LOOP;
  IF position('p_reversal_date := wardah_internal.org_posting_date_212(v_original.org_id, p_reversal_date);' IN
              (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_reverse_manual_journal_entry(uuid,text,date)'::regprocedure))
     NOT BETWEEN 1 AND position('PERFORM public.assert_period_open(v_original.org_id,p_reversal_date);' IN
              (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_reverse_manual_journal_entry(uuid,text,date)'::regprocedure)) THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_PUBLIC_DATE_DEFAULT: reversal date';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.rpc_cancel_stock_adjustment(uuid,text)'::regprocedure;
  IF position('posting_datetime, later.id) > (v_sle.posting' IN v_src) > 0
     OR position('COALESCE(later.entry_seq, 0)' IN v_src) = 0 OR position('COALESCE(prev.entry_seq, 0)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_CANCEL_ORDER';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])'::regprocedure;
  IF position('SUM(stock_value_difference)' IN v_src) = 0 OR position('DISTINCT ON (product_id, warehouse_id) stock_value' IN v_src) > 0
     OR position('wardah_178_assert_permission' IN v_src) = 0 THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_RECONCILIATION';
  END IF;
  -- Internal objects: no client access.
  FOREACH v_sig IN ARRAY ARRAY['wardah_internal.org_local_now_212(uuid,timestamp with time zone)',
                               'wardah_internal.org_timezone_name_212(text)',
                               'wardah_internal.org_posting_date_212(uuid,date)',
                               'wardah_internal.gl_entry_org_zone_guard_212()',
                               'wardah_internal.org_local_date_212(uuid,timestamp with time zone)',
                               'wardah_internal.org_timezone_freeze_212()',
                               'wardah_internal.sle_entry_seq_local_time_212()',
                               'wardah_internal.sle_entry_seq_immutable_212()',
                               'wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)'] LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'M212_POSTFLIGHT_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
  IF has_sequence_privilege('authenticated', 'wardah_internal.sle_entry_seq_212', 'USAGE')
     OR has_sequence_privilege('service_role', 'wardah_internal.sle_entry_seq_212', 'USAGE') THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_SEQUENCE_EXPOSED';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled = 'O' AND (tgrelid, tgname, tgfoid) IN (
        ('public.stock_ledger_entries'::regclass, 'zz_sle_entry_seq_local_time_212', 'wardah_internal.sle_entry_seq_local_time_212()'::regprocedure),
        ('public.stock_ledger_entries'::regclass, 'zz_sle_entry_seq_immutable_212', 'wardah_internal.sle_entry_seq_immutable_212()'::regprocedure),
        ('public.organizations'::regclass, 'zz_org_timezone_freeze_212', 'wardah_internal.org_timezone_freeze_212()'::regprocedure),
        ('public.gl_entries'::regclass, 'zz_gl_entry_org_zone_guard_212', 'wardah_internal.gl_entry_org_zone_guard_212()'::regprocedure))) <> 4 THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_TRIGGERS';
  END IF;
  -- No existing stock-ledger row was numbered.
  IF EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE entry_seq IS NOT NULL) THEN
    RAISE EXCEPTION 'M212_POSTFLIGHT_HISTORY_NUMBERED';
  END IF;
END
$postflight$;
DROP TABLE pg_temp.m212_preimage;
