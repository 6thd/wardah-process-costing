-- 210: Accounting period permissions (#162) — exact keys for generating periods and changing their status,
-- direct writes on accounting_periods closed, every effective change audited.
--
-- Decision: docs/db/GROUP_E_230_DECISION_PAPER.md (owner-approved at 567b23ef, merged through #343 as 459e1104),
-- هـ3 option 2 ("no reopening for manufacturing; close #162 before any manufacturing posting") and numbering row 210.
-- Issue #162 lists the required design; acceptance (ج) and (د) of E3 are proven here. Runbook:
-- docs/db/ACCOUNTING_PERIOD_RBAC_210_RUNBOOK.md.
--
-- Before 210 (baseline cutoff 189, unchanged by 190-209):
--   * rpc_generate_fiscal_periods(integer, uuid) and rpc_set_period_status(text, text, uuid) are SECURITY DEFINER,
--     granted to authenticated, and check nothing beyond tenant resolution: any active member can reopen a closed
--     period (not a permanently closed one).
--   * accounting_periods is granted ALL to anon, authenticated and service_role under a tenant-only ALL policy, so any
--     member can UPDATE a closed period back to open, or DELETE a period row and leave assert_period_open with no row
--     (fail-open by design).
--
-- After 210:
--   1. Four permission keys under the accounting module:
--        accounting.periods.generate         generate the 12 monthly periods of a year      has_permission
--        accounting.periods.close            open -> closed                                  has_permission
--        accounting.periods.reopen           closed -> open                                  explicit grant only
--        accounting.periods.permanent_close  open/closed -> permanently_closed               explicit grant only
--      "has_permission" keeps the existing Super Admin / Org Admin bypass of 170-174. "Explicit grant only" means an
--      active, unexpired role of the caller in that organization that holds the exact key, as M207/M209 check their
--      explicit keys (no Org Admin or Super Admin bypass). The two explicit keys join the exact-name-only list of
--      create_role_from_template, so no template wildcard grants them.
--   2. Both RPCs keep their signatures, return shapes, ACLs and existing errors, and add: an org-membership assertion
--      (also on the claim-based tenant path), the permission of the TARGET status checked before the period is read,
--      a row lock on the period (FOR UPDATE) for the status change, and one audit_logs row per effective change.
--      permanently_closed stays irreversible (PERIOD_LOCKED), now under the row lock.
--   3. accounting_periods: anon loses every privilege; authenticated and service_role keep SELECT only. The RPCs
--      (owner postgres) are the only client write path. The tenant RLS policy stays as it is (read isolation).
--   4. A row trigger refuses, even for the owner, any change to a permanently closed period's status or bounds,
--      any change to a closed period's bounds, deleting a period that is not open, and an open period (inserted, or
--      moved by an update of its organization or dates) that overlaps a closed or permanently closed one — it would
--      shadow it in assert_period_open; a statement trigger refuses TRUNCATE. rpc_generate_fiscal_periods refuses the
--      same overlap first with its own error. Owner maintenance that needs otherwise must be a reviewed migration.
--
-- Not changed: rpc_list_periods, assert_period_open (its fail-open on a missing period stays; manufacturing refuses a
-- missing period on its own path in 215), wardah_periods_org_col, has_permission and every 170-176 function,
-- wardah_is_sensitive_permission, gl_entries and its triggers, and every 204-209 object. No period row is changed.
-- Not in 210: the period-close guard for unsettled provisional receipts (217 replaces 210's function with a fingerprint,
-- paper ك5-5 item 4); a two-person rule for permanent close; a read key for listing periods.
--
-- Operational precondition (runbook §5): after 210, no one can reopen or permanently close a period until an org admin
-- creates a role with the explicit key and assigns it. Generating and closing keep working for Org Admins.
--
-- Transaction: runner-owned. Apply with psql --single-transaction; the file has no BEGIN/COMMIT.
SET LOCAL lock_timeout = '10s';

DO $preflight$
BEGIN
  IF EXISTS (SELECT 1 FROM public.permissions WHERE permission_key LIKE 'accounting.periods.%')
     OR to_regprocedure('wardah_internal.accounting_period_require_explicit_210(uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'M210_ALREADY_APPLIED';
  END IF;
  -- 210 follows 209 in the chain (paper §5: ordering only, no functional dependency).
  IF to_regclass('wardah_internal.mfg_stage_cost_calcs_209') IS NULL THEN
    RAISE EXCEPTION 'M210_REQUIRES_M209';
  END IF;
  IF to_regclass('public.accounting_periods') IS NULL
     OR to_regclass('public.audit_logs') IS NULL
     OR to_regprocedure('public.wardah_assert_org_member(uuid)') IS NULL
     OR to_regprocedure('public.has_permission(uuid,uuid,character varying)') IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.modules WHERE name = 'accounting') THEN
    RAISE EXCEPTION 'M210_PREREQUISITE_MISSING';
  END IF;
  IF public.wardah_periods_org_col() IS DISTINCT FROM 'org_id' THEN
    RAISE EXCEPTION 'M210_PERIODS_ORG_COLUMN_UNEXPECTED';
  END IF;
  -- The bodies replaced below, as defined by migration 79 and unchanged through 209.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.rpc_generate_fiscal_periods(integer,uuid)'))
     IS DISTINCT FROM '997f388edea9d777701a32d6ec65f9a5' THEN
    RAISE EXCEPTION 'M210_FROZEN_GENERATE_DRIFT';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.rpc_set_period_status(text,text,uuid)'))
     IS DISTINCT FROM '9ee29818dd728ac8953d18daec21c6b1' THEN
    RAISE EXCEPTION 'M210_FROZEN_SET_STATUS_DRIFT';
  END IF;
  -- The M209 body of create_role_from_template, edited in section 1b.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.create_role_from_template(uuid,uuid,character varying,uuid)'))
     IS DISTINCT FROM 'e3f909146094e5bf1e70005ea5bd86fe' THEN
    RAISE EXCEPTION 'M210_FROZEN_M209_TEMPLATE_DRIFT';
  END IF;
END
$preflight$;

-- ---------------------------------------------------------------------------
-- 1. Permission catalog.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id,resource,resource_ar,action,action_ar,
  permission_key,description,description_ar)
SELECT m.id,v.resource,v.resource_ar,v.action,v.action_ar,v.key,v.description,v.description_ar
FROM public.modules m CROSS JOIN (VALUES
  ('periods','الفترات المحاسبية','generate','توليد',
   'accounting.periods.generate',
   'Generate the twelve monthly accounting periods of a fiscal year',
   'توليد الفترات المحاسبية الشهرية الاثنتي عشرة لسنة مالية'),
  ('periods','الفترات المحاسبية','close','إغلاق',
   'accounting.periods.close',
   'Close an open accounting period',
   'إغلاق فترة محاسبية مفتوحة'),
  ('periods','الفترات المحاسبية','reopen','إعادة فتح',
   'accounting.periods.reopen',
   'Reopen a closed accounting period (explicit grant only)',
   'إعادة فتح فترة محاسبية مغلقة (منح صريح فقط)'),
  ('periods','الفترات المحاسبية','permanent_close','إقفال نهائي',
   'accounting.periods.permanent_close',
   'Permanently close an accounting period; irreversible (explicit grant only)',
   'إقفال فترة محاسبية نهائيًا بلا رجعة (منح صريح فقط)')
) v(resource,resource_ar,action,action_ar,key,description,description_ar)
WHERE m.name = 'accounting';

-- ---------------------------------------------------------------------------
-- 1b. Template expansion: the two explicit-grant keys join the exact-name-only list. The body is the M209 body
--     (pinned in the preflight) with exactly two edits; owner, ACL, SECURITY DEFINER and search_path are those of
--     the existing function (CREATE OR REPLACE from its own pg_get_functiondef).
-- ---------------------------------------------------------------------------
DO $template$
DECLARE
  c_sig CONSTANT text := 'public.create_role_from_template(uuid,uuid,character varying,uuid)';
  c_list_old CONSTANT text := E'''manufacturing.period_variances.approve'')';
  c_list_new CONSTANT text := E'''manufacturing.period_variances.approve'',\n                 ''accounting.periods.reopen'',\n                 ''accounting.periods.permanent_close'')';
  c_note_old CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207 and M209\n    -- only narrow template expansion above.';
  c_note_new CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209 and\n    -- M210 only narrow template expansion above.';
  v_src text;
  v_new text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_list_old, ''))) / length(c_list_old) <> 1
     OR (length(v_src) - length(replace(v_src, c_note_old, ''))) / length(c_note_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M210_TEMPLATE_BODY_UNEXPECTED';
  END IF;
  v_new := replace(replace(v_src, c_list_old, c_list_new), c_note_old, c_note_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M210_TEMPLATE_BODY_NOT_WRITTEN';
  END IF;
END
$template$;

-- ---------------------------------------------------------------------------
-- 2. Explicit-grant check (no Org Admin / Super Admin bypass), the M207 pattern with its own error name.
--    Internal helper: called only from the two SECURITY DEFINER RPCs below; no client may execute it.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.accounting_period_require_explicit_210(p_org uuid, p_key text)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $fn$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles ur
    JOIN public.roles r ON r.id = ur.role_id AND r.org_id = ur.org_id AND r.is_active IS TRUE
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
    JOIN public.user_organizations uo ON uo.user_id = ur.user_id AND uo.org_id = ur.org_id AND uo.is_active IS TRUE
    WHERE ur.user_id = auth.uid() AND ur.org_id = p_org AND p.permission_key = p_key
      AND (ur.expires_at IS NULL OR ur.expires_at > clock_timestamp())
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED: ' || p_key;
  END IF;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.accounting_period_require_explicit_210(uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 3. rpc_generate_fiscal_periods: same signature, result and errors; adds membership, accounting.periods.generate
--    and an audit row when at least one period is created. CREATE OR REPLACE keeps owner and ACL.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rpc_generate_fiscal_periods(p_year integer, p_tenant uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_org     UUID := wardah_org_id(p_tenant);
    v_col     TEXT := wardah_periods_org_col();
    v_month   INTEGER;
    v_start   DATE;
    v_end     DATE;
    v_code    TEXT;
    v_created INTEGER := 0;
    v_rows    INTEGER;
    v_codes   TEXT[] := ARRAY[]::TEXT[];
BEGIN
    IF v_org IS NULL THEN
        RAISE EXCEPTION 'TENANT_MISSING: تعذر تحديد هوية المؤسسة';
    END IF;
    -- [210] the claim-based tenant path is not membership-checked by wardah_org_id.
    PERFORM public.wardah_assert_org_member(v_org);
    IF v_col IS DISTINCT FROM 'org_id' THEN
        RAISE EXCEPTION 'PERIODS_TABLE_MISSING: جدول accounting_periods غير موجود أو بنيته غير معروفة';
    END IF;
    IF NOT public.has_permission(auth.uid(), v_org, 'accounting.periods.generate') THEN
        RAISE EXCEPTION USING ERRCODE = '42501',
          MESSAGE = 'ACCOUNTING_PERIOD_PERMISSION_DENIED: accounting.periods.generate';
    END IF;
    IF p_year IS NULL OR p_year < 2000 OR p_year > 2100 THEN
        RAISE EXCEPTION 'INVALID_YEAR: السنة المالية غير صالحة (%)', p_year;
    END IF;

    FOR v_month IN 1..12 LOOP
        v_start := make_date(p_year, v_month, 1);
        v_end   := (v_start + INTERVAL '1 month' - INTERVAL '1 day')::date;
        v_code  := to_char(v_start, 'YYYY-MM');

        -- [210] an existing code is skipped (as ON CONFLICT did); a new open month must not shadow a closed or permanently
        -- closed period of another code (a year or quarter row): assert_period_open takes the latest-starting covering
        -- period, so a new open month would reopen those dates without the reopen key. Refused, nothing written.
        IF EXISTS (SELECT 1 FROM accounting_periods WHERE org_id = v_org AND period_code = v_code) THEN
            CONTINUE;
        END IF;
        IF EXISTS (SELECT 1 FROM accounting_periods
                   WHERE org_id = v_org AND status <> 'open' AND start_date <= v_end AND end_date >= v_start) THEN
            RAISE EXCEPTION USING ERRCODE = '23P01',
              MESSAGE = 'ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN: ' || v_code;
        END IF;

        INSERT INTO accounting_periods
            (org_id, period_code, period_name, period_type,
             start_date, end_date, fiscal_year, status)
        VALUES (v_org, v_code, 'الفترة ' || v_code, 'month', v_start, v_end, p_year, 'open')
        ON CONFLICT DO NOTHING;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_created := v_created + v_rows;
        IF v_rows > 0 THEN
            v_codes := v_codes || v_code;
        END IF;
    END LOOP;

    IF v_created > 0 THEN
        INSERT INTO public.audit_logs (org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
        VALUES (v_org, auth.uid(), 'accounting.period.generate', 'accounting_period', p_year::text,
                NULL,
                jsonb_build_object('fiscal_year', p_year, 'period_codes', to_jsonb(v_codes)),
                jsonb_build_object('migration', 210, 'permission_key', 'accounting.periods.generate',
                                   'periods_created', v_created, 'periods_existing', 12 - v_created));
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'fiscal_year', p_year,
        'periods_created', v_created,
        'periods_existing', 12 - v_created
    );
END;
$function$;

-- ---------------------------------------------------------------------------
-- 4. rpc_set_period_status: same signature, results and errors; adds membership, the permission of the target
--    status (checked before the period is read, so a refused caller learns nothing new), a row lock, and an audit row
--    for an effective change. permanently_closed stays final (PERIOD_LOCKED).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rpc_set_period_status(p_period_code text, p_status text, p_tenant uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_org     UUID := wardah_org_id(p_tenant);
    v_col     TEXT := wardah_periods_org_col();
    v_current TEXT;
    v_id      UUID;
    v_key     TEXT;
BEGIN
    IF v_org IS NULL THEN
        RAISE EXCEPTION 'TENANT_MISSING: تعذر تحديد هوية المؤسسة';
    END IF;
    -- [210] the claim-based tenant path is not membership-checked by wardah_org_id.
    PERFORM public.wardah_assert_org_member(v_org);
    IF v_col IS DISTINCT FROM 'org_id' THEN
        RAISE EXCEPTION 'PERIODS_TABLE_MISSING: جدول accounting_periods غير موجود أو بنيته غير معروفة';
    END IF;
    IF p_status IS NULL OR p_status NOT IN ('open', 'closed', 'permanently_closed') THEN
        RAISE EXCEPTION 'INVALID_STATUS: الحالة "%" غير صالحة — المسموح: open / closed / permanently_closed', p_status;
    END IF;

    -- [210] the key follows the target status: closing is routine; reopening and permanent close need an explicit
    -- grant (no Org Admin / Super Admin bypass).
    IF p_status = 'closed' THEN
        v_key := 'accounting.periods.close';
        IF NOT public.has_permission(auth.uid(), v_org, v_key) THEN
            RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'ACCOUNTING_PERIOD_PERMISSION_DENIED: ' || v_key;
        END IF;
    ELSIF p_status = 'open' THEN
        v_key := 'accounting.periods.reopen';
        PERFORM wardah_internal.accounting_period_require_explicit_210(v_org, v_key);
    ELSE
        v_key := 'accounting.periods.permanent_close';
        PERFORM wardah_internal.accounting_period_require_explicit_210(v_org, v_key);
    END IF;

    SELECT id, status INTO v_id, v_current
    FROM accounting_periods
    WHERE org_id = v_org AND period_code = p_period_code
    FOR UPDATE;

    IF v_id IS NULL THEN
        RAISE EXCEPTION 'PERIOD_NOT_FOUND: الفترة "%" غير موجودة', p_period_code;
    END IF;

    IF v_current = 'permanently_closed' THEN
        RAISE EXCEPTION 'PERIOD_LOCKED: الفترة "%" مقفلة نهائياً ولا يمكن تغيير حالتها', p_period_code;
    END IF;

    IF v_current = p_status THEN
        RETURN jsonb_build_object(
            'success', true, 'period_code', p_period_code,
            'status', p_status, 'changed', false
        );
    END IF;

    UPDATE accounting_periods SET status = p_status, updated_at = now()
    WHERE id = v_id;

    INSERT INTO public.audit_logs (org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
    VALUES (v_org, auth.uid(), 'accounting.period.status_change', 'accounting_period', v_id::text,
            jsonb_build_object('period_code', p_period_code, 'status', v_current),
            jsonb_build_object('period_code', p_period_code, 'status', p_status),
            jsonb_build_object('migration', 210, 'permission_key', v_key));

    RETURN jsonb_build_object(
        'success', true,
        'period_code', p_period_code,
        'previous_status', v_current,
        'status', p_status,
        'changed', true
    );
END;
$function$;

-- ---------------------------------------------------------------------------
-- 5. Direct writes closed. The RPCs (owner postgres) are the only client write path.
-- ---------------------------------------------------------------------------
REVOKE ALL ON TABLE public.accounting_periods FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.accounting_periods
  FROM authenticated, service_role;
GRANT SELECT ON TABLE public.accounting_periods TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6. Table-level invariants that hold for every writer, the owner included.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.accounting_periods_guard_210()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $fn$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'ACCOUNTING_PERIOD_TRUNCATE_DENIED';
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'open' THEN
      RAISE EXCEPTION USING ERRCODE = '42501',
        MESSAGE = 'ACCOUNTING_PERIOD_DELETE_DENIED: ' || OLD.period_code || ' is ' || OLD.status;
    END IF;
    RETURN OLD;
  END IF;
  -- INSERT, or UPDATE of the organization or dates: an open period may not overlap a non-open one.
  IF NEW.status = 'open'
     AND (TG_OP = 'INSERT' OR (NEW.org_id, NEW.start_date, NEW.end_date) IS DISTINCT FROM (OLD.org_id, OLD.start_date, OLD.end_date))
     AND EXISTS (SELECT 1 FROM public.accounting_periods ap
                 WHERE ap.org_id = NEW.org_id AND ap.id <> NEW.id AND ap.status <> 'open'
                   AND ap.start_date <= NEW.end_date AND ap.end_date >= NEW.start_date) THEN
    RAISE EXCEPTION USING ERRCODE = '23P01',
      MESSAGE = 'ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN: ' || NEW.period_code;
  END IF;
  IF TG_OP = 'INSERT' THEN
    RETURN NEW;
  END IF;
  -- UPDATE
  IF OLD.status = 'permanently_closed'
     AND (NEW.status, NEW.org_id, NEW.period_code, NEW.start_date, NEW.end_date, NEW.period_type, NEW.fiscal_year)
         IS DISTINCT FROM
         (OLD.status, OLD.org_id, OLD.period_code, OLD.start_date, OLD.end_date, OLD.period_type, OLD.fiscal_year) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'PERIOD_LOCKED: الفترة "' || OLD.period_code || '" مقفلة نهائياً ولا يمكن تغيير حالتها';
  END IF;
  IF OLD.status = 'closed'
     AND (NEW.org_id, NEW.start_date, NEW.end_date) IS DISTINCT FROM (OLD.org_id, OLD.start_date, OLD.end_date) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'ACCOUNTING_PERIOD_CLOSED_BOUNDS_IMMUTABLE: ' || OLD.period_code;
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.accounting_periods_guard_210()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER accounting_periods_guard_210
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_periods
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.accounting_periods_guard_210();
CREATE TRIGGER accounting_periods_truncate_guard_210
  BEFORE TRUNCATE ON public.accounting_periods
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.accounting_periods_guard_210();

-- ---------------------------------------------------------------------------
-- 7. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  r record;
BEGIN
  IF (SELECT count(*) FROM public.permissions WHERE permission_key LIKE 'accounting.periods.%') <> 4 THEN
    RAISE EXCEPTION 'M210_POSTFLIGHT_PERMISSIONS';
  END IF;
  FOR r IN SELECT unnest(ARRAY['anon','authenticated','service_role']) AS role LOOP
    IF has_table_privilege(r.role, 'public.accounting_periods', 'INSERT')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'UPDATE')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'DELETE')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'TRUNCATE') THEN
      RAISE EXCEPTION 'M210_POSTFLIGHT_TABLE_WRITE_GRANT: %', r.role;
    END IF;
  END LOOP;
  IF has_table_privilege('anon', 'public.accounting_periods', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'public.accounting_periods', 'SELECT') THEN
    RAISE EXCEPTION 'M210_POSTFLIGHT_TABLE_READ_GRANT';
  END IF;
  IF has_function_privilege('anon', 'public.rpc_set_period_status(text,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_generate_fiscal_periods(integer,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.rpc_set_period_status(text,text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.rpc_generate_fiscal_periods(integer,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'wardah_internal.accounting_period_require_explicit_210(uuid,text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'wardah_internal.accounting_period_require_explicit_210(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'M210_POSTFLIGHT_FUNCTION_ACL';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.accounting_periods'::regclass
      AND tgname IN ('accounting_periods_guard_210', 'accounting_periods_truncate_guard_210') AND tgenabled = 'O') <> 2 THEN
    RAISE EXCEPTION 'M210_POSTFLIGHT_TRIGGERS';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure)
     NOT LIKE '%''accounting.periods.permanent_close''%' THEN
    RAISE EXCEPTION 'M210_POSTFLIGHT_TEMPLATE';
  END IF;
END
$postflight$;
