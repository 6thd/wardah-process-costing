-- Migration 212, official review of 08f4187d (finding C1, runbook §10): the public routes into the GL writers must not
-- turn an omitted date into the UTC day. rpc_post_manual_event_journal and rpc_post_manual_work_center_oh (178) declared
-- p_jv_date DEFAULT CURRENT_DATE and passed it to G3/G4, which then kept it as an explicit date; and
-- rpc_reverse_manual_journal_entry (178) declared p_reversal_date DEFAULT CURRENT_DATE and passed it to G1. At 00:15 in
-- Riyadh each of them dated the entry on the previous day (and month), whatever 212 did in the writers.
-- Checked with two organizations whose local day differs from the UTC day at complementary hours (Pacific/Kiritimati,
-- UTC+14, from 10:00 UTC; Etc/GMT+12, UTC-12, before 12:00 UTC), so that every run exercises a non-UTC day:
--   C1  the three routes without a date write the organization-local date, and with a date keep it;
--   C2  none of their signatures defaults a date to CURRENT_DATE.
-- Every check is collected; the run ends with AP212C_FAILED and the list, or prints ORG_LOCAL_DATE_212_PUBLIC_DATES_OK.
-- Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null
SET LOCAL TimeZone = 'UTC';
SET LOCAL client_min_messages = warning;
CREATE TEMP TABLE review (label text, got text, want text);
CREATE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO review SELECT p_label, p_got, p_want WHERE p_got IS DISTINCT FROM p_want $fn$;

INSERT INTO auth.users (id, email) VALUES ('52120212-0000-0000-0000-0000000000c1', 'pd@ap212.example.test');
SELECT set_config('request.jwt.claim.sub', '52120212-0000-0000-0000-0000000000c1', true);
SELECT set_config('request.jwt.claims', json_build_object('sub', '52120212-0000-0000-0000-0000000000c1', 'role', 'authenticated')::text, true);

CREATE TEMP TABLE t_org (k text PRIMARY KEY, org uuid, tz text, exp uuid, grni uuid);
-- An organization with the accounts 5110 expense and 2110 GRNI, a general journal and the event mappings AP212C_EVT
-- and OH_APPLIED (5110 / 2110). The user is its active organization admin.
CREATE FUNCTION pg_temp.mkorg(p_k text, p_tz text) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_org uuid := gen_random_uuid(); v_role uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.organizations (id, name, code, timezone) VALUES (v_org, 'AP212C ' || p_k, 'AP212C-' || p_k, p_tz);
  INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
  VALUES ('52120212-0000-0000-0000-0000000000c1', v_org, 'admin', true, true);
  INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance, allow_posting, is_active)
  SELECT gen_random_uuid(), v_org, a.c, a.n, a.cat, a.sub, a.nb, true, true
  FROM (VALUES ('2110', 'GRNI', 'LIABILITY', 'CURRENT_LIABILITY', 'CREDIT'),
               ('5110', 'Expense', 'EXPENSE', 'OPERATING_EXPENSE', 'DEBIT')) a(c, n, cat, sub, nb);
  INSERT INTO public.journals (org_id, code, name, journal_type) VALUES (v_org, 'AP212C-J-' || p_k, 'General', 'general');
  INSERT INTO public.gl_event_mappings (org_id, event_code, work_center_code, debit_account_code, credit_account_code)
  VALUES (v_org, 'AP212C_EVT', NULL, '5110', '2110'), (v_org, 'OH_APPLIED', NULL, '5110', '2110');
  -- Reversal is an explicit grant (174/178): a role holding accounting.journals.reverse, assigned to the user.
  INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES (v_role, v_org, 'AP212C reverse', 'عكس', true);
  INSERT INTO public.role_permissions (role_id, permission_id)
  SELECT v_role, p.id FROM public.permissions p WHERE p.permission_key = 'accounting.journals.reverse';
  INSERT INTO public.user_roles (user_id, role_id, org_id, expires_at)
  VALUES ('52120212-0000-0000-0000-0000000000c1', v_role, v_org, NULL);
  INSERT INTO t_org VALUES (p_k, v_org, p_tz,
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '5110'),
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '2110'));
  RETURN v_org;
END
$fn$;
SELECT pg_temp.mkorg('K', 'Pacific/Kiritimati'), pg_temp.mkorg('M', 'Etc/GMT+12');

-- The route p_r for organization p_k, with the date p_date (NULL: omitted, the caller relies on the default); returns
-- the entry_date of the entry it wrote, or 'ERROR: <message>'.
CREATE FUNCTION pg_temp.route_date(p_r text, p_k text, p_date date) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE t record; v_entry uuid; v_manual uuid; v_key text := 'ap212c-' || p_r || '-' || p_k || '-' || COALESCE(p_date::text, 'omitted');
BEGIN
  SELECT * INTO t FROM t_org WHERE k = p_k;
  BEGIN
    IF p_r = 'EVENT' THEN
      v_entry := CASE WHEN p_date IS NULL
        THEN public.rpc_post_manual_event_journal('ap212c_evt', 7, 'ap212c', 'AP212C', gen_random_uuid(), t.org, v_key)
        ELSE public.rpc_post_manual_event_journal('ap212c_evt', 7, 'ap212c', 'AP212C', gen_random_uuid(), t.org, v_key, p_date) END;
    ELSIF p_r = 'OH' THEN
      v_entry := CASE WHEN p_date IS NULL
        THEN public.rpc_post_manual_work_center_oh('WC-AP212C', 7, 'ap212c', 'AP212C', gen_random_uuid(), t.org, v_key)
        ELSE public.rpc_post_manual_work_center_oh('WC-AP212C', 7, 'ap212c', 'AP212C', gen_random_uuid(), t.org, v_key, p_date) END;
    ELSE
      -- A posted manual entry dated 2026-11-15, then its reversal.
      v_manual := (public.rpc_create_manual_journal_entry(jsonb_build_object('org_id', t.org, 'entry_date', '2026-11-15',
        'description', 'ap212c', 'idempotency_key', v_key, 'lines', jsonb_build_array(
          jsonb_build_object('line_number', 1, 'account_id', t.exp, 'debit', 7, 'credit', 0),
          jsonb_build_object('line_number', 2, 'account_id', t.grni, 'debit', 0, 'credit', 7))))->>'entry_id')::uuid;
      PERFORM public.rpc_post_manual_journal_entry(v_manual);
      v_entry := (CASE WHEN p_date IS NULL
        THEN public.rpc_reverse_manual_journal_entry(v_manual, 'ap212c')
        ELSE public.rpc_reverse_manual_journal_entry(v_manual, 'ap212c', p_date) END ->> 'reversal_entry_id')::uuid;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
  END;
  RETURN COALESCE((SELECT entry_date::text FROM public.gl_entries WHERE id = v_entry), 'NO ENTRY');
END
$fn$;

SELECT pg_temp.chk('C0 the run exercises a non-UTC day',
  ((now() AT TIME ZONE 'Pacific/Kiritimati')::date <> (now() AT TIME ZONE 'UTC')::date
   OR (now() AT TIME ZONE 'Etc/GMT+12')::date <> (now() AT TIME ZONE 'UTC')::date)::text, 'true');

-- ---------------------------------------------------------------------------------------------------------------
-- C1. Without a date: the organization-local date (one line per route, both organizations); with a date: kept.
-- ---------------------------------------------------------------------------------------------------------------
SET LOCAL TimeZone = 'America/Los_Angeles';
SELECT pg_temp.chk('C1 ' || r || ' without a date',
  (SELECT string_agg(k || '=' || pg_temp.route_date(r, k, NULL), ' ' ORDER BY k) FROM t_org),
  (SELECT string_agg(k || '=' || (now() AT TIME ZONE tz)::date::text, ' ' ORDER BY k) FROM t_org))
FROM unnest(ARRAY['EVENT', 'OH', 'REVERSAL']) r;
SELECT pg_temp.chk('C1 ' || r || ' explicit date kept',
  (SELECT string_agg(k || '=' || pg_temp.route_date(r, k, '2026-11-16'), ' ' ORDER BY k) FROM t_org),
  'K=2026-11-16 M=2026-11-16')
FROM unnest(ARRAY['EVENT', 'OH', 'REVERSAL']) r;
SET LOCAL TimeZone = 'UTC';

-- ---------------------------------------------------------------------------------------------------------------
-- C2. No public route into the GL writers defaults its date to the UTC day.
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.chk('C2 no CURRENT_DATE default: ' || s,
  (pg_get_function_arguments(to_regprocedure(s)) ~* 'current_date')::text, 'false')
FROM unnest(ARRAY['public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)',
                  'public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)',
                  'public.rpc_reverse_manual_journal_entry(uuid,text,date)']) s;

\o
SELECT 'REVIEW ' || label || ': got ' || COALESCE(got, '<none>') || ' want ' || want FROM review ORDER BY label;
DO $end$
BEGIN
  IF EXISTS (SELECT 1 FROM review) THEN
    RAISE EXCEPTION 'AP212C_FAILED: %', (SELECT string_agg(label, ', ' ORDER BY label) FROM review);
  END IF;
END
$end$;
ROLLBACK;
\echo ORG_LOCAL_DATE_212_PUBLIC_DATES_OK
