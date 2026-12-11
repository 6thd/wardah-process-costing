-- Acceptance for Migration 212 on a fresh database through 212 (design docs/db/ORG_LOCAL_DATE_212_DESIGN.md, runbook
-- docs/db/ORG_LOCAL_DATE_212_RUNBOOK.md). Everything runs in one transaction and is rolled back at the end. Every
-- expected quantity, value and GL balance below is a literal written from the scenario, never read back from the
-- function under test.
--
--  1. Organization-local clock at fixed instants (20:45, 20:59:59.999999, 21:00, 21:15 UTC for Asia/Riyadh; the day
--     boundary of UTC+14 and UTC-12), independent of the session TimeZone; refusals (invalid or empty zone, unknown
--     organization, calendar/organization mismatch); the 208 helper keeps its calendar requirement.
--  2. Timezone freeze: a valid zone cannot change (owner or client); the one exception (missing/unrecognised zone to a
--     recognised one, no 206 calendar); other columns update freely.
--  3. Writers without a date use the organization-local date and time (UTC+14 and UTC-12 organizations: at any run time
--     at least one of them is on a different day from UTC); an explicit date is kept; session TimeZone is irrelevant.
--  4. entry_seq: a supplied value is ignored, an update is refused, numbers increase in insertion order, gaps are fine.
--  5. DST fall-back, equal timestamps and backdated movements: the cancel of an adjustment is refused whenever a movement
--     was inserted after it, whatever its posting date or time; the balance on today's date equals the bin.
--  6. The owner's example (30 Nov receipt 100, 1 Dec issue 20, late 30 Nov receipt 5) at constant cost and with a unit
--     cost change; as-of balance and reconciliation against independent GL values; a one-halala difference is found;
--     each side alone (stock without GL, GL without stock) is unbalanced.
--  7. Cancel of an adjustment before the adjustment, after it and after the cancel: both functions and the GL; the
--     reversal row offsets the original in quantity, value, product and warehouse, once.
--  8. Zero quantity with a residual value: rate 0, the value kept, no division error, the reconciliation shows it.
--  9. The boundary between historical rows (entry_seq NULL, UTC defaults) and new rows, with explicitly backdated
--     documents.
-- 10. Catalog: internal helpers and the sequence are not exposed; four 212 triggers are enabled.
\set ON_ERROR_STOP on

DO $red$
BEGIN
  IF to_regprocedure('wardah_internal.org_local_now_212(uuid,timestamp with time zone)') IS NULL THEN
    RAISE EXCEPTION 'AP212_NOT_APPLIED: wardah_internal.org_local_now_212 is missing';
  END IF;
END
$red$;

BEGIN;
\o /dev/null
SET LOCAL TimeZone = 'UTC';
SET LOCAL client_min_messages = warning;

-- ---------------------------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'AP212_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.eqn(p_label text, p_got numeric, p_want numeric) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'AP212_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.ok(p_label text, p_cond boolean) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_cond IS NOT TRUE THEN
    RAISE EXCEPTION 'AP212_FAILED [%]', p_label;
  END IF;
END
$fn$;
-- Runs p_sql (as the current role, or as the authenticated test user when p_client) and requires an error whose
-- message contains p_frag. The failed statement leaves no trace (subtransaction).
CREATE FUNCTION pg_temp.err(p_label text, p_sql text, p_frag text, p_client boolean DEFAULT false) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v_got text := 'NO ERROR';
BEGIN
  BEGIN
    IF p_client THEN PERFORM set_config('role', 'authenticated', true); END IF;
    EXECUTE p_sql;
    IF p_client THEN PERFORM set_config('role', 'none', true); END IF;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  IF position(p_frag IN v_got) = 0 THEN
    RAISE EXCEPTION 'AP212_EXPECT_ERROR [%]: expected % got %', p_label, p_frag, v_got;
  END IF;
END
$fn$;

-- One user, organization admin of every test organization (stock writers and the reconciliation need a member;
-- the adjustment RPCs need an admin).
INSERT INTO auth.users (id, email) VALUES ('52120212-0000-0000-0000-0000000000a1', 'u1@ap212.example.test');
SELECT set_config('request.jwt.claim.sub', '52120212-0000-0000-0000-0000000000a1', true);
SELECT set_config('request.jwt.claims', json_build_object('sub', '52120212-0000-0000-0000-0000000000a1', 'role', 'authenticated')::text, true);

CREATE TEMP TABLE t_org (k text PRIMARY KEY, org uuid, wh uuid, prod uuid, inv uuid, grni uuid, exp uuid, gain uuid, tz text);
-- An organization with one warehouse, one stockable product (KG) and the accounts 1310 inventory, 2110 GRNI,
-- 5110 expense, 4910 gain. The zone is stored as given (also invalid ones: rows from before 212).
CREATE FUNCTION pg_temp.mkorg(p_k text, p_tz text) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v_org uuid := gen_random_uuid(); v_wh uuid := gen_random_uuid(); v_p uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.organizations (id, name, code, timezone) VALUES (v_org, 'AP212 ' || p_k, 'AP212-' || p_k, p_tz);
  INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
  VALUES ('52120212-0000-0000-0000-0000000000a1', v_org, 'admin', true, true);
  INSERT INTO public.warehouses (id, org_id, code, name) VALUES (v_wh, v_org, 'AP212-WH-' || p_k, 'WH ' || p_k);
  INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
  VALUES (v_p, v_org, 'AP212-P-' || p_k, 'Product ' || p_k,
          (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true);
  INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance, allow_posting, is_active)
  SELECT gen_random_uuid(), v_org, a.c, a.n, a.cat, a.sub, a.nb, true, true
  FROM (VALUES ('1310', 'Inventory', 'ASSET', 'CURRENT_ASSET', 'DEBIT'),
               ('2110', 'GRNI', 'LIABILITY', 'CURRENT_LIABILITY', 'CREDIT'),
               ('5110', 'Inventory loss', 'EXPENSE', 'OPERATING_EXPENSE', 'DEBIT'),
               ('4910', 'Inventory gain', 'REVENUE', 'OTHER_INCOME', 'CREDIT')) a(c, n, cat, sub, nb);
  INSERT INTO t_org VALUES (p_k, v_org, v_wh, v_p,
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '1310'),
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '2110'),
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '5110'),
    (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = '4910'), p_tz);
  RETURN v_org;
END
$fn$;
CREATE FUNCTION pg_temp.o(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT org FROM t_org WHERE k = p_k $fn$;
-- A receipt / an issue of the organization's product (explicit date, or NULL for "today").
CREATE FUNCTION pg_temp.inc(p_k text, p_qty numeric, p_rate numeric, p_date date, p_label text) RETURNS void
LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM public.wardah_apply_stock_incoming(t.org, t.prod, t.wh, p_qty, p_rate, 'Manual Stock Movement', gen_random_uuid(),
                                             p_label, p_date) FROM t_org t WHERE t.k = p_k;
END
$fn$;
CREATE FUNCTION pg_temp.outg(p_k text, p_qty numeric, p_date date, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM public.wardah_apply_stock_outgoing(t.org, t.prod, t.wh, p_qty, 'Manual Stock Movement', gen_random_uuid(),
                                             p_label, p_date) FROM t_org t WHERE t.k = p_k;
END
$fn$;
-- A posted GL entry with literal amounts: debit p_dr, credit p_cr (account codes of the organization).
CREATE FUNCTION pg_temp.gl(p_k text, p_date date, p_dr text, p_cr text, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v_org uuid := pg_temp.o(p_k); v_e uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, description, total_debit, total_credit,
                                 status, journal_origin)
  VALUES (v_e, v_org, 'AP212-' || p_k || '-' || substr(v_e::text, 1, 8), p_date, 'manual', 'ap212', p_amount, p_amount,
          'posted', 'system');
  INSERT INTO public.gl_entry_lines (org_id, entry_id, line_number, account_id, debit, credit, currency_code) VALUES
    (v_org, v_e, 1, (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = p_dr), p_amount, 0, 'SAR'),
    (v_org, v_e, 2, (SELECT id FROM public.gl_accounts WHERE org_id = v_org AND code = p_cr), 0, p_amount, 'SAR');
END
$fn$;
-- As-of balance of the organization's product: 'qty/value' as text (NULL when no row is dated on or before).
CREATE FUNCTION pg_temp.bal(p_k text, p_date date) RETURNS text LANGUAGE sql AS $fn$
  SELECT b.quantity::numeric(18,4)::text || '/' || b.stock_value::numeric(18,4)::text
  FROM t_org t, public.get_stock_balance_at_date(t.prod, t.wh, p_date) b WHERE t.k = p_k $fn$;
-- Inventory section of the reconciliation.
CREATE FUNCTION pg_temp.rec(p_k text, p_date date) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT public.rpc_subledger_gl_reconciliation(p_date, pg_temp.o(p_k)) -> 'sections' -> 0 $fn$;
-- Requires the reconciliation at p_date to show GL p_gl, stock p_sub, difference p_gl - p_sub and status p_status.
CREATE FUNCTION pg_temp.rec_is(p_label text, p_k text, p_date date, p_gl numeric, p_sub numeric, p_status text) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v jsonb := pg_temp.rec(p_k, p_date);
BEGIN
  PERFORM pg_temp.eqn(p_label || ' gl', (v->>'gl_balance')::numeric, p_gl);
  PERFORM pg_temp.eqn(p_label || ' sub', (v->>'subledger_balance')::numeric, p_sub);
  PERFORM pg_temp.eqn(p_label || ' diff', (v->>'difference')::numeric, p_gl - p_sub);
  PERFORM pg_temp.eqt(p_label || ' status', v->>'status', p_status);
  PERFORM pg_temp.eqt(p_label || ' source', v->>'subledger_source', 'stock_ledger_entries');
END
$fn$;
CREATE FUNCTION pg_temp.bin(p_k text) RETURNS text LANGUAGE sql AS $fn$
  SELECT b.actual_qty::numeric(18,4)::text || '/' || b.stock_value::numeric(18,4)::text
  FROM t_org t JOIN public.bins b ON b.product_id = t.prod AND b.warehouse_id = t.wh WHERE t.k = p_k $fn$;
-- An adjustment of the organization's product by p_diff at p_rate, posted on p_date (draft then submit).
CREATE FUNCTION pg_temp.adjust(p_k text, p_cur numeric, p_diff numeric, p_rate numeric, p_date date) RETURNS uuid
LANGUAGE plpgsql AS $fn$
DECLARE t record; v jsonb;
BEGIN
  SELECT * INTO t FROM t_org WHERE k = p_k;
  v := public.rpc_create_stock_adjustment(jsonb_build_object(
    'org_id', t.org, 'adjustment_type', 'PHYSICAL_COUNT', 'reason', 'ap212', 'warehouse_id', t.wh,
    'adjustment_date', p_date, 'posting_date', p_date, 'requires_approval', false,
    'inventory_account_id', t.inv, 'increase_account_id', t.gain, 'decrease_account_id', t.exp,
    'items', jsonb_build_array(jsonb_build_object('product_id', t.prod, 'warehouse_id', t.wh, 'current_qty', p_cur,
      'new_qty', p_cur + p_diff, 'difference_qty', p_diff, 'current_rate', p_rate, 'new_rate', p_rate,
      'value_difference', p_diff * p_rate))));
  PERFORM public.rpc_submit_stock_adjustment((v->>'adjustment_id')::uuid);
  RETURN (v->>'adjustment_id')::uuid;
END
$fn$;

-- ---------------------------------------------------------------------------------------------------------------
-- 1. The organization-local clock at fixed instants
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.mkorg('R', 'Asia/Riyadh'), pg_temp.mkorg('K', 'Pacific/Kiritimati'), pg_temp.mkorg('M', 'Etc/GMT+12'),
       pg_temp.mkorg('Y', 'America/New_York'), pg_temp.mkorg('X', 'Mars/Olympus'), pg_temp.mkorg('Z', ' '),
       pg_temp.mkorg('C', 'Asia/Riyadh'), pg_temp.mkorg('W', 'Asia/Riyadh'), pg_temp.mkorg('V', 'Asia/Riyadh');
-- 206 calendars for C, W and V (the calendar copies the organization's zone).
SELECT public.rpc_add_mfg_period_calendar_206(pg_temp.o(k), '2026-01-01', 'ap212') FROM unnest(ARRAY['C', 'W', 'V']) k;
-- W: a mismatch that only an operator outside 212 could have made (the freeze is bypassed for this setup only).
ALTER TABLE public.organizations DISABLE TRIGGER zz_org_timezone_freeze_212;
UPDATE public.organizations SET timezone = 'Asia/Dubai' WHERE id = pg_temp.o('W');
UPDATE public.organizations SET timezone = 'Mars/Olympus' WHERE id = pg_temp.o('V');
ALTER TABLE public.organizations ENABLE TRIGGER zz_org_timezone_freeze_212;

DO $s1$
DECLARE tz text;
BEGIN
  FOREACH tz IN ARRAY ARRAY['UTC', 'Pacific/Kiritimati', 'America/Los_Angeles', 'Asia/Riyadh'] LOOP
    PERFORM set_config('TimeZone', tz, true);
    PERFORM pg_temp.eqt('R 20:45 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('R'), '2026-11-30 20:45:00+00')::text, '2026-11-30');
    PERFORM pg_temp.eqt('R 20:59:59.999999 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('R'), '2026-11-30 20:59:59.999999+00')::text, '2026-11-30');
    PERFORM pg_temp.eqt('R 21:00 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('R'), '2026-11-30 21:00:00+00')::text, '2026-12-01');
    PERFORM pg_temp.eqt('R 21:15 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('R'), '2026-11-30 21:15:00+00')::text, '2026-12-01');
    PERFORM pg_temp.eqt('R now 21:00 ' || tz, wardah_internal.org_local_now_212(pg_temp.o('R'), '2026-11-30 21:00:00+00')::text, '2026-12-01 00:00:00');
    PERFORM pg_temp.eqt('K 09:59:59 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('K'), '2026-11-30 09:59:59+00')::text, '2026-11-30');
    PERFORM pg_temp.eqt('K 10:00 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('K'), '2026-11-30 10:00:00+00')::text, '2026-12-01');
    PERFORM pg_temp.eqt('M 11:59:59 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('M'), '2026-12-01 11:59:59+00')::text, '2026-11-30');
    PERFORM pg_temp.eqt('M 12:00 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('M'), '2026-12-01 12:00:00+00')::text, '2026-12-01');
    -- With a calendar in force (C): the calendar's zone, the same day; the 208 helper returns the same.
    PERFORM pg_temp.eqt('C 21:00 ' || tz, wardah_internal.org_local_date_212(pg_temp.o('C'), '2026-11-30 21:00:00+00')::text, '2026-12-01');
    PERFORM pg_temp.eqt('C 208 21:00 ' || tz, wardah_internal.mfg_issue_local_date_208(pg_temp.o('C'), '2026-11-30 21:00:00+00')::text, '2026-12-01');
    PERFORM pg_temp.eqt('C 208 20:59 ' || tz, wardah_internal.mfg_issue_local_date_208(pg_temp.o('C'), '2026-11-30 20:59:59.999999+00')::text, '2026-11-30');
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', true);
END
$s1$;
SELECT pg_temp.err('invalid zone', format('SELECT wardah_internal.org_local_date_212(%L, now())', pg_temp.o('X')), 'ORG_TIMEZONE_INVALID');
SELECT pg_temp.err('empty zone', format('SELECT wardah_internal.org_local_date_212(%L, now())', pg_temp.o('Z')), 'ORG_TIMEZONE_INVALID');
SELECT pg_temp.err('null org', 'SELECT wardah_internal.org_local_date_212(NULL, now())', 'ORG_TIMEZONE_ORG_MISSING');
SELECT pg_temp.err('unknown org', 'SELECT wardah_internal.org_local_date_212(gen_random_uuid(), now())', 'ORG_TIMEZONE_ORG_MISSING');
SELECT pg_temp.err('calendar mismatch', format('SELECT wardah_internal.org_local_date_212(%L, now())', pg_temp.o('W')), 'ORG_TIMEZONE_CALENDAR_MISMATCH');
SELECT pg_temp.err('calendar mismatch 208', format('SELECT wardah_internal.mfg_issue_local_date_208(%L, now())', pg_temp.o('W')), 'ORG_TIMEZONE_CALENDAR_MISMATCH');
SELECT pg_temp.err('208 needs a calendar', format('SELECT wardah_internal.mfg_issue_local_date_208(%L, now())', pg_temp.o('R')), 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE');
-- Writers inherit the refusals: no stock or GL write for an organization without a usable zone (no UTC fallback).
SELECT pg_temp.err('writer invalid zone', $$SELECT pg_temp.inc('X', 1, 1, NULL, 'x')$$, 'ORG_TIMEZONE_INVALID');
SELECT pg_temp.err('writer invalid zone, explicit date', $$SELECT pg_temp.inc('X', 1, 1, '2026-11-30', 'x')$$, 'ORG_TIMEZONE_INVALID');
SELECT pg_temp.err('writer mismatch', $$SELECT pg_temp.inc('W', 1, 1, NULL, 'w')$$, 'ORG_TIMEZONE_CALENDAR_MISMATCH');
SELECT pg_temp.ok('refused writes left no row', NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries
  WHERE org_id IN (pg_temp.o('X'), pg_temp.o('W'))));

-- ---------------------------------------------------------------------------------------------------------------
-- 2. Timezone freeze
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.err('freeze valid->valid', format('UPDATE public.organizations SET timezone = ''Asia/Dubai'' WHERE id = %L', pg_temp.o('R')), 'ORG_TIMEZONE_CHANGE_FROZEN');
SELECT pg_temp.err('freeze valid->invalid', format('UPDATE public.organizations SET timezone = ''Mars/Olympus'' WHERE id = %L', pg_temp.o('R')), 'ORG_TIMEZONE_CHANGE_FROZEN');
SELECT pg_temp.err('freeze valid->null', format('UPDATE public.organizations SET timezone = NULL WHERE id = %L', pg_temp.o('R')), 'ORG_TIMEZONE_CHANGE_FROZEN');
SELECT pg_temp.err('freeze client', format('UPDATE public.organizations SET timezone = ''Asia/Dubai'' WHERE id = %L', pg_temp.o('R')), 'ORG_TIMEZONE_CHANGE_FROZEN', true);
SELECT pg_temp.err('freeze invalid->valid with a calendar', format('UPDATE public.organizations SET timezone = ''Asia/Riyadh'' WHERE id = %L', pg_temp.o('V')), 'ORG_TIMEZONE_CHANGE_FROZEN');
SELECT pg_temp.err('freeze invalid->invalid', format('UPDATE public.organizations SET timezone = ''Mars/Base'' WHERE id = %L', pg_temp.o('X')), 'ORG_TIMEZONE_CHANGE_FROZEN');
-- Through the profile RPC (the settings screen's path): a new zone is refused; other fields still update.
SELECT pg_temp.err('freeze via profile RPC', format('SELECT public.update_organization_profile(%L, p_timezone => ''Asia/Dubai'')', pg_temp.o('R')), 'ORG_TIMEZONE_CHANGE_FROZEN');
SELECT pg_temp.eqt('profile RPC without a zone', public.update_organization_profile(pg_temp.o('R'), p_city => 'Riyadh')->>'success', 'true');
SELECT pg_temp.eqt('profile RPC same zone', public.update_organization_profile(pg_temp.o('R'), p_timezone => 'Asia/Riyadh')->>'success', 'true');
UPDATE public.organizations SET timezone = 'Asia/Riyadh', name = 'AP212 R renamed' WHERE id = pg_temp.o('R');
UPDATE public.organizations SET timezone = 'Asia/Riyadh' WHERE id = pg_temp.o('X');
UPDATE public.organizations SET timezone = 'Etc/GMT-3' WHERE id = pg_temp.o('Z');
SELECT pg_temp.eqt('exception path X', (SELECT timezone FROM public.organizations WHERE id = pg_temp.o('X')), 'Asia/Riyadh');
SELECT pg_temp.eqt('exception path Z', (SELECT timezone FROM public.organizations WHERE id = pg_temp.o('Z')), 'Etc/GMT-3');
SELECT pg_temp.eqt('X now writes on its local date', wardah_internal.org_local_date_212(pg_temp.o('X'), '2026-11-30 21:00:00+00')::text, '2026-12-01');
SELECT pg_temp.err('X frozen again', format('UPDATE public.organizations SET timezone = ''Asia/Dubai'' WHERE id = %L', pg_temp.o('X')), 'ORG_TIMEZONE_CHANGE_FROZEN');

-- ---------------------------------------------------------------------------------------------------------------
-- 3. Writers without a date: organization-local date and time
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.ok('the run exercises a non-UTC day',
  (now() AT TIME ZONE 'Pacific/Kiritimati')::date <> (now() AT TIME ZONE 'UTC')::date
  OR (now() AT TIME ZONE 'Etc/GMT+12')::date <> (now() AT TIME ZONE 'UTC')::date);
SET LOCAL TimeZone = 'America/Los_Angeles';
SELECT pg_temp.inc('K', 10, 5, NULL, 'K-today'), pg_temp.inc('M', 10, 5, NULL, 'M-today');
SELECT pg_temp.outg('K', 4, NULL, 'K-out-today'), pg_temp.outg('M', 4, NULL, 'M-out-today');
SELECT pg_temp.inc('K', 1, 5, '2026-01-15', 'K-explicit');
SET LOCAL TimeZone = 'UTC';
SELECT pg_temp.eqn('K rows on local date', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE org_id = pg_temp.o('K') AND voucher_number LIKE 'K-%today' AND posting_date = (now() AT TIME ZONE 'Pacific/Kiritimati')::date
    AND posting_time = (now() AT TIME ZONE 'Pacific/Kiritimati')::time), 2);
SELECT pg_temp.eqn('M rows on local date', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE org_id = pg_temp.o('M') AND voucher_number LIKE 'M-%today' AND posting_date = (now() AT TIME ZONE 'Etc/GMT+12')::date
    AND posting_time = (now() AT TIME ZONE 'Etc/GMT+12')::time), 2);
SELECT pg_temp.eqt('explicit date kept', (SELECT posting_date::text || ' ' || (posting_time = (now() AT TIME ZONE 'Pacific/Kiritimati')::time)::text
  FROM public.stock_ledger_entries WHERE voucher_number = 'K-explicit'), '2026-01-15 true');
-- An adjustment draft and a journal entry without a date.
SELECT set_config('ap.adj_m', public.rpc_create_stock_adjustment(jsonb_build_object('org_id', pg_temp.o('M'),
  'adjustment_type', 'PHYSICAL_COUNT', 'reason', 'ap212', 'warehouse_id', (SELECT wh FROM t_org WHERE k = 'M'),
  'items', jsonb_build_array(jsonb_build_object('product_id', (SELECT prod FROM t_org WHERE k = 'M'), 'new_qty', 7,
    'difference_qty', 1, 'value_difference', 5))))->>'adjustment_id', true);
SELECT pg_temp.eqt('adjustment date', (SELECT adjustment_date::text || ' ' || posting_date::text FROM public.stock_adjustments
  WHERE id = current_setting('ap.adj_m')::uuid),
  (now() AT TIME ZONE 'Etc/GMT+12')::date::text || ' ' || (now() AT TIME ZONE 'Etc/GMT+12')::date::text);
SELECT set_config('ap.je_k', public.rpc_create_journal_entry(jsonb_build_object(
    'org_id', pg_temp.o('K'), 'description', 'ap212', 'idempotency_key', 'ap212-je-k', 'lines', jsonb_build_array(
      jsonb_build_object('line_number', 1, 'account_id', (SELECT exp FROM t_org WHERE k = 'K'), 'debit', 3, 'credit', 0),
      jsonb_build_object('line_number', 2, 'account_id', (SELECT grni FROM t_org WHERE k = 'K'), 'debit', 0, 'credit', 3))))->>'entry_id', true);
SELECT pg_temp.eqt('journal entry date', (SELECT entry_date::text FROM public.gl_entries WHERE id = current_setting('ap.je_k')::uuid),
  (now() AT TIME ZONE 'Pacific/Kiritimati')::date::text);

-- ---------------------------------------------------------------------------------------------------------------
-- 4. entry_seq contract
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.ok('every new row numbered', NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries
  WHERE org_id IN (pg_temp.o('K'), pg_temp.o('M')) AND entry_seq IS NULL));
-- Insertion order: K's three rows (incoming, outgoing, explicit) are numbered in that order, and qty_after_transaction
-- follows the same order.
SELECT pg_temp.eqt('numbering follows insertion', (SELECT string_agg(voucher_number || '=' || qty_after_transaction::numeric(10,2), ',' ORDER BY entry_seq)
  FROM public.stock_ledger_entries WHERE org_id = pg_temp.o('K')), 'K-today=10.00,K-out-today=6.00,K-explicit=7.00');
-- A supplied value is ignored (owner insert, as an operator script would do).
INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date,
                                         actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, org_id, entry_seq, docstatus)
SELECT 'AP212 Probe', gen_random_uuid(), 'SEQ-SUPPLIED', t.prod, t.wh, '2026-01-01', 0, 0, 0, 0, 0, t.org, 1, 1 FROM t_org t WHERE t.k = 'K';
SELECT pg_temp.ok('supplied value ignored', (SELECT entry_seq FROM public.stock_ledger_entries WHERE voucher_number = 'SEQ-SUPPLIED')
  > (SELECT max(entry_seq) FROM public.stock_ledger_entries WHERE voucher_number = 'K-explicit'));
SELECT pg_temp.err('entry_seq update', $$UPDATE public.stock_ledger_entries SET entry_seq = entry_seq + 1000000 WHERE voucher_number = 'SEQ-SUPPLIED'$$, 'SLE_ENTRY_SEQ_IMMUTABLE');
SELECT pg_temp.err('entry_seq to NULL', $$UPDATE public.stock_ledger_entries SET entry_seq = NULL WHERE voucher_number = 'SEQ-SUPPLIED'$$, 'SLE_ENTRY_SEQ_IMMUTABLE');
UPDATE public.stock_ledger_entries SET modified_at = now() WHERE voucher_number = 'SEQ-SUPPLIED';
-- Gaps are allowed: a refused insert consumes a number.
SELECT pg_temp.err('refused insert', $$INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, product_id, warehouse_id, posting_date, actual_qty, qty_after_transaction, valuation_rate, stock_value, org_id, docstatus)
  SELECT 'AP212 Probe', gen_random_uuid(), t.prod, t.wh, '2026-01-01', 0, 0, 0, 0, t.org, 9 FROM t_org t WHERE t.k = 'K'$$, 'violates');
INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date,
                                         actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, org_id, docstatus)
SELECT 'AP212 Probe', gen_random_uuid(), 'SEQ-AFTER-GAP', t.prod, t.wh, '2026-01-01', 0, 0, 0, 0, 0, t.org, 1 FROM t_org t WHERE t.k = 'K';
SELECT pg_temp.ok('gap accepted', (SELECT entry_seq FROM public.stock_ledger_entries WHERE voucher_number = 'SEQ-AFTER-GAP')
  >= (SELECT entry_seq FROM public.stock_ledger_entries WHERE voucher_number = 'SEQ-SUPPLIED') + 2);
DELETE FROM public.stock_ledger_entries WHERE voucher_type = 'AP212 Probe';

-- ---------------------------------------------------------------------------------------------------------------
-- 5. DST fall-back, equal timestamps, backdated movements and the cancel of an adjustment
-- ---------------------------------------------------------------------------------------------------------------
-- Local time runs backwards at the fall-back hour: a later instant has an earlier local time.
SELECT pg_temp.eqt('DST 05:30Z', wardah_internal.org_local_now_212(pg_temp.o('Y'), '2026-11-01 05:30:00+00')::text, '2026-11-01 01:30:00');
SELECT pg_temp.eqt('DST 06:10Z', wardah_internal.org_local_now_212(pg_temp.o('Y'), '2026-11-01 06:10:00+00')::text, '2026-11-01 01:10:00');
-- Y: receipt 100 @ 10 on 1 Nov, adjustment +10 @ 10 on 1 Nov, then a receipt of 5 @ 10 inserted after the adjustment.
SELECT pg_temp.inc('Y', 100, 10, '2026-11-01', 'Y-1');
SELECT set_config('ap.adj_y', pg_temp.adjust('Y', 100, 10, 10, '2026-11-01')::text, true);
SELECT pg_temp.inc('Y', 5, 10, '2026-11-01', 'Y-late');
-- (a) the later movement shows an EARLIER local time (as after a fall-back): posting_datetime would put it first.
-- Both local times are fixed to the fall-back pair above (adjustment 01:30, later receipt 01:10). They used to be derived
-- from the run time (`posting_time - interval '20 minutes'`), and time arithmetic wraps at midnight: a run between 00:00
-- and 00:20 New York time (05:00-05:20 UTC in winter) gave the later receipt 23:4x, so the precondition below failed.
UPDATE public.stock_ledger_entries SET posting_time = time '01:30'
WHERE voucher_id = current_setting('ap.adj_y')::uuid AND voucher_type = 'Stock Adjustment';
UPDATE public.stock_ledger_entries SET posting_time = time '01:10' WHERE voucher_number = 'Y-late';
SELECT pg_temp.ok('Y-late sorts first by time', (SELECT s.posting_datetime < a.posting_datetime FROM public.stock_ledger_entries s,
  public.stock_ledger_entries a WHERE s.voucher_number = 'Y-late' AND a.voucher_id = current_setting('ap.adj_y')::uuid AND a.voucher_type = 'Stock Adjustment'));
SELECT pg_temp.err('cancel refused (DST)', format('SELECT public.rpc_cancel_stock_adjustment(%L, ''ap212'')', current_setting('ap.adj_y')), 'LATER_STOCK_MOVEMENT_EXISTS');
-- (b) equal timestamps.
UPDATE public.stock_ledger_entries s SET posting_time = a.posting_time
FROM public.stock_ledger_entries a WHERE s.voucher_number = 'Y-late' AND a.voucher_id = current_setting('ap.adj_y')::uuid
  AND a.voucher_type = 'Stock Adjustment';
SELECT pg_temp.err('cancel refused (tie)', format('SELECT public.rpc_cancel_stock_adjustment(%L, ''ap212'')', current_setting('ap.adj_y')), 'LATER_STOCK_MOVEMENT_EXISTS');
-- (c) an explicitly backdated movement (31 Oct, inserted after the 1 Nov adjustment).
SELECT pg_temp.inc('Y', 2, 10, '2026-10-31', 'Y-backdated');
SELECT pg_temp.err('cancel refused (backdated)', format('SELECT public.rpc_cancel_stock_adjustment(%L, ''ap212'')', current_setting('ap.adj_y')), 'LATER_STOCK_MOVEMENT_EXISTS');
SELECT pg_temp.eqt('adjustment still submitted', (SELECT status FROM public.stock_adjustments WHERE id = current_setting('ap.adj_y')::uuid), 'SUBMITTED');
-- The latest balance: the bin, the balance today and the sum agree whatever the dates and times.
SELECT pg_temp.eqt('Y bin', pg_temp.bin('Y'), '117.0000/1170.0000');
SELECT pg_temp.eqt('Y today', pg_temp.bal('Y', (now() AT TIME ZONE 'America/New_York')::date), '117.0000/1170.0000');
SELECT pg_temp.eqt('Y 31 Oct', pg_temp.bal('Y', '2026-10-31'), '2.0000/20.0000');
SELECT pg_temp.eqt('Y 1 Nov', pg_temp.bal('Y', '2026-11-01'), '117.0000/1170.0000');

-- ---------------------------------------------------------------------------------------------------------------
-- 6. The owner's example: as-of balance and reconciliation against independent GL values
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.mkorg('A', 'Asia/Riyadh'), pg_temp.mkorg('B', 'Asia/Riyadh');
-- Insertion order: 30 Nov receipt 100, 1 Dec issue 20, 30 Nov late receipt 5 (A at 10; B's late receipt at 16).
SELECT pg_temp.inc('A', 100, 10, '2026-11-30', 'A-1'), pg_temp.inc('B', 100, 10, '2026-11-30', 'B-1');
SELECT pg_temp.outg('A', 20, '2026-12-01', 'A-2'), pg_temp.outg('B', 20, '2026-12-01', 'B-2');
SELECT pg_temp.inc('A', 5, 10, '2026-11-30', 'A-3'), pg_temp.inc('B', 5, 16, '2026-11-30', 'B-3');
-- GL with literal amounts (receipt: Dr inventory / Cr GRNI; issue: Dr expense / Cr inventory).
SELECT pg_temp.gl('A', '2026-11-30', '1310', '2110', 1000), pg_temp.gl('A', '2026-12-01', '5110', '1310', 200),
       pg_temp.gl('A', '2026-11-30', '1310', '2110', 50);
SELECT pg_temp.gl('B', '2026-11-30', '1310', '2110', 1000), pg_temp.gl('B', '2026-12-01', '5110', '1310', 200),
       pg_temp.gl('B', '2026-11-30', '1310', '2110', 80);
SELECT pg_temp.eqt('A 29 Nov', pg_temp.bal('A', '2026-11-29'), NULL);
SELECT pg_temp.eqt('A 30 Nov', pg_temp.bal('A', '2026-11-30'), '105.0000/1050.0000');
SELECT pg_temp.eqt('A 1 Dec', pg_temp.bal('A', '2026-12-01'), '85.0000/850.0000');
SELECT pg_temp.eqt('B 30 Nov', pg_temp.bal('B', '2026-11-30'), '105.0000/1080.0000');
SELECT pg_temp.eqt('B 1 Dec', pg_temp.bal('B', '2026-12-01'), '85.0000/880.0000');
SELECT pg_temp.eqn('B 30 Nov rate', (SELECT round(valuation_rate, 6) FROM t_org t, public.get_stock_balance_at_date(t.prod, t.wh, '2026-11-30') WHERE t.k = 'B'), 10.285714);
SELECT pg_temp.eqt('A bin', pg_temp.bin('A'), '85.0000/850.0000');
SELECT pg_temp.eqt('B bin (recorded values, no revaluation)', pg_temp.bin('B'), '85.0000/880.0000');
SELECT pg_temp.rec_is('A 29 Nov', 'A', '2026-11-29', 0, 0, 'balanced');
SELECT pg_temp.rec_is('A 30 Nov', 'A', '2026-11-30', 1050, 1050, 'balanced');
SELECT pg_temp.rec_is('A 1 Dec', 'A', '2026-12-01', 850, 850, 'balanced');
SELECT pg_temp.rec_is('B 30 Nov', 'B', '2026-11-30', 1080, 1080, 'balanced');
SELECT pg_temp.rec_is('B 1 Dec', 'B', '2026-12-01', 880, 880, 'balanced');
-- A deliberate one-halala difference in the GL on 1 Dec is found on 1 Dec, and not on 30 Nov.
SELECT pg_temp.gl('A', '2026-12-01', '1310', '2110', 0.01);
SELECT pg_temp.rec_is('A 1 Dec + 0.01', 'A', '2026-12-01', 850.01, 850, 'unbalanced');
SELECT pg_temp.rec_is('A 30 Nov unaffected', 'A', '2026-11-30', 1050, 1050, 'balanced');
SELECT pg_temp.eqt('one halala not balanced', pg_temp.rec('A', '2026-12-01')->>'is_balanced', 'false');
-- Each side alone. S: stock without GL. G: GL without stock.
SELECT pg_temp.mkorg('S', 'Asia/Riyadh'), pg_temp.mkorg('G', 'Asia/Riyadh');
SELECT pg_temp.inc('S', 50, 10, '2026-11-30', 'S-1');
SELECT pg_temp.gl('G', '2026-11-30', '1310', '2110', 500);
SELECT pg_temp.rec_is('stock without GL', 'S', '2026-11-30', 0, 500, 'unbalanced');
SELECT pg_temp.rec_is('GL without stock', 'G', '2026-11-30', 500, 0, 'unbalanced');

-- ---------------------------------------------------------------------------------------------------------------
-- 7. Cancel of an adjustment: before it, after it, after the cancel (both functions and the GL)
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.mkorg('Q', 'Asia/Riyadh');
SELECT set_config('ap.today', (now() AT TIME ZONE 'Asia/Riyadh')::date::text, true);
SELECT set_config('ap.d0', ((now() AT TIME ZONE 'Asia/Riyadh')::date - 3)::text, true);
SELECT set_config('ap.d1', ((now() AT TIME ZONE 'Asia/Riyadh')::date - 2)::text, true);
SELECT pg_temp.inc('Q', 50, 10, current_setting('ap.d0')::date, 'Q-1');
SELECT pg_temp.gl('Q', current_setting('ap.d0')::date, '1310', '2110', 500);
-- Before the adjustment.
SELECT pg_temp.eqt('Q before adj', pg_temp.bal('Q', current_setting('ap.d0')::date), '50.0000/500.0000');
SELECT pg_temp.rec_is('Q before adj', 'Q', current_setting('ap.d0')::date, 500, 500, 'balanced');
SELECT set_config('ap.adj_q', pg_temp.adjust('Q', 50, 10, 10, current_setting('ap.d1')::date)::text, true);
-- After the adjustment (its GL comes from the submit RPC: Dr inventory 100 / Cr gain 100 on d1).
SELECT pg_temp.eqt('Q after adj d0', pg_temp.bal('Q', current_setting('ap.d0')::date), '50.0000/500.0000');
SELECT pg_temp.eqt('Q after adj d1', pg_temp.bal('Q', current_setting('ap.d1')::date), '60.0000/600.0000');
SELECT pg_temp.eqt('Q after adj today', pg_temp.bal('Q', current_setting('ap.today')::date), '60.0000/600.0000');
SELECT pg_temp.rec_is('Q after adj d0', 'Q', current_setting('ap.d0')::date, 500, 500, 'balanced');
SELECT pg_temp.rec_is('Q after adj d1', 'Q', current_setting('ap.d1')::date, 600, 600, 'balanced');
SELECT pg_temp.rec_is('Q after adj today', 'Q', current_setting('ap.today')::date, 600, 600, 'balanced');
SELECT pg_temp.eqt('Q bin after adj', pg_temp.bin('Q'), '60.0000/600.0000');
SELECT public.rpc_cancel_stock_adjustment(current_setting('ap.adj_q')::uuid, 'ap212 cancel');
-- The reversal row offsets the original: quantity, value, product and warehouse; one reversal; dated today (local).
SELECT pg_temp.eqn('Q one original, cancelled', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE voucher_id = current_setting('ap.adj_q')::uuid AND voucher_type = 'Stock Adjustment' AND is_cancelled), 1);
SELECT pg_temp.eqn('Q one reversal', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE voucher_id = current_setting('ap.adj_q')::uuid AND voucher_type = 'Stock Adjustment Reversal'), 1);
SELECT pg_temp.ok('Q reversal offsets the original', (
  SELECT r.actual_qty = -o.actual_qty AND r.stock_value_difference = -o.stock_value_difference AND r.actual_qty = -10
     AND r.stock_value_difference = -100 AND r.product_id = o.product_id AND r.warehouse_id = o.warehouse_id
     AND r.product_id = t.prod AND r.warehouse_id = t.wh AND NOT r.is_cancelled AND r.entry_seq > o.entry_seq
     AND r.posting_date = current_setting('ap.today')::date
  FROM public.stock_ledger_entries o, public.stock_ledger_entries r, t_org t
  WHERE o.voucher_id = current_setting('ap.adj_q')::uuid AND o.voucher_type = 'Stock Adjustment'
    AND r.voucher_id = o.voucher_id AND r.voucher_type = 'Stock Adjustment Reversal' AND t.k = 'Q'));
SELECT pg_temp.eqt('Q reversal GL date', (SELECT e.entry_date::text FROM public.stock_adjustments a JOIN public.gl_entries e
  ON e.id = a.canonical_reversal_gl_entry_id WHERE a.id = current_setting('ap.adj_q')::uuid), current_setting('ap.today'));
-- A second cancel is a no-op: no second reversal row, no second entry.
SELECT pg_temp.eqt('Q second cancel duplicate', public.rpc_cancel_stock_adjustment(current_setting('ap.adj_q')::uuid, 'again')->>'duplicate', 'true');
SELECT pg_temp.eqn('Q still one reversal', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE voucher_id = current_setting('ap.adj_q')::uuid AND voucher_type = 'Stock Adjustment Reversal'), 1);
SELECT pg_temp.eqn('Q GL entries', (SELECT count(*) FROM public.gl_entries WHERE org_id = pg_temp.o('Q')), 3);
-- After the cancel: history before today is unchanged; today is back to 50.
SELECT pg_temp.eqt('Q after cancel d0', pg_temp.bal('Q', current_setting('ap.d0')::date), '50.0000/500.0000');
SELECT pg_temp.eqt('Q after cancel d1', pg_temp.bal('Q', current_setting('ap.d1')::date), '60.0000/600.0000');
SELECT pg_temp.eqt('Q after cancel today', pg_temp.bal('Q', current_setting('ap.today')::date), '50.0000/500.0000');
SELECT pg_temp.eqt('Q bin after cancel', pg_temp.bin('Q'), '50.0000/500.0000');
SELECT pg_temp.rec_is('Q after cancel d0', 'Q', current_setting('ap.d0')::date, 500, 500, 'balanced');
SELECT pg_temp.rec_is('Q after cancel d1', 'Q', current_setting('ap.d1')::date, 600, 600, 'balanced');
SELECT pg_temp.rec_is('Q after cancel today', 'Q', current_setting('ap.today')::date, 500, 500, 'balanced');

-- ---------------------------------------------------------------------------------------------------------------
-- 8. Zero quantity with a residual value
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.mkorg('E', 'Asia/Riyadh');
INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date,
                                         actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, org_id, docstatus)
SELECT 'AP212 Residual', gen_random_uuid(), v.n, t.prod, t.wh, '2026-11-30', v.q, 0, 0, 0, v.d, t.org, 1
FROM t_org t, (VALUES ('E-in', 3::numeric, 31::numeric), ('E-out', -3, -30)) v(n, q, d) WHERE t.k = 'E';
SELECT pg_temp.eqn('E qty', (SELECT quantity FROM t_org t, public.get_stock_balance_at_date(t.prod, t.wh, '2026-11-30') WHERE t.k = 'E'), 0);
SELECT pg_temp.eqn('E rate', (SELECT valuation_rate FROM t_org t, public.get_stock_balance_at_date(t.prod, t.wh, '2026-11-30') WHERE t.k = 'E'), 0);
SELECT pg_temp.eqn('E value kept', (SELECT stock_value FROM t_org t, public.get_stock_balance_at_date(t.prod, t.wh, '2026-11-30') WHERE t.k = 'E'), 1);
SELECT pg_temp.rec_is('E residual shown', 'E', '2026-11-30', 0, 1, 'unbalanced');

-- ---------------------------------------------------------------------------------------------------------------
-- 9. Boundary: historical rows (before 212: entry_seq NULL, UTC posting_time) and new rows
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.mkorg('H', 'Asia/Riyadh'), pg_temp.mkorg('J', 'Asia/Riyadh');
ALTER TABLE public.stock_ledger_entries DISABLE TRIGGER zz_sle_entry_seq_local_time_212;
SELECT pg_temp.inc('H', 40, 10, '2026-11-20', 'H-hist-1'), pg_temp.inc('J', 40, 10, '2026-11-20', 'J-hist-1');
SELECT set_config('ap.adj_h', pg_temp.adjust('H', 40, 10, 10, '2026-11-25')::text, true);
SELECT set_config('ap.adj_j', pg_temp.adjust('J', 40, 10, 10, '2026-11-25')::text, true);
ALTER TABLE public.stock_ledger_entries ENABLE TRIGGER zz_sle_entry_seq_local_time_212;
SELECT pg_temp.eqn('historical rows unnumbered', (SELECT count(*) FROM public.stock_ledger_entries
  WHERE org_id IN (pg_temp.o('H'), pg_temp.o('J')) AND entry_seq IS NULL), 4);
-- H: a new document, explicitly dated BEFORE the historical adjustment, then the cancel: refused (inserted after it).
SELECT pg_temp.inc('H', 3, 10, '2026-11-22', 'H-new-backdated');
SELECT pg_temp.err('H cancel refused', format('SELECT public.rpc_cancel_stock_adjustment(%L, ''ap212'')', current_setting('ap.adj_h')), 'LATER_STOCK_MOVEMENT_EXISTS');
SELECT pg_temp.eqt('H 21 Nov', pg_temp.bal('H', '2026-11-21'), '40.0000/400.0000');
SELECT pg_temp.eqt('H 22 Nov', pg_temp.bal('H', '2026-11-22'), '43.0000/430.0000');
SELECT pg_temp.eqt('H 25 Nov', pg_temp.bal('H', '2026-11-25'), '53.0000/530.0000');
SELECT pg_temp.eqt('H bin', pg_temp.bin('H'), '53.0000/530.0000');
-- J: no new movement; the cancel of the historical adjustment restores the historical receipt and numbers its reversal.
SELECT public.rpc_cancel_stock_adjustment(current_setting('ap.adj_j')::uuid, 'ap212 cancel');
SELECT pg_temp.eqt('J bin after cancel', pg_temp.bin('J'), '40.0000/400.0000');
SELECT pg_temp.ok('J original stays unnumbered, reversal numbered', (
  SELECT bool_and(CASE WHEN voucher_type = 'Stock Adjustment Reversal' THEN entry_seq IS NOT NULL ELSE entry_seq IS NULL END)
  FROM public.stock_ledger_entries WHERE org_id = pg_temp.o('J')));
SELECT pg_temp.eqt('J 25 Nov', pg_temp.bal('J', '2026-11-25'), '50.0000/500.0000');
SELECT pg_temp.eqt('J today', pg_temp.bal('J', (now() AT TIME ZONE 'Asia/Riyadh')::date), '40.0000/400.0000');

-- ---------------------------------------------------------------------------------------------------------------
-- 10. Catalog
-- ---------------------------------------------------------------------------------------------------------------
SELECT pg_temp.ok('helpers not executable by clients', NOT has_function_privilege('authenticated', 'wardah_internal.org_local_now_212(uuid,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'wardah_internal.org_local_date_212(uuid,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'wardah_internal.org_local_date_212(uuid,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'wardah_internal.org_local_date_212(uuid,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'wardah_internal.org_posting_date_212(uuid,date)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'wardah_internal.org_timezone_name_212(text)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'wardah_internal.gl_entry_org_zone_guard_212()', 'EXECUTE'));
SELECT pg_temp.ok('sequence not usable by clients', NOT has_sequence_privilege('authenticated', 'wardah_internal.sle_entry_seq_212', 'USAGE')
  AND NOT has_sequence_privilege('service_role', 'wardah_internal.sle_entry_seq_212', 'USAGE'));
SELECT pg_temp.eqn('four 212 triggers enabled', (SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'zz\_%\_212' ESCAPE '\' AND tgenabled = 'O'), 4);

\o
ROLLBACK;
\echo ORG_LOCAL_DATE_212_ACCEPTANCE_OK
