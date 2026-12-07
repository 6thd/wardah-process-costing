-- Acceptance for Migration 214, review 2026-12-07 P2: every 214 poster refuses a line on an account that is inactive or
-- does not allow posting (INVENTORY_GL_ACCOUNT_NOT_POSTABLE), even while the event mapping that names the account stays
-- ACTIVE (the mapping check alone passes), in the inventory, WIP and rounding paths of the manual issue and the return,
-- in the warehouse remap reclass (old and new account) and in the rounding-year close and reopen (rounding and retained
-- earnings accounts). Every refusal leaves no effect. An account that receives no line is not checked (a zero-value
-- remap away from an inactive account, an issue that needs no rounding line while the rounding account is inactive).
-- rpc_create_journal_entry itself is unchanged (the general gap is a separate track, runbook §8.2).
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_postable_accounts.sql
-- The checks do not stop at the first failure; the run ends with GL214_POSTABLE: ALL PASS, or raises
-- GL214_POSTABLE_FAIL listing every failed check (CI shows the RED half on the 214 body of 0519c0b7, check by check).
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

CREATE TEMP TABLE t214p_results (n serial, label text, ok boolean, detail text);
CREATE FUNCTION pg_temp.ok(p boolean, p_label text, p_detail text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO t214p_results(label, ok, detail) VALUES (p_label, p IS TRUE, p_detail);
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
    RAISE EXCEPTION 'T214P_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  END;
  IF v_msg = 'T214P_ACCEPTED' THEN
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
-- Mode p2 by fixture at L (what the cutover writes): bins P1 10.0000 + P2 1.0050 in WA -> 1310 opens 10.00 + 1.01 = 11.01;
-- WB (1320) empty, WIP 0.
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('52140214-0000-0000-0000-00000000c0b0', '52140214-0000-0000-0000-0000000000a1', 'GL214P-CUT', current_setting('f.l')::date,
        'adjustment', 'draft', 11.01, 11.01, 'INVENTORY_CUTOVER');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0b0', 1, '52140214-0000-0000-0000-000000001310', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c0b0', 2, '52140214-0000-0000-0000-000000003200', 0, 11.01);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '52140214-0000-0000-0000-00000000c0b0';
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310', 'inventory', 11.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320', 'inventory', 0, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001340', 'wip', 0, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
SELECT '52140214-0000-0000-0000-0000000000a1', current_setting('f.l')::date, max(entry_seq), '52140214-0000-0000-0000-00000000c0b0'
FROM public.stock_ledger_entries;
INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
VALUES ('52140214-0000-0000-0000-00000000c0b0', '52140214-0000-0000-0000-0000000000a1', 'inventory_cutover', 'fixture');

-- ============================================================================================================
-- Manual issue. P1 1 kg from 3 kg = 10.0000: svd -3.3333; inventory 10.00 -> 6.67 = -3.33, WIP 0 -> 3.33; no rounding.
-- ============================================================================================================
SELECT pg_temp.acct('1340', false, true);
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e201', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P1 manual issue: WIP account 1340 inactive, MATERIAL_ISSUE mapping active');
SELECT pg_temp.ok(pg_temp.mappings_active(), 'P1b both mappings stayed active during P1');
SELECT pg_temp.acct('1340', true, true);
SELECT pg_temp.acct('1340', true, false);
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e201', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P2 manual issue: WIP account 1340 allow_posting = false');
SELECT pg_temp.acct('1340', true, true);
SELECT pg_temp.acct('1310', false, true);
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e201', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P3 manual issue: inventory account 1310 inactive (warehouse still linked to it)');
SELECT pg_temp.acct('1310', true, false);
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e201', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P4 manual issue: inventory account 1310 allow_posting = false');
SELECT pg_temp.acct('1310', true, true);
-- The rounding account is checked only when the entry has a rounding line: inactive 5990, the issue needs none.
SELECT pg_temp.acct('5990', false, true);
SELECT pg_temp.run($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e201', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                   'P5a issue without a rounding line is accepted while the rounding account is inactive');
SELECT pg_temp.ok(pg_temp.bal('1310') = 11.01 - 3.33 AND pg_temp.bal('1340') = 3.33 AND pg_temp.bal('5990') = 0,
                  'P5b one entry: Dr 1340 3.33 / Cr 1310 3.33');
-- P1 1 kg from 2 kg = 6.6667: svd -3.3334; inventory 6.67 -> 3.33 = -3.34; WIP 3.3333 -> 6.6667 = +3.34; no rounding.
SELECT pg_temp.run($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e202', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]')$q$,
                   'P5c second issue without a rounding line, rounding account still inactive');
-- P2 1 kg = 1.0050: inventory 1.01 -> 0 = -1.01; WIP 6.6667 -> 7.6717 = 7.67 - 6.67 = +1.00; rounding +0.01 on 5990.
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e203', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P6 manual issue needing a rounding line: rounding account 5990 inactive, ROUNDING_DIFFERENCE mapping active');
SELECT pg_temp.acct('5990', true, false);
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e203', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]')$q$,
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P7 rounding account 5990 allow_posting = false');
SELECT pg_temp.acct('5990', true, true);
SELECT pg_temp.run($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e203', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]')$q$,
                   'P8a the same issue once 5990 is postable again');
SELECT pg_temp.ok(pg_temp.bal('5990') = 0.01 AND pg_temp.bal('1340') = 7.67 AND pg_temp.bal('1310') = 3.33,
                  'P8b rounding +0.01 on 5990; WIP 7.67; inventory 3.33 (P1 1 kg left)');

-- ============================================================================================================
-- Return (the 214 inbound writer): 0.5 kg of the e201 issue at its original cost 1.6667; inventory +1.67, WIP -1.67.
-- ============================================================================================================
SELECT set_config('f.c', (SELECT (result->'consumption_ids'->>0) FROM wardah_internal.material_issue_events
                          WHERE event_id = '52140214-0000-0000-0000-00000000e201'), false);
SELECT pg_temp.acct('1310', false, true);
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a01',
  format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', %L)', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.c'), '52140214-0000-0000-0000-00000000f201')),
  'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P9 return: inventory account 1310 inactive');
SELECT pg_temp.acct('1310', true, true);
SELECT pg_temp.acct('1340', false, true);
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a01',
  format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', %L)', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.c'), '52140214-0000-0000-0000-00000000f201')),
  'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P10 return: WIP account 1340 inactive');
SELECT pg_temp.acct('1340', true, true);
SELECT pg_temp.run(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a01',
  format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', %L)', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.c'), '52140214-0000-0000-0000-00000000f201')), 'P11 the same return once both accounts are postable');

-- ============================================================================================================
-- Warehouse remap reclass (WA holds P1 2 kg back to 1.6667 + ... ; the reclass amount is Σ round2(bin) of WA).
-- ============================================================================================================
SELECT pg_temp.acct('1310', false, true);
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1320'', ''r1'')', '52140214-0000-0000-0000-0000000000f1'),
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P12 remap WA 1310 -> 1320 with a nonzero reclass: OLD account 1310 inactive');
SELECT pg_temp.acct('1310', true, false);
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1320'', ''r1'')', '52140214-0000-0000-0000-0000000000f1'),
                       'INVENTORY_GL_ACCOUNT_NOT_POSTABLE', 'P13 remap: OLD account 1310 allow_posting = false');
SELECT pg_temp.acct('1310', true, true);
SELECT pg_temp.acct('1320', false, true);
SELECT pg_temp.refused(format('SELECT pg_temp.remap(%L, ''1320'', ''r1'')', '52140214-0000-0000-0000-0000000000f1'),
                       'WAREHOUSE_REMAP_ACCOUNT_INVALID', 'P14 remap: NEW account 1320 inactive (checked before any write)');
-- An empty warehouse may be remapped away from its inactive account: the reclass is zero, no line on it.
SELECT pg_temp.run(format('SELECT pg_temp.remap(%L, ''1399'', ''r2'')', '52140214-0000-0000-0000-0000000000f2'),
                   'P15 zero-value remap of the empty WB away from inactive 1320 is accepted (no line on 1320)');
SELECT pg_temp.acct('1320', true, true);

-- ============================================================================================================
-- Rounding-year close and reopen. 5990 nets 0.00 so far in the year (+0.01 of P8, -0.01 of the P11 return: 5.00 - 3.33
-- = 1.67 on inventory, 6.01 - 7.67 = -1.66 on WIP); a manual line of 0.02 (5990 / 5991, period open) gives the year a
-- balance to close. Then every period of the year closed.
-- ============================================================================================================
DO $rl$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL214P-R', current_setting('f.l')::date, 'manual', 'draft', 0.02, 0.02);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
    ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, 1, '52140214-0000-0000-0000-000000005990', 0.02, 0),
    ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, 2, '52140214-0000-0000-0000-000000005991', 0, 0.02);
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
$rl$;
SELECT pg_temp.ok(pg_temp.bal('5990') = 0.02, 'P15b the rounding account holds 0.02 in the year');
UPDATE public.accounting_periods SET status = 'closed'
WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND fiscal_year = current_setting('f.y')::int;
-- As after ق9 (the owner stands in for the ق9 migration inside this test transaction only; acceptance Y14).
CREATE OR REPLACE FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $fn$ SELECT true $fn$;
SELECT pg_temp.acct('5990', false, true);
SELECT pg_temp.refused('SELECT pg_temp.close_year()', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE',
                       'P16 rounding-year close: rounding account 5990 inactive, ROUNDING_DIFFERENCE mapping active');
SELECT pg_temp.acct('5990', true, false);
SELECT pg_temp.refused('SELECT pg_temp.close_year()', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE',
                       'P17 rounding-year close: rounding account 5990 allow_posting = false');
SELECT pg_temp.acct('5990', true, true);
SELECT pg_temp.acct('3200', false, true);
SELECT pg_temp.refused('SELECT pg_temp.close_year()', 'ROUNDING_YEAR_RE_ACCOUNT_INVALID',
                       'P18 rounding-year close: retained earnings 3200 inactive (checked before the event)');
SELECT pg_temp.acct('3200', true, true);
SELECT pg_temp.run('SELECT pg_temp.close_year()', 'P19a close once both accounts are postable');
SELECT pg_temp.ok(pg_temp.bal('5990') = 0, 'P19b the close entry cleared 5990');
-- The reopen posts on the accounts stored on the close event: either may have been deactivated since.
SELECT pg_temp.acct('3200', false, true);
SELECT pg_temp.refused('SELECT pg_temp.reopen_year()', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE',
                       'P20 rounding-year reopen: stored retained earnings account 3200 inactive');
SELECT pg_temp.acct('3200', true, true);
SELECT pg_temp.acct('5990', true, false);
SELECT pg_temp.refused('SELECT pg_temp.reopen_year()', 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE',
                       'P21 rounding-year reopen: stored rounding account 5990 allow_posting = false');
SELECT pg_temp.acct('5990', true, true);
SELECT pg_temp.run('SELECT pg_temp.reopen_year()', 'P22 reopen once both accounts are postable');
SELECT pg_temp.ok(pg_temp.bal('5990') = 0.02, 'P22b the reopen restored 0.02 on 5990');

-- Nothing pending or marked; the general journal RPC was not changed (its fingerprint is pinned by the postflight).
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214)
                  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_txn_markers_214)
                  AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.rpc_create_journal_entry(jsonb)'::regprocedure)
                      = 'e7b43a41768475b457580a216cd18ea7',
                  'P23 nothing pending or marked; rpc_create_journal_entry unchanged');

SET CONSTRAINTS ALL IMMEDIATE;
DO $end$
DECLARE v text;
BEGIN
  SELECT string_agg(label || COALESCE(' [' || detail || ']', ''), E'\n' ORDER BY n) INTO v FROM t214p_results WHERE NOT ok;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION E'GL214_POSTABLE_FAIL (% of % checks):\n%', (SELECT count(*) FROM t214p_results WHERE NOT ok),
      (SELECT count(*) FROM t214p_results), v;
  END IF;
  RAISE NOTICE 'GL214_POSTABLE: ALL PASS (% checks)', (SELECT count(*) FROM t214p_results);
END
$end$;
ROLLBACK;
