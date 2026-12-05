-- Migration 212, independent review of 2026-12-05 (on 46be15eb). Two findings, each proven by checks that fail on the
-- 212 of 46be15eb and pass after the fix (runbook §10):
--   R1  An explicit date did not reach the zone guard: every GL writer resolved "today" as COALESCE(explicit, helper),
--       so a caller that sends a date skipped the helper, and a journal entry was written for an organization whose zone
--       is invalid or differs from its 206 calendar. Checked for every GL writer with an explicit date (G1 journal entry,
--       G2 voucher GL, G3 event journal, G4 work-center overhead, G5 settlement, G7 matched supplier invoice) and for a
--       direct insert into gl_entries; a valid organization keeps its explicit date in each writer.
--   R2  One criterion for a valid zone: NULLIF(btrim(timezone), '') is a name in pg_catalog.pg_timezone_names (design
--       §4.1, the 204/206 writers, the freeze trigger and the readiness report). The helper validated by use
--       (AT TIME ZONE), which also accepts POSIX specifications ('UTC+3' is three hours WEST of UTC) and other spellings
--       ('asia/riyadh'); and the freeze trigger compared the untrimmed name, so a padded valid zone was not frozen.
-- Every check is collected; the run ends with AP212R_FAILED and the list, or prints ORG_LOCAL_DATE_212_REVIEW_OK.
-- Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null
SET LOCAL TimeZone = 'UTC';
SET LOCAL client_min_messages = warning;
CREATE TEMP TABLE review (label text, got text, want text);
CREATE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO review SELECT p_label, p_got, p_want WHERE p_got IS DISTINCT FROM p_want $fn$;
-- Runs p_sql in a subtransaction and records a difference unless its error message contains p_frag.
CREATE FUNCTION pg_temp.err(p_label text, p_sql text, p_frag text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_got text := 'NO ERROR';
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLERRM;
  END;
  IF position(p_frag IN v_got) = 0 THEN
    INSERT INTO review VALUES (p_label, v_got, p_frag);
  END IF;
END
$fn$;
-- Runs p_sql in a subtransaction and returns its single text result, or 'ERROR: <message>'.
CREATE FUNCTION pg_temp.val(p_sql text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v text;
BEGIN
  BEGIN
    EXECUTE p_sql INTO v;
  EXCEPTION WHEN OTHERS THEN
    v := 'ERROR: ' || SQLERRM;
  END;
  RETURN v;
END
$fn$;

INSERT INTO auth.users (id, email) VALUES ('52120212-0000-0000-0000-0000000000f1', 'rv@ap212.example.test');
SELECT set_config('request.jwt.claim.sub', '52120212-0000-0000-0000-0000000000f1', true);
SELECT set_config('request.jwt.claims', json_build_object('sub', '52120212-0000-0000-0000-0000000000f1', 'role', 'authenticated')::text, true);

CREATE TEMP TABLE t_org (k text PRIMARY KEY, org uuid, wh uuid, prod uuid, exp uuid, grni uuid, settlement uuid);
-- An organization (zone stored as given) with a warehouse, a product, the accounts 5110 expense and 2110 GRNI, an
-- event mapping (AP212R_EVT and OH_APPLIED: 5110 / 2110), the end-of-service mappings and one settlement in review.
CREATE FUNCTION pg_temp.mkorg(p_k text, p_tz text) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_org uuid := gen_random_uuid(); v_wh uuid := gen_random_uuid(); v_p uuid := gen_random_uuid();
        v_emp uuid := gen_random_uuid(); v_set uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.organizations (id, name, code, timezone) VALUES (v_org, 'AP212R ' || p_k, 'AP212RV-' || p_k, p_tz);
  INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
  VALUES ('52120212-0000-0000-0000-0000000000f1', v_org, 'admin', true, true);
  INSERT INTO public.warehouses (id, org_id, code, name) VALUES (v_wh, v_org, 'AP212RV-WH-' || p_k, 'WH ' || p_k);
  INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
  VALUES (v_p, v_org, 'AP212RV-P-' || p_k, 'Product ' || p_k,
          (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true);
  INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance, allow_posting, is_active)
  SELECT gen_random_uuid(), v_org, a.c, a.n, a.cat, a.sub, a.nb, true, true
  FROM (VALUES ('2110', 'GRNI', 'LIABILITY', 'CURRENT_LIABILITY', 'CREDIT'),
               ('5110', 'Expense', 'EXPENSE', 'OPERATING_EXPENSE', 'DEBIT')) a(c, n, cat, sub, nb);
  INSERT INTO public.journals (org_id, code, name, journal_type) VALUES (v_org, 'AP212RV-J-' || p_k, 'General', 'general');
  INSERT INTO public.gl_event_mappings (org_id, event_code, work_center_code, debit_account_code, credit_account_code)
  VALUES (v_org, 'AP212R_EVT', NULL, '5110', '2110'), (v_org, 'OH_APPLIED', NULL, '5110', '2110');
  INSERT INTO public.hr_payroll_account_mappings (org_id, account_type, gl_account_id)
  SELECT v_org, m.t, (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = m.c)
  FROM (VALUES ('eos_expense', '5110'), ('eos_payable', '2110')) m(t, c);
  INSERT INTO public.employees (id, org_id, employee_id, first_name, last_name, hire_date, status)
  VALUES (v_emp, v_org, 'AP212RV-E-' || p_k, 'E', p_k, '2020-01-01', 'active');
  INSERT INTO public.hr_settlements (id, org_id, employee_id, settlement_type, status, payable_amount)
  VALUES (v_set, v_org, v_emp, 'ap212_review', 'review', 40);
  UPDATE public.hr_settlements SET review_hash = md5(public.wardah_settlement_snapshot(v_set)::text) WHERE id = v_set;
  INSERT INTO t_org VALUES (p_k, v_org, v_wh, v_p,
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '5110'),
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '2110'), v_set);
  RETURN v_org;
END
$fn$;
CREATE FUNCTION pg_temp.o(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT org FROM t_org WHERE k = p_k $fn$;

-- The SQL of each GL writer called with the explicit date 2026-11-15, for organization p_k; each returns the entry id.
CREATE FUNCTION pg_temp.writer_sql(p_w text, p_k text) RETURNS text LANGUAGE sql AS $fn$
  SELECT CASE p_w
    WHEN 'G1' THEN format($q$SELECT (public.rpc_create_journal_entry(jsonb_build_object('org_id', %L::uuid,
        'entry_date', '2026-11-15', 'description', 'ap212r', 'idempotency_key', 'ap212r-g1-' || %L,
        'lines', jsonb_build_array(
          jsonb_build_object('line_number', 1, 'account_id', %L::uuid, 'debit', 7, 'credit', 0),
          jsonb_build_object('line_number', 2, 'account_id', %L::uuid, 'debit', 0, 'credit', 7))))->>'entry_id')$q$,
        t.org, p_k, t.exp, t.grni)
    WHEN 'G2' THEN format($q$SELECT public.wardah_create_posted_voucher_gl(%L::uuid, 'CUSTOMER_RECEIPT', gen_random_uuid(),
        'AP212R-RV', '2026-11-15', 'ap212r', %L::uuid, %L::uuid, 7, '52120212-0000-0000-0000-0000000000f1')::text$q$,
        t.org, t.exp, t.grni)
    WHEN 'G3' THEN format($q$SELECT public.rpc_post_event_journal('ap212r_evt', 7, 'ap212r', 'AP212R', gen_random_uuid(),
        %L::uuid, 'ap212r-g3-' || %L, '2026-11-15')::text$q$, t.org, p_k)
    WHEN 'G4' THEN format($q$SELECT public.rpc_post_work_center_oh('WC-AP212R', 7, 'ap212r', 'AP212R', gen_random_uuid(),
        %L::uuid, 'ap212r-g4-' || %L, '2026-11-15')::text$q$, t.org, p_k)
    WHEN 'G5' THEN format($q$SELECT public.rpc_post_settlement(jsonb_build_object('tenant_id', %L::text,
        'settlement_id', %L::text, 'idempotency_key', 'ap212r-g5-' || %L, 'entry_date', '2026-11-15'))->>'journal_entry_id'$q$,
        t.org, t.settlement, p_k)
    -- G7 resolves the invoice date before validating the rest of the payload: with a valid zone this minimal payload
    -- stops at AP_VENDOR_REQUIRED (the date was accepted); with an unusable zone it must stop at the zone first.
    WHEN 'G7' THEN format($q$SELECT public.rpc_create_matched_supplier_invoice_v149(jsonb_build_object('org_id', %L::text,
        'invoice_date', '2026-11-15'))::text$q$, t.org)
    -- Any other writer: a direct insert into gl_entries with an explicit date (as the table owner).
    WHEN 'GD' THEN format($q$INSERT INTO public.gl_entries (org_id, entry_number, entry_date, entry_type, description, status,
        journal_origin) VALUES (%L::uuid, 'AP212R-GD-' || %L, '2026-11-15', 'manual', 'ap212r', 'draft', 'system')
        RETURNING id::text$q$, t.org, p_k)
  END
  FROM t_org t WHERE t.k = p_k $fn$;

-- Runs writer p_w for p_k and returns the entry_date of the entry it wrote (a separate statement, so that the new
-- row is visible), or 'ERROR: <message>'.
CREATE FUNCTION pg_temp.entry_date_of(p_w text, p_k text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v text := pg_temp.val(pg_temp.writer_sql(p_w, p_k));
BEGIN
  IF v LIKE 'ERROR:%' OR v IS NULL THEN
    RETURN COALESCE(v, 'NO ENTRY');
  END IF;
  RETURN (SELECT entry_date::text FROM public.gl_entries WHERE id = v::uuid);
END
$fn$;

-- R: valid zone. T: the same zone padded with blanks (valid under the one criterion). X: unrecognised name.
-- B: blank. P: a POSIX specification PostgreSQL accepts but the approved list does not hold. L: another spelling
-- of a listed name. W: a 206 calendar whose zone differs from the organization's (set up outside 212's freeze).
SELECT pg_temp.mkorg('R', 'Asia/Riyadh'), pg_temp.mkorg('T', ' Asia/Riyadh '), pg_temp.mkorg('X', 'Mars/Olympus'),
       pg_temp.mkorg('B', ''), pg_temp.mkorg('P', 'UTC+3'), pg_temp.mkorg('Q', '<+03>-3'),
       pg_temp.mkorg('L', 'asia/riyadh'), pg_temp.mkorg('W', 'Asia/Riyadh');
SELECT public.rpc_add_mfg_period_calendar_206(pg_temp.o('W'), '2026-01-01', 'ap212r');
ALTER TABLE public.organizations DISABLE TRIGGER zz_org_timezone_freeze_212;
UPDATE public.organizations SET timezone = 'Asia/Dubai' WHERE id = pg_temp.o('W');
ALTER TABLE public.organizations ENABLE TRIGGER zz_org_timezone_freeze_212;

-- ---------------------------------------------------------------------------------------------------------------
-- R1. An explicit date in every GL writer: refused for an unusable zone, kept for a valid one.
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.err('R1 ' || w || ' explicit date, zone ' || k, pg_temp.writer_sql(w, k),
                   CASE k WHEN 'W' THEN 'ORG_TIMEZONE_CALENDAR_MISMATCH' ELSE 'ORG_TIMEZONE_INVALID' END)
FROM unnest(ARRAY['G1', 'G2', 'G3', 'G4', 'G5', 'G7', 'GD']) w, unnest(ARRAY['X', 'B', 'P', 'W']) k;
SELECT pg_temp.chk('R1 no entry for an unusable zone',
  (SELECT count(*) FROM public.gl_entries WHERE org_id IN (SELECT org FROM t_org WHERE k IN ('X', 'B', 'P', 'W')))::text, '0');
-- A valid zone (also padded) keeps the explicit date in every writer.
SELECT pg_temp.chk('R1 ' || w || ' explicit date kept, zone ' || k, pg_temp.entry_date_of(w, k), '2026-11-15')
FROM unnest(ARRAY['G1', 'G2', 'G3', 'G4', 'G5', 'GD']) w, unnest(ARRAY['R', 'T']) k;
SELECT pg_temp.err('R1 G7 explicit date accepted, zone ' || k, pg_temp.writer_sql('G7', k), 'AP_VENDOR_REQUIRED')
FROM unnest(ARRAY['R', 'T']) k;

-- ---------------------------------------------------------------------------------------------------------------
-- R2. One criterion for a valid zone.
-- ---------------------------------------------------------------------------------------------------------------
-- The approved list: 'UTC+3', '<+03>-3' and 'asia/riyadh' are accepted by AT TIME ZONE but are not names in it.
SELECT pg_temp.chk('R2 list holds none of the variants',
  (SELECT count(*) FROM pg_catalog.pg_timezone_names WHERE name IN ('UTC+3', '<+03>-3', 'asia/riyadh'))::text, '0');
SELECT pg_temp.chk('R2 PostgreSQL accepts the variants',
  (timestamptz '2026-11-30 21:00+00' AT TIME ZONE 'UTC+3')::text || ' ' || (timestamptz '2026-11-30 21:00+00' AT TIME ZONE '<+03>-3')::text
  || ' ' || (timestamptz '2026-11-30 21:00+00' AT TIME ZONE 'asia/riyadh')::text,
  '2026-11-30 18:00:00 2026-12-01 00:00:00 2026-12-01 00:00:00');
SELECT pg_temp.err('R2 helper refuses zone ' || k,
                   format('SELECT wardah_internal.org_local_date_212(%L, now())', pg_temp.o(k)), 'ORG_TIMEZONE_INVALID')
FROM unnest(ARRAY['P', 'Q', 'L']) k;
SELECT pg_temp.err('R2 stock writer refuses zone ' || k,
                   format($q$SELECT public.wardah_apply_stock_incoming(%L, %L, %L, 1, 1, 'Manual Stock Movement', gen_random_uuid(), 'r2', '2026-11-15')$q$,
                          t.org, t.prod, t.wh), 'ORG_TIMEZONE_INVALID')
FROM t_org t WHERE t.k IN ('P', 'Q', 'L');
-- The padded name is the listed zone (the criterion trims, as the 204/206 writers do).
SELECT pg_temp.chk('R2 padded zone is Riyadh',
  pg_temp.val(format($q$SELECT wardah_internal.org_local_now_212(%L, '2026-11-30 21:00+00')::text$q$, pg_temp.o('T'))),
  '2026-12-01 00:00:00');
-- The 206 calendar refuses the variants too (its own pg_timezone_names check).
SELECT pg_temp.err('R2 calendar refuses zone ' || k,
                   format($q$SELECT public.rpc_add_mfg_period_calendar_206(%L, '2026-01-01', 'r2')$q$, pg_temp.o(k)), 'ORG')
FROM unnest(ARRAY['P', 'L']) k;
-- Freeze: a valid zone (padded or not) is frozen; an invalid one (POSIX, other spelling) may become a listed zone.
SELECT pg_temp.err('R2 freeze zone ' || k,
                   format($q$UPDATE public.organizations SET timezone = 'Asia/Dubai' WHERE id = %L$q$, pg_temp.o(k)),
                   'ORG_TIMEZONE_CHANGE_FROZEN')
FROM unnest(ARRAY['R', 'T']) k;
SELECT pg_temp.chk('R2 exception path zone ' || k,
  pg_temp.val(format($q$UPDATE public.organizations SET timezone = 'Asia/Riyadh' WHERE id = %L RETURNING timezone$q$, pg_temp.o(k))),
  'Asia/Riyadh')
FROM unnest(ARRAY['P', 'L']) k;

\o
SELECT 'REVIEW ' || label || ': got ' || COALESCE(got, '<none>') || ' want ' || want FROM review ORDER BY label;
DO $end$
BEGIN
  IF EXISTS (SELECT 1 FROM review) THEN
    RAISE EXCEPTION 'AP212R_FAILED: %', (SELECT string_agg(label, ', ' ORDER BY label) FROM review);
  END IF;
END
$end$;
ROLLBACK;
\echo ORG_LOCAL_DATE_212_REVIEW_OK
