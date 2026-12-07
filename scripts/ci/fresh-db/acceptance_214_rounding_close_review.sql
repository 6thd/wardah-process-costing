-- Acceptance for Migration 214, review 2026-12-07 (owner, 03:00Z): an independent review of the rounding-account
-- year close when (F1) the ROUNDING_DIFFERENCE mapping is deactivated after a rounding balance was posted, and (F2)
-- the mapping is changed from account A (5990) to account B (5992) during the year. Before the fix both recorded a
-- close that was false: F1 a zero close over a posted 0.01 (the year read on no account), F2 a close of B alone that
-- left A's balance of the year open. After the fix: F1 refused ROUNDING_DIFFERENCE_MAPPING_MISSING, F2 refused
-- ROUNDING_YEAR_BALANCE_ON_OTHER_ACCOUNT (named) until A is moved to B; no false zero close in any case; A stays
-- under the closed-year guard and in the rounding identity after the change.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_rounding_close_review.sql
-- The checks do not stop at the first failure; the run ends with GL214_ROUNDING_CLOSE: ALL PASS, or raises
-- GL214_ROUNDING_CLOSE_FAIL listing every failed check (CI shows the RED half on the 214 body of 0519c0b7).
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

CREATE TEMP TABLE t214r_results (n serial, label text, ok boolean, detail text);
CREATE FUNCTION pg_temp.ok(p boolean, p_label text, p_detail text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO t214r_results(label, ok, detail) VALUES (p_label, p IS TRUE, p_detail);
  RAISE NOTICE '% %', CASE WHEN p IS TRUE THEN 'PASS' ELSE 'FAIL' END, p_label;
END
$fn$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value, stock_value_difference, gl_amount, gl_account_id), ';' ORDER BY id)
       FROM public.stock_ledger_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value), ';' ORDER BY id)
       FROM public.bins WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, cost_material), ';' ORDER BY id)
       FROM public.stage_wip_log WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, value), ';' ORDER BY id)
       FROM wardah_internal.mfg_issue_movements_207 WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, status, entry_date, total_debit), ';' ORDER BY id)
       FROM public.gl_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, account_id, debit, credit), ';' ORDER BY id)
       FROM public.gl_entry_lines WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT count(*) FROM wardah_internal.inventory_gl_rounding_sources_214),
    (SELECT count(*) FROM wardah_internal.rounding_year_events_214),
    (SELECT count(*) FROM wardah_internal.warehouse_account_events_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_pending_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_txn_markers_214),
    (SELECT count(*) FROM public.material_consumption WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, inventory_account_id), ';' ORDER BY id)
       FROM public.warehouses WHERE org_id = '52140214-0000-0000-0000-0000000000a1')))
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
DECLARE v_msg text; v_before text := pg_temp.state();
BEGIN
  BEGIN
    EXECUTE p_sql;
    RAISE EXCEPTION 'T214R_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  END;
  IF v_msg = 'T214R_ACCEPTED' THEN
    PERFORM pg_temp.ok(false, p_label, 'accepted, expected ' || p_code);
  ELSE
    PERFORM pg_temp.ok(v_msg LIKE p_code || '%' AND pg_temp.state() = v_before, p_label, v_msg);
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.bal(p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  JOIN public.gl_accounts a ON a.id = l.account_id
  WHERE g.org_id = '52140214-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND a.code = p_code
$fn$;
CREATE FUNCTION pg_temp.acct(p_code text, p_active boolean, p_posting boolean) RETURNS void LANGUAGE sql AS $fn$
  UPDATE public.gl_accounts SET is_active = p_active, allow_posting = p_posting
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND code = p_code
$fn$;
CREATE FUNCTION pg_temp.mappings_active() RETURNS boolean LANGUAGE sql AS $fn$
  SELECT count(*) = 2 AND bool_and(is_active) FROM public.gl_event_mappings
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND event_code IN ('MATERIAL_ISSUE', 'ROUNDING_DIFFERENCE')
$fn$;
CREATE FUNCTION pg_temp.remap(p_wh uuid, p_acc text, p_key text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05',
    format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, (SELECT id FROM public.gl_accounts WHERE org_id = %L AND code = %L), %L::date, ''test'', %L)',
           '52140214-0000-0000-0000-0000000000a1', p_wh, '52140214-0000-0000-0000-0000000000a1', p_acc, current_setting('f.l'), p_key))
$fn$;
CREATE FUNCTION pg_temp.close_year(p_re text DEFAULT '3200') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a04', format('public.rpc_close_rounding_year_214(%L, %s, (SELECT id FROM public.gl_accounts WHERE org_id = %L AND code = %L), ''year end'')',
    '52140214-0000-0000-0000-0000000000a1', current_setting('f.y'), '52140214-0000-0000-0000-0000000000a1', p_re))
$fn$;
CREATE FUNCTION pg_temp.reopen_year() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a04', format('public.rpc_reopen_rounding_year_214(%L, %s, ''correction'')',
    '52140214-0000-0000-0000-0000000000a1', current_setting('f.y')))
$fn$;

-- The rounding mapping (owner insert, as the fixture does for MATERIAL_ISSUE): 5990 on both sides.
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code)
VALUES ('52140214-0000-0000-0000-0000000000a1', 'ROUNDING_DIFFERENCE', '5990', '5990');
-- 5992: the second rounding account (B).
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000005992', '52140214-0000-0000-0000-0000000000a1', '5992', 'Rounding B', 'EXPENSE', 'expense', 'DEBIT');
-- Mode p2 by fixture at L (what the cutover writes): bins P1 10.0000 + P2 1.0050 in WA -> 1310 opens 10.00 + 1.01 = 11.01;
-- WB (1320) empty, WIP 0.
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('52140214-0000-0000-0000-00000000c0c0', '52140214-0000-0000-0000-0000000000a1', 'GL214R-CUT', current_setting('f.l')::date,
        'adjustment', 'draft', 11.01, 11.01, 'INVENTORY_CUTOVER');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0c0', 1, '52140214-0000-0000-0000-000000001310', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0c0', 2, '52140214-0000-0000-0000-000000003200', 0, 11.01);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '52140214-0000-0000-0000-00000000c0c0';
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310', 'inventory', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320', 'inventory', 0, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001340', 'wip', 0, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
SELECT '52140214-0000-0000-0000-0000000000a1', current_setting('f.l')::date, max(entry_seq), '52140214-0000-0000-0000-00000000c0c0'
FROM public.stock_ledger_entries;
INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
VALUES ('52140214-0000-0000-0000-00000000c0c0', '52140214-0000-0000-0000-0000000000a1', 'inventory_cutover', 'fixture');

CREATE FUNCTION pg_temp.ev() RETURNS text LANGUAGE sql AS $fn$
  SELECT COALESCE(string_agg(kind || ':' || amount || ':' || COALESCE((SELECT code FROM public.gl_accounts WHERE id = e.rounding_account_id), '-'), ',' ORDER BY event_seq), '')
  FROM wardah_internal.rounding_year_events_214 e WHERE org_id = '52140214-0000-0000-0000-0000000000a1'
$fn$;
CREATE FUNCTION pg_temp.map(p_code text, p_active boolean DEFAULT true) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a02', format('public.rpc_set_gl_event_mapping(%L, ''ROUNDING_DIFFERENCE'', %L, %L, NULL, NULL, %L)',
    '52140214-0000-0000-0000-0000000000a1', p_code, p_code, p_active))
$fn$;
CREATE FUNCTION pg_temp.recon_round() RETURNS numeric LANGUAGE sql AS $fn$
  SELECT (pg_temp.fx('52140214-0000-0000-0000-000000000a08', format('public.rpc_subledger_gl_reconciliation(%L::date, %L::uuid)',
          current_setting('f.l'), '52140214-0000-0000-0000-0000000000a1'))->'p2'->'rounding'->>'difference')::numeric
$fn$;
CREATE FUNCTION pg_temp.periods(p_status text) RETURNS void LANGUAGE sql AS $fn$
  UPDATE public.accounting_periods SET status = p_status
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND fiscal_year = current_setting('f.y')::int
$fn$;
CREATE FUNCTION pg_temp.je(p_dr text, p_cr text, p_amount numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL214R-' || substr(v::text, 1, 8), current_setting('f.l')::date, 'manual', 'draft', p_amount, p_amount);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  SELECT '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, x.n, a.id, x.dr, x.cr
  FROM (VALUES (1, p_dr, p_amount, 0::numeric), (2, p_cr, 0::numeric, p_amount)) x(n, code, dr, cr)
  JOIN public.gl_accounts a ON a.org_id = '52140214-0000-0000-0000-0000000000a1' AND a.code = x.code;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
$fn$;
-- As after ق9 (the owner stands in for the ق9 migration inside this test transaction only; acceptance Y14).
DO $q9$
BEGIN
  IF to_regprocedure('wardah_internal.rounding_year_fiscal_start_frozen_214(uuid)') IS NOT NULL THEN
    EXECUTE $x$CREATE OR REPLACE FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(p_org uuid) RETURNS boolean
               LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS 'SELECT true'$x$;
  END IF;
END
$q9$;

-- A posted rounding balance on A (5990) in the year: P1 1 kg (-3.33 / +3.33), P1 1 kg (-3.34 / +3.34), then P2 1 kg:
-- inventory -1.01, WIP 7.6717 - 6.6667 -> 7.67 - 6.67 = +1.00, rounding +0.01 on 5990.
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e401', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e402', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e403', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]');
SELECT pg_temp.ok(pg_temp.bal('5990') = 0.01 AND pg_temp.recon_round() = 0, 'F0 rounding +0.01 posted on A (5990); identity zero');

-- ============================================================================================================
-- F1: the mapping deactivated after the balance was posted.
-- ============================================================================================================
SAVEPOINT f1;
SELECT pg_temp.map('5990', false);
SELECT pg_temp.ok(pg_temp.recon_round() = 0, 'F1a mapping inactive: the rounding identity still reads A (0.01 = 0.01), no false difference',
                  pg_temp.recon_round()::text);
SELECT pg_temp.periods('closed');
SELECT pg_temp.refused('SELECT pg_temp.close_year()', 'ROUNDING_DIFFERENCE_MAPPING_MISSING',
                       'F1b close with the mapping inactive over a posted 0.01: refused, no event (no false zero close)');
SELECT pg_temp.ok(pg_temp.ev() = '' AND pg_temp.bal('5990') = 0.01, 'F1c no close event; A still holds 0.01', pg_temp.ev());
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214r_results t \gset
ROLLBACK TO SAVEPOINT f1;
INSERT INTO t214r_results SELECT * FROM json_populate_recordset(NULL::t214r_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214r_results x WHERE x.n = k.n);
-- F1d the next year (no rounding line in it) with the mapping inactive: refused, not recorded as a zero close.
SAVEPOINT f1d;
SELECT pg_temp.map('5990', false);
UPDATE public.accounting_periods SET status = 'closed'
WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND fiscal_year = current_setting('f.y')::int + 1;
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a04',
  format('public.rpc_close_rounding_year_214(%L, %s, %L, ''year end'')', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.y')::int + 1, '52140214-0000-0000-0000-000000003200')),
  'ROUNDING_DIFFERENCE_MAPPING_MISSING', 'F1d mapping inactive, a year without rounding lines: refused, not recorded as a zero close');
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214r_results t \gset
ROLLBACK TO SAVEPOINT f1d;
INSERT INTO t214r_results SELECT * FROM json_populate_recordset(NULL::t214r_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214r_results x WHERE x.n = k.n);

-- ============================================================================================================
-- F2: the mapping changed from A (5990) to B (5992) during the year.
-- Return 0.5 kg of e401 at 1.6667: inventory 3.3333 -> 5.0000 = 5.00 - 3.33 = +1.67; WIP 7.6717 -> 6.0050 =
-- 6.01 - 7.67 = -1.66; rounding -0.01, now on B. Year: A +0.01, B -0.01 (net zero over the two accounts).
-- ============================================================================================================
SELECT pg_temp.map('5992');
SELECT set_config('f.c', (SELECT (result->'consumption_ids'->>0) FROM wardah_internal.material_issue_events
                          WHERE event_id = '52140214-0000-0000-0000-00000000e401'), false);
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', %L)',
  '52140214-0000-0000-0000-0000000000a1', current_setting('f.c'), '52140214-0000-0000-0000-00000000f401'));
SELECT pg_temp.ok(pg_temp.bal('5990') = 0.01 AND pg_temp.bal('5992') = -0.01, 'F2a A +0.01, B -0.01 after the change');
SELECT pg_temp.ok(pg_temp.recon_round() = 0, 'F2b the rounding identity spans A and B: zero', pg_temp.recon_round()::text);
SELECT pg_temp.periods('closed');
SELECT pg_temp.refused('SELECT pg_temp.close_year()', 'ROUNDING_YEAR_BALANCE_ON_OTHER_ACCOUNT',
                       'F2c close with 0.01 of the year still on A: refused, A named (no close of B alone)');
SELECT pg_temp.ok(pg_temp.ev() = '', 'F2d no event recorded', pg_temp.ev());
-- The owner moves A to B by an ordinary journal (period open): A 0.00, B -0.01 + 0.01 = 0.00, a genuine zero year.
SELECT pg_temp.periods('open');
SELECT pg_temp.je('5992', '5990', 0.01);
SELECT pg_temp.periods('closed');
SELECT pg_temp.run('SELECT pg_temp.close_year()', 'F2e close once A is cleared: accepted');
SELECT pg_temp.ok(pg_temp.ev() = 'close:0.00:5992' AND pg_temp.bal('5992') = 0 AND pg_temp.bal('5990') = 0,
                  'F2f one close on B, amount 0.00 because both accounts really are zero (A moved, not ignored)', pg_temp.ev());
-- A stays under the closed-year guard after the change (the active mapping names only B now).
SELECT pg_temp.periods('open');
SELECT pg_temp.refused($q$SELECT pg_temp.je('5990', '5991', 0.05)$q$, 'ROUNDING_YEAR_CLOSED',
                       'F2g a line on the old rounding account A in the closed year is refused');
SELECT pg_temp.refused($q$SELECT pg_temp.je('5992', '5991', 0.05)$q$, 'ROUNDING_YEAR_CLOSED',
                       'F2h a line on B in the closed year is refused');
SELECT pg_temp.ok(pg_temp.recon_round() = 0, 'F2i identity zero after the close (close entries excluded)', pg_temp.recon_round()::text);

SET CONSTRAINTS ALL IMMEDIATE;
DO $end$
DECLARE v text;
BEGIN
  SELECT string_agg(label || COALESCE(' [' || detail || ']', ''), E'\n' ORDER BY n) INTO v FROM t214r_results WHERE NOT ok;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION E'GL214_ROUNDING_CLOSE_FAIL (% of % checks):\n%', (SELECT count(*) FROM t214r_results WHERE NOT ok),
      (SELECT count(*) FROM t214r_results), v;
  END IF;
  RAISE NOTICE 'GL214_ROUNDING_CLOSE: ALL PASS (% checks)', (SELECT count(*) FROM t214r_results);
END
$end$;
ROLLBACK;
