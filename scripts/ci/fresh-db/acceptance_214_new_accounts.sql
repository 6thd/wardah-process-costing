-- Acceptance for Migration 214, review 2026-12-07 P1 (paper ت8-و): an inventory account created after the cutover has
-- an opening of zero, also after movements on it and after remaps from it and back to it; a historical account
-- whose opening is missing is refused (remap, new warehouse) and reported CUTOVER_OPENING_MISSING by the
-- reconciliation whatever its balance (zero or not), for the current date and for dates before and after the events.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_new_accounts.sql
-- The checks do not stop at the first failure: every check is recorded and the run ends with
-- GL214_NEW_ACCOUNTS: ALL PASS, or raises GL214_NEW_ACCOUNTS_FAIL listing every failed check. This is how CI shows
-- the RED half on the 214 body before the fix (13e110d1), check by check.
--
-- Dates (L = the organization's local date): history at L-3, cutover at L-2, first remap at L-1, the rest at L.
--   WA (1310): fixture stock P1 3 kg = 10.0000, P2 1 kg = 1.0050 -> opening 10.00 + 1.01 = 11.01.
--   WB (1320): P2 4 kg x 10.00 = 40.0000 at L-3 -> opening 40.00.
--   WC (1398): linked before the cutover, P1 5 kg = 50.0000 at L-3, journal 50.00 at L-3, NO opening (nonzero).
--   WD (1397): linked before the cutover, empty, no journal, NO opening (zero balance).
--   1394: journal +5.00 and -5.00 at L-3 (net zero), never linked, NO opening.
--   1395: journal 50.00 at L-3, never linked to any warehouse, no remap event, NO opening (review 2026-12-07 P1:
--         a GL-only historical inventory account; it must appear in the reconciliation itself).
--   1396: created after the cutover (no history).
\set ON_ERROR_STOP 1
BEGIN;
DO $chk$
BEGIN
  IF to_regclass('wardah_internal.inventory_gl_gates_214') IS NULL THEN
    RAISE EXCEPTION 'GL214_NOT_APPLIED';
  END IF;
END
$chk$;
\i acceptance_214_fixtures.sql

CREATE TEMP TABLE t214n_results (n serial, label text, ok boolean, detail text);
CREATE FUNCTION pg_temp.ok(p boolean, p_label text, p_detail text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO t214n_results(label, ok, detail) VALUES (p_label, p IS TRUE, p_detail);
  RAISE NOTICE '% %', CASE WHEN p IS TRUE THEN 'PASS' ELSE 'FAIL' END, p_label;
END
$fn$;
-- Runs p_sql; a failure is recorded (not raised) and leaves no effect.
CREATE FUNCTION pg_temp.run(p_sql text, p_label text) RETURNS boolean LANGUAGE plpgsql AS $fn$
DECLARE v_msg text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  END;
  PERFORM pg_temp.ok(v_msg IS NULL, p_label, v_msg);
  RETURN v_msg IS NULL;
END
$fn$;
-- Expects p_sql to be refused with p_code and to leave no effect; if it is accepted, its effect is undone too.
CREATE FUNCTION pg_temp.refused(p_sql text, p_code text, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_msg text; v_before text := pg_temp.state(); v_after text;
BEGIN
  BEGIN
    EXECUTE p_sql;
    v_after := pg_temp.state();
    RAISE EXCEPTION 'T214N_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  END;
  IF v_msg = 'T214N_ACCEPTED' THEN
    PERFORM pg_temp.ok(false, p_label, 'accepted, expected ' || p_code);
  ELSE
    PERFORM pg_temp.ok(v_msg LIKE p_code || '%' AND pg_temp.state() = v_before, p_label, v_msg);
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, gl_amount, gl_account_id), ';' ORDER BY id) FROM public.stock_ledger_entries
      WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, account_id, debit, credit), ';' ORDER BY id) FROM public.gl_entry_lines
      WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, inventory_account_id), ';' ORDER BY id) FROM public.warehouses
      WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT count(*) FROM wardah_internal.warehouse_account_events_214)))
$fn$;
CREATE FUNCTION pg_temp.bal(p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  JOIN public.gl_accounts a ON a.id = l.account_id
  WHERE g.org_id = '52140214-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND a.code = p_code
$fn$;
CREATE FUNCTION pg_temp.recon(p_as_of date) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a08', format(
    'public.rpc_subledger_gl_reconciliation(%L::date, %L::uuid)', p_as_of, '52140214-0000-0000-0000-0000000000a1'))
$fn$;
CREATE FUNCTION pg_temp.acc(p_as_of date, p_code text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT a FROM jsonb_array_elements(pg_temp.recon(p_as_of)->'p2'->'accounts') a WHERE a->>'code' = p_code
$fn$;
-- Every account other than the historical ones whose opening is missing is exactly balanced, and WIP and rounding too.
CREATE FUNCTION pg_temp.rest_balanced(p_as_of date) RETURNS boolean LANGUAGE sql AS $fn$
  SELECT bool_and(a->>'status' = 'balanced' AND (a->>'difference')::numeric = 0)
         AND (pg_temp.recon(p_as_of)->'p2'->'wip'->>'difference')::numeric = 0
         AND (pg_temp.recon(p_as_of)->'p2'->'rounding'->>'difference')::numeric = 0
  FROM jsonb_array_elements(pg_temp.recon(p_as_of)->'p2'->'accounts') a WHERE a->>'code' NOT IN ('1394', '1395', '1397', '1398')
$fn$;
CREATE FUNCTION pg_temp.remap(p_wh uuid, p_acc text, p_date date, p_key text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05',
    format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, (SELECT id FROM public.gl_accounts WHERE org_id = %L AND code = %L), %L::date, ''test'', %L)',
           '52140214-0000-0000-0000-0000000000a1', p_wh, '52140214-0000-0000-0000-0000000000a1', p_acc, p_date, p_key))
$fn$;
-- A posted journal entry by the owner (mode none here: before the cutover no control-account guard applies).
CREATE FUNCTION pg_temp.je(p_date date, p_dr text, p_cr text, p_amount numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL214N-' || substr(v::text, 1, 8), p_date, 'manual', 'draft', p_amount, p_amount);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  SELECT '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, x.n, a.id, x.dr, x.cr
  FROM (VALUES (1, p_dr, p_amount, 0::numeric), (2, p_cr, 0::numeric, p_amount)) x(n, code, dr, cr)
  JOIN public.gl_accounts a ON a.org_id = '52140214-0000-0000-0000-0000000000a1' AND a.code = x.code;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
$fn$;

SELECT set_config('f.l3', (current_setting('f.l')::date - 3)::text, false),
       set_config('f.l2', (current_setting('f.l')::date - 2)::text, false),
       set_config('f.l1', (current_setting('f.l')::date - 1)::text, false);
-- The previous year's months too (L-3 may fall in it).
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT '52140214-0000-0000-0000-0000000000a1', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d,
       (d + interval '1 month' - interval '1 day')::date, extract(year FROM d)::int, 'open'
FROM generate_series(make_date(current_setting('f.y')::int - 1, 1, 1), make_date(current_setting('f.y')::int - 1, 12, 1), interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;

-- ============================================================================================================
-- History (mode none).
-- ============================================================================================================
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000001394', '52140214-0000-0000-0000-0000000000a1', '1394', 'Old inventory, net zero', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001395', '52140214-0000-0000-0000-0000000000a1', '1395', 'Old inventory, unlinked 50', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001397', '52140214-0000-0000-0000-0000000000a1', '1397', 'Inventory D', 'ASSET', 'inventory', 'DEBIT'),
  ('52140214-0000-0000-0000-000000001398', '52140214-0000-0000-0000-0000000000a1', '1398', 'Inventory C', 'ASSET', 'inventory', 'DEBIT');
INSERT INTO public.warehouses (id, org_id, code, name, inventory_account_id) VALUES
  ('52140214-0000-0000-0000-0000000000f3', '52140214-0000-0000-0000-0000000000a1', 'GL214-WC', 'Raw C', '52140214-0000-0000-0000-000000001398'),
  ('52140214-0000-0000-0000-0000000000f4', '52140214-0000-0000-0000-0000000000a1', 'GL214-WD', 'Raw D', '52140214-0000-0000-0000-000000001397');
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f2',
  '52140214-0000-0000-0000-0000000000f2', 4, 10.00, 'Opening Stock', gen_random_uuid(), 'GL214N-WB', current_setting('f.l3')::date, NULL::uuid);
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f1',
  '52140214-0000-0000-0000-0000000000f3', 5, 10.00, 'Opening Stock', gen_random_uuid(), 'GL214N-WC', current_setting('f.l3')::date, NULL::uuid);
SELECT pg_temp.je(current_setting('f.l3')::date, '1398', '3200', 50.00);
SELECT pg_temp.je(current_setting('f.l3')::date, '1394', '3200', 5.00);
SELECT pg_temp.je(current_setting('f.l3')::date, '3200', '1394', 5.00);
SELECT pg_temp.je(current_setting('f.l3')::date, '1395', '3200', 50.00);

-- The history is committed before the cutover (its deferred checks run here, as at that COMMIT).
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
-- ============================================================================================================
-- Cutover at L-2 (fixture, what the cutover writes): openings 1310 11.01, 1320 40.00, WIP 0; the cutover omits 1397
-- and 1398 (their openings are missing: the error ت8-و must expose).
-- ============================================================================================================
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('52140214-0000-0000-0000-00000000c0a0', '52140214-0000-0000-0000-0000000000a1', 'GL214N-CUT', current_setting('f.l2')::date,
        'adjustment', 'draft', 51.01, 51.01, 'INVENTORY_CUTOVER');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0a0', 1, '52140214-0000-0000-0000-000000001310', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0a0', 2, '52140214-0000-0000-0000-000000001320', 40.00, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0a0', 3, '52140214-0000-0000-0000-000000003200', 0, 51.01);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '52140214-0000-0000-0000-00000000c0a0';
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310', 'inventory', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320', 'inventory', 40.00, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001340', 'wip', 0, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
SELECT '52140214-0000-0000-0000-0000000000a1', current_setting('f.l2')::date, max(entry_seq), '52140214-0000-0000-0000-00000000c0a0'
FROM public.stock_ledger_entries;
INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
VALUES ('52140214-0000-0000-0000-00000000c0a0', '52140214-0000-0000-0000-0000000000a1', 'inventory_cutover', 'fixture');
-- The account created after the cutover.
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000001396', '52140214-0000-0000-0000-0000000000a1', '1396', 'Inventory E (new)', 'ASSET', 'inventory', 'DEBIT');

SELECT pg_temp.ok(pg_temp.recon(current_setting('f.l3')::date)->>'method' IS DISTINCT FROM 'p2',
                  'N0a as of L-3 (before the cutover): the 212 method, not p2');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l2')::date, '1398')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l2')::date, '1398')->>'difference' IS NULL,
                  'N0b historical 1398 (balance 50.00) without opening: CUTOVER_OPENING_MISSING, no numeric difference',
                  pg_temp.acc(current_setting('f.l2')::date, '1398')::text);
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l2')::date, '1397')->>'status' = 'CUTOVER_OPENING_MISSING',
                  'N0c historical 1397 at ZERO balance (linked at the cutover) without opening: CUTOVER_OPENING_MISSING, not balanced',
                  pg_temp.acc(current_setting('f.l2')::date, '1397')::text);
SELECT pg_temp.ok(NOT (pg_temp.recon(current_setting('f.l2')::date)->>'all_balanced')::boolean
                  AND pg_temp.rest_balanced(current_setting('f.l2')::date),
                  'N0d as of the cutover: not all balanced only because of 1394, 1395, 1397 and 1398; everything else exactly zero');
-- Review 2026-12-07 P1: GL-only historical inventory accounts (no opening, no warehouse, no remap event) are in the
-- reconciliation itself, at zero and at a nonzero balance.
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l2')::date, '1394')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l2')::date, '1394')->>'opening_basis' = 'missing'
                  AND (pg_temp.acc(current_setting('f.l2')::date, '1394')->>'gl')::numeric = 0,
                  'N0e historical 1394 (GL-only, net ZERO, never linked) is in the reconciliation: CUTOVER_OPENING_MISSING',
                  COALESCE(pg_temp.acc(current_setting('f.l2')::date, '1394')::text, 'absent from the reconciliation'));
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l2')::date, '1395')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l2')::date, '1395')->>'difference' IS NULL
                  AND (pg_temp.acc(current_setting('f.l2')::date, '1395')->>'gl')::numeric = 50.00,
                  'N0f historical 1395 (GL-only, 50.00, never linked, no remap) is in the reconciliation: CUTOVER_OPENING_MISSING',
                  COALESCE(pg_temp.acc(current_setting('f.l2')::date, '1395')::text, 'absent from the reconciliation'));

-- ============================================================================================================
-- New account 1396: remap WB 1320 -> 1396 at L-1 (reclass 40.00).
-- ============================================================================================================
SELECT pg_temp.run(format('SELECT pg_temp.remap(%L, ''1396'', %L, ''n1'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l1')),
                   'N1a remap WB to the new account 1396 at L-1 is accepted');
SELECT pg_temp.ok(pg_temp.bal('1396') = 40.00 AND pg_temp.bal('1320') = 0,
                  'N1b reclass 40.00: 1396 = 40.00, 1320 = 0.00');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l1')::date, '1396')->>'status' = 'balanced'
                  AND (pg_temp.acc(current_setting('f.l1')::date, '1396')->>'opening')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.l1')::date, '1396')->>'gl')::numeric = 40.00
                  AND (pg_temp.acc(current_setting('f.l1')::date, '1396')->>'difference')::numeric = 0,
                  'N1c as of L-1: 1396 created after the cutover: opening 0, subledger 40.00 = GL 40.00, balanced',
                  pg_temp.acc(current_setting('f.l1')::date, '1396')::text);
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l2')::date, '1396')->>'status' = 'balanced'
                  AND (pg_temp.acc(current_setting('f.l2')::date, '1396')->>'gl')::numeric = 0,
                  'N1d as of L-2 (before the remap): 1396 zero and balanced', pg_temp.acc(current_setting('f.l2')::date, '1396')::text);
SELECT pg_temp.ok(pg_temp.rest_balanced(current_setting('f.l1')::date) AND pg_temp.rest_balanced(current_setting('f.l2')::date),
                  'N1e as of L-2 and L-1: everything except the four historical accounts exactly zero');

-- Issue P2 1 kg from WB at L: 4 kg 40.0000 -> svd -10.0000; 1396 -10.00, WIP +10.00.
SELECT pg_temp.run($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e101', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1,"w":"52140214-0000-0000-0000-0000000000f2"}]')$q$,
                   'N2a issue from WB at L (posts to 1396)');
SELECT pg_temp.ok(pg_temp.bal('1396') = 30.00 AND pg_temp.bal('1340') = 10.00
                  AND (SELECT gl_account_id = '52140214-0000-0000-0000-000000001396' AND gl_amount = -10.00
                       FROM public.stock_ledger_entries WHERE voucher_type = 'Material Consumption' AND warehouse_id = '52140214-0000-0000-0000-0000000000f2'
                       ORDER BY entry_seq DESC LIMIT 1),
                  'N2b the issue row keeps 1396 with gl_amount -10.00; 1396 = 30.00, WIP = 10.00');
-- Receipt into the new account: the return of 0.5 kg of that issue at its original cost 5.0000 (the 214 inbound writer;
-- purchase receipts are converted by the separate pre-launch migration, ت10).
SELECT set_config('f.c', (SELECT (result->'consumption_ids'->>0) FROM wardah_internal.material_issue_events
                          WHERE event_id = '52140214-0000-0000-0000-00000000e101'), false);
SELECT pg_temp.run(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a01',
  format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', %L)', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.c'), '52140214-0000-0000-0000-00000000f101')), 'N3a receipt (return 0.5 kg) into WB at L');
SELECT pg_temp.ok(pg_temp.bal('1396') = 35.00 AND pg_temp.bal('1340') = 5.00,
                  'N3b 1396 = 35.00 after the receipt, WIP = 5.00');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l')::date, '1396')->>'status' = 'balanced'
                  AND (pg_temp.acc(current_setting('f.l')::date, '1396')->>'opening')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.l')::date, '1396')->>'subledger')::numeric = 35.00,
                  'N3c as of L after movements: 1396 still opening 0 (created after the cutover), 35.00 = 35.00',
                  pg_temp.acc(current_setting('f.l')::date, '1396')::text);

-- Remap away from 1396 and back to it.
SELECT pg_temp.run(format('SELECT pg_temp.remap(%L, ''1320'', %L, ''n4'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                   'N4a remap WB 1396 -> 1320 at L');
SELECT pg_temp.ok(pg_temp.bal('1396') = 0 AND pg_temp.bal('1320') = 35.00, 'N4b reclass 35.00 back to 1320');
SELECT pg_temp.run(format('SELECT pg_temp.remap(%L, ''1396'', %L, ''n5'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                   'N5a remap WB 1320 -> 1396 again (the new account is not historical because a remap event names it)');
SELECT pg_temp.ok(pg_temp.bal('1396') = 35.00 AND pg_temp.bal('1320') = 0, 'N5b 1396 = 35.00 again');
-- Another issue on the new account after the round trip: 0.5 kg at 10.00 = 5.0000.
SELECT pg_temp.run($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e102', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":0.5,"w":"52140214-0000-0000-0000-0000000000f2"}]')$q$,
                   'N6a issue from WB at L after the round trip');
SELECT pg_temp.ok(pg_temp.bal('1396') = 30.00 AND pg_temp.bal('1340') = 10.00, 'N6b 1396 = 30.00, WIP = 10.00');
SELECT pg_temp.ok((SELECT sum(gl_amount) = 30.00 FROM public.stock_ledger_entries WHERE gl_account_id = '52140214-0000-0000-0000-000000001396')
                  AND pg_temp.acc(current_setting('f.l')::date, '1396')->>'status' = 'balanced'
                  AND pg_temp.acc(current_setting('f.l')::date, '1396')->>'opening_basis' = 'created_after_cutover',
                  'N6c 1396 = 0 + (40 - 10 + 5 - 35 + 35 - 5) = 30.00 = GL; opening basis: created after the cutover',
                  pg_temp.acc(current_setting('f.l')::date, '1396')::text);
SELECT pg_temp.ok(pg_temp.rest_balanced(current_setting('f.l')::date)
                  AND pg_temp.rest_balanced(current_setting('f.l1')::date)
                  AND pg_temp.rest_balanced(current_setting('f.l2')::date),
                  'N6d current and as-of (L-2, L-1, L): every account except the four historical ones exactly zero, WIP and rounding zero');
SELECT pg_temp.ok((pg_temp.acc(current_setting('f.l1')::date, '1396')->>'gl')::numeric = 40.00
                  AND (pg_temp.acc(current_setting('f.l1')::date, '1320')->>'gl')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.l2')::date, '1320')->>'gl')::numeric = 40.00,
                  'N6e as-of stays stable after the later events: L-1 1396 40.00 / 1320 0.00; L-2 1320 40.00');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l')::date, '1397')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l')::date, '1398')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l1')::date, '1397')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND NOT (pg_temp.recon(current_setting('f.l')::date)->>'all_balanced')::boolean,
                  'N6f historical accounts stay CUTOVER_OPENING_MISSING (zero and nonzero), as of L-1 and L; not all balanced');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.l')::date, '1394')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l')::date, '1395')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND pg_temp.acc(current_setting('f.l1')::date, '1395')->>'status' = 'CUTOVER_OPENING_MISSING',
                  'N6g GL-only historical 1394 (zero) and 1395 (50.00) stay CUTOVER_OPENING_MISSING as of L-1 and L');
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1395'', %L, ''h6'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                       'CUTOVER_OPENING_MISSING', 'H6 remap to GL-only historical 1395 (50.00, never linked)');

-- ============================================================================================================
-- Historical accounts whose opening is missing: refused before any write.
-- ============================================================================================================
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1398'', %L, ''h1'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                       'CUTOVER_OPENING_MISSING', 'H1 remap to historical 1398 (nonzero, journal and link before the cutover)');
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1397'', %L, ''h2'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                       'CUTOVER_OPENING_MISSING', 'H2 remap to historical 1397 (zero balance, linked at the cutover, no journal)');
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1394'', %L, ''h3'')', '52140214-0000-0000-0000-0000000000f2', current_setting('f.l')),
                       'CUTOVER_OPENING_MISSING', 'H3 remap to historical 1394 (journal before the cutover netting zero, never linked)');
SELECT pg_temp.refused($q$INSERT INTO public.warehouses (org_id, code, name, inventory_account_id)
                          VALUES ('52140214-0000-0000-0000-0000000000a1', 'GL214-WE', 'Raw E', '52140214-0000-0000-0000-000000001398')$q$,
                       'CUTOVER_OPENING_MISSING', 'H4 a new warehouse after the cutover linked to historical 1398');
SELECT pg_temp.run($q$INSERT INTO public.warehouses (org_id, code, name, inventory_account_id)
                      VALUES ('52140214-0000-0000-0000-0000000000a1', 'GL214-WF', 'Raw F', '52140214-0000-0000-0000-000000001396')$q$,
                   'H5 a new warehouse after the cutover linked to the new account 1396 is accepted');

SET CONSTRAINTS ALL IMMEDIATE;
DO $end$
DECLARE v text;
BEGIN
  SELECT string_agg(label || COALESCE(' [' || detail || ']', ''), E'\n' ORDER BY n) INTO v FROM t214n_results WHERE NOT ok;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION E'GL214_NEW_ACCOUNTS_FAIL (% of % checks):\n%', (SELECT count(*) FROM t214n_results WHERE NOT ok),
      (SELECT count(*) FROM t214n_results), v;
  END IF;
  RAISE NOTICE 'GL214_NEW_ACCOUNTS: ALL PASS (% checks)', (SELECT count(*) FROM t214n_results);
END
$end$;
ROLLBACK;
