-- Acceptance for Migration 214 (design docs/db/ISSUE_GL_POSTING_214_DESIGN.md §9; runbook §6). One transaction,
-- rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_material_issue_gl_posting.sql
-- On a database without 214 it stops at once with GL214_NOT_APPLIED (the RED half).
--
-- Every expected number is computed by hand from the P2 rule (paper §3; comments give the arithmetic). Every refusal
-- is checked "without effect": an organization state fingerprint (SLE, bins, WIP logs, 207 movements, journal entries
-- and lines, rounding sources, registries, warehouse accounts) is equal before and after the refused call.
-- The cutover RPC is not part of this increment: mode p2 is entered by a test fixture (owner inserts the cutover row,
-- the openings and a matching opening entry), which is what the cutover will write.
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

CREATE FUNCTION pg_temp.ok(p boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p IS NOT TRUE THEN
    RAISE EXCEPTION 'GL214_FAIL: %', p_label;
  END IF;
  RAISE NOTICE 'PASS %', p_label;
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
    (SELECT string_agg(concat_ws(',', id, inventory_account_id), ';' ORDER BY id)
       FROM public.warehouses WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', warehouse_id, stock_account), ';' ORDER BY warehouse_id)
       FROM public.warehouse_gl_mapping WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', event_code, debit_account_code, is_active), ';' ORDER BY event_code)
       FROM public.gl_event_mappings WHERE org_id = '52140214-0000-0000-0000-0000000000a1')))
$fn$;

-- Expects p_sql to fail with a message starting with p_code (or SQLSTATE p_code), and nothing to change.
CREATE FUNCTION pg_temp.refused(p_sql text, p_code text, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE
  v_before text := pg_temp.state();
  v_msg text;
  v_state text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  END;
  IF v_msg IS NULL THEN
    RAISE EXCEPTION 'GL214_FAIL: % (accepted, expected %)', p_label, p_code;
  END IF;
  IF NOT (v_msg LIKE p_code || '%' OR v_state = p_code) THEN
    RAISE EXCEPTION 'GL214_FAIL: % (got % %, expected %)', p_label, v_state, v_msg, p_code;
  END IF;
  IF pg_temp.state() IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'GL214_FAIL: % (refused with an effect)', p_label;
  END IF;
  RAISE NOTICE 'PASS % (% without effect)', p_label, p_code;
END
$fn$;

CREATE FUNCTION pg_temp.bal(p_code text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  JOIN public.gl_accounts a ON a.id = l.account_id
  WHERE g.org_id = '52140214-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND a.code = p_code
$fn$;
CREATE FUNCTION pg_temp.entries() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.gl_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1'
    AND journal_origin IS DISTINCT FROM 'manual'  -- G0/G7 manual entries are not counted
$fn$;
CREATE FUNCTION pg_temp.bin(p_product text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT stock_value FROM public.bins WHERE product_id = p_product::uuid AND warehouse_id = '52140214-0000-0000-0000-0000000000f1'
$fn$;
CREATE FUNCTION pg_temp.wip() RETURNS numeric LANGUAGE sql AS $fn$
  SELECT cost_material FROM public.stage_wip_log WHERE id = '52140214-0000-0000-0000-0000000006a1'
$fn$;
CREATE FUNCTION pg_temp.recon() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a08', format(
    'public.rpc_subledger_gl_reconciliation(%L::date, %L::uuid)', current_setting('f.l'), '52140214-0000-0000-0000-0000000000a1'))
$fn$;

-- ===========================================================================================================
-- A. Mode none (before the cutover): t2/t3 apply, nothing is posted, no new period check (design §9 row 4).
-- ===========================================================================================================
-- P1 bin 3 kg = 10.0000; issue 1 kg: svd = -round(10.0000 / 3, 4) = -3.3333; bin 6.6667; WIP and movement 3.3333.
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e001', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SELECT pg_temp.ok((SELECT stock_value_difference = -3.3333 AND stock_value = 6.6667 AND gl_amount IS NULL AND gl_account_id IS NULL
                   FROM public.stock_ledger_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND actual_qty < 0),
                  'A1 t2: svd = -round(qty x value / qty, 4), bin = prev + svd, no gl fields before the cutover');
SELECT pg_temp.ok(pg_temp.wip() = 3.3333 AND (SELECT value FROM wardah_internal.mfg_issue_movements_207
                                               WHERE org_id = '52140214-0000-0000-0000-0000000000a1') = 3.3333,
                  'A2 t3: cost_material and the movement value are -svd as stored (4dp)');
SELECT pg_temp.ok(pg_temp.entries() = 0, 'A3 no journal entry before the cutover');
-- Mode none: a closed period does not refuse an issue (behaviour unchanged before the cutover).
UPDATE public.accounting_periods SET status = 'closed'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SAVEPOINT a4;
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e0a4', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.001}]');
SELECT pg_temp.ok(pg_temp.entries() = 0, 'A4 mode none: an issue in a closed period is accepted without an entry, as before 214');
ROLLBACK TO SAVEPOINT a4;
UPDATE public.accounting_periods SET status = 'open'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;

-- R1 (§4.6 (5), s3/s4): pre-cutover remap of the empty warehouse WB (1320 -> 1399): explicit grant only, reason
-- required; event with both accounts and audit; no SLE row and no entry. Then the ordering checks.
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a06',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''move'', ''r1-admin'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-000000001399',
         (current_setting('f.l')::date + 5)::text)), 'PERMISSION_DENIED', 'R1a remap: the org admin without the explicit key');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, E''  '', ''r1-noreason'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-000000001399',
         (current_setting('f.l')::date + 5)::text)), 'WAREHOUSE_REMAP_REASON_REQUIRED', 'R1b remap: white space is no reason');
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''new raw store account'', ''r1-ok'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-000000001399',
         (current_setting('f.l')::date + 5)::text));
SELECT pg_temp.ok((SELECT count(*) = 1 AND bool_and(old_account_id = '52140214-0000-0000-0000-000000001320'
                          AND new_account_id = '52140214-0000-0000-0000-000000001399' AND NOT posted AND reclass_entry_id IS NULL)
                   FROM wardah_internal.warehouse_account_events_214)
                  AND (SELECT inventory_account_id FROM public.warehouses WHERE id = '52140214-0000-0000-0000-0000000000f2') = '52140214-0000-0000-0000-000000001399'
                  AND (SELECT stock_account FROM public.warehouse_gl_mapping WHERE warehouse_id = '52140214-0000-0000-0000-0000000000f2') = '52140214-0000-0000-0000-000000001399'
                  AND pg_temp.entries() = 0
                  AND NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE voucher_type = 'Warehouse Account Remap')
                  AND EXISTS (SELECT 1 FROM public.audit_logs WHERE action = 'inventory.warehouse_account.remap'),
                  'R1c pre-cutover remap: event with both accounts, both sources written, audit; no SLE row, no entry');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''back'', ''r1-early'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-000000001320',
         (current_setting('f.l')::date + 3)::text)), 'INVENTORY_REMAP_BEFORE_LAST_REMAP', 'R1d remap dated before the last remap');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''early'', ''r1-move'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-000000001320',
         (current_setting('f.l')::date - 1)::text)), 'INVENTORY_REMAP_BEFORE_LAST_MOVEMENT', 'R1e remap dated before the last movement of the warehouse');

-- W1 side paths: a direct change of either source (even by the owner, without the RPC) and the legacy function.
SELECT pg_temp.refused($q$UPDATE public.warehouses SET inventory_account_id = '52140214-0000-0000-0000-000000001320'
                          WHERE id = '52140214-0000-0000-0000-0000000000f1'$q$,
                       'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214', 'W1a owner UPDATE of warehouses.inventory_account_id');
SELECT pg_temp.refused($q$INSERT INTO public.warehouse_gl_mapping (warehouse_id, org_id, stock_account)
                          VALUES ('52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-0000000000a1',
                                  '52140214-0000-0000-0000-000000001320')$q$,
                       'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214', 'W1b mapping row with another stock account');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a02',
  format('to_jsonb(public.update_warehouse_gl_mapping(%L, %L, %L))', '52140214-0000-0000-0000-0000000000f1',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320')),
  'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214', 'W1c update_warehouse_gl_mapping raises (not swallowed) on an account change');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a02',
  format('(SELECT to_jsonb(public.update_warehouse_gl_mapping(%L, %L, %L)) FROM (SELECT set_config(''wardah.warehouse_remap_214'', pg_current_xact_id()::text, true)) x)',
         '52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320')),
  'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214', 'W1d a client-set custom setting does not open the remap path through a definer function');
SELECT pg_temp.ok(NOT has_table_privilege('authenticated', 'wardah_internal.inventory_gl_txn_markers_214', 'INSERT')
                  AND NOT has_table_privilege('service_role', 'wardah_internal.inventory_gl_txn_markers_214', 'INSERT')
                  AND NOT has_table_privilege('authenticated', 'wardah_internal.inventory_gl_system_entries_214', 'INSERT')
                  AND NOT has_table_privilege('service_role', 'wardah_internal.inventory_gl_system_entries_214', 'INSERT'),
                  'W1e no client role can write the transaction markers or the system-entry registry');
SELECT pg_temp.refused($q$SELECT public.rpc_complete_manufacturing_order('{}'::jsonb)$q$, '0A000',
                       'L1 legacy completion retired, even for the owner');

-- Before the cutover (mode none) the organization admin keeps a posted manual entry and a draft on the inventory
-- control account 1310 (allowed: no control-account guard before p2). Used by G4/G5 after the cutover.
CREATE FUNCTION pg_temp.manual_je(p_user uuid, p_ref_type text, p_ref_no text, p_idem text, p_acc uuid, p_amount numeric)
RETURNS uuid LANGUAGE plpgsql AS $fn$
BEGIN
  RETURN (pg_temp.fx(p_user, format('public.rpc_create_manual_journal_entry(%L::jsonb)', jsonb_build_object(
    'org_id', '52140214-0000-0000-0000-0000000000a1', 'entry_date', current_setting('f.l'), 'description', 'manual',
    'reference_type', p_ref_type, 'reference_number', p_ref_no, 'idempotency_key', p_idem,
    'lines', jsonb_build_array(
      jsonb_build_object('account_id', p_acc, 'debit', p_amount, 'credit', 0),
      jsonb_build_object('account_id', '52140214-0000-0000-0000-000000005991', 'debit', 0, 'credit', p_amount)))::text))->>'entry_id')::uuid;
END
$fn$;
SELECT set_config('f.pre_posted', pg_temp.manual_je('52140214-0000-0000-0000-000000000a06', NULL, NULL, 'g214-pre-1',
                  '52140214-0000-0000-0000-000000001310', 0.50)::text, false);
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', format('public.rpc_post_manual_journal_entry(%L)', current_setting('f.pre_posted')));
SELECT set_config('f.pre_draft', pg_temp.manual_je('52140214-0000-0000-0000-000000000a06', NULL, NULL, 'g214-pre-2',
                  '52140214-0000-0000-0000-000000001310', 0.25)::text, false);
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SELECT pg_temp.ok((SELECT status FROM public.gl_entries WHERE id = current_setting('f.pre_posted')::uuid) = 'posted'
                  AND (SELECT status FROM public.gl_entries WHERE id = current_setting('f.pre_draft')::uuid) = 'draft',
                  'G0 before the cutover a manual entry on 1310 is still allowed (mode none)');

-- ===========================================================================================================
-- B. Mode p2 by fixture (what the cutover writes): cutover row at today, openings, opening entry.
--    (The G0 manual entry already put 0.50 on 1310, so the opening entry brings it to 7.68 with 7.18.)
--    Inventory 1310 = round2(P1 6.6667) + round2(P2 1.0050) = 6.67 + 1.01 = 7.68; WIP 1340 = round2(3.3333) = 3.33;
--    1320 and 1399 (warehouse-linked, events) open at zero.
-- ===========================================================================================================
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('52140214-0000-0000-0000-00000000c000', '52140214-0000-0000-0000-0000000000a1', 'GL214-CUT', current_setting('f.l')::date,
        'adjustment', 'draft', 10.51, 10.51, 'INVENTORY_CUTOVER');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c000', 1, '52140214-0000-0000-0000-000000001310', 7.18, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c000', 2, '52140214-0000-0000-0000-000000001340', 3.33, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c000', 3, '52140214-0000-0000-0000-000000003200', 0, 10.51);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '52140214-0000-0000-0000-00000000c000';
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310', 'inventory', 7.68, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320', 'inventory', 0, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001399', 'inventory', 0, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001340', 'wip', 3.33, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq, entry_id)
SELECT '52140214-0000-0000-0000-0000000000a1', current_setting('f.l')::date, max(entry_seq), '52140214-0000-0000-0000-00000000c000'
FROM public.stock_ledger_entries;
-- The cutover RPC registers its opening entry as a system entry (control accounts guard, §10b); the fixture does the same.
INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
VALUES ('52140214-0000-0000-0000-00000000c000', '52140214-0000-0000-0000-0000000000a1', 'inventory_cutover', 'fixture');
SELECT pg_temp.ok((pg_temp.recon()->>'all_balanced')::boolean AND pg_temp.recon()->>'method' = 'p2',
                  'B0 reconciliation at the cutover: method p2, every difference exactly zero');

-- K3-1: P1 1 kg from 2 kg = 6.6667: svd = -round(3.33335, 4) = -3.3334; bin 3.3333; inventory 3.33 - 6.67 = -3.34;
-- WIP 3.3333 -> 6.6667: 6.67 - 3.33 = 3.34; rounding 0. One posted entry: Dr 1340 3.34 / Cr 1310 3.34.
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e002', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SELECT pg_temp.ok(pg_temp.entries() = 2 AND pg_temp.bal('1310') = 7.68 - 3.34 AND pg_temp.bal('1340') = 3.33 + 3.34
                  AND pg_temp.bal('5990') = 0 AND pg_temp.bin('52140214-0000-0000-0000-0000000002f1') = 3.3333,
                  'B1 K3: one posted entry per issue, inventory -3.34, WIP +3.34');
SELECT pg_temp.ok((SELECT gl_amount = -3.34 AND gl_account_id = '52140214-0000-0000-0000-000000001310'
                   FROM public.stock_ledger_entries WHERE voucher_type = 'Material Consumption'
                     AND org_id = '52140214-0000-0000-0000-0000000000a1' ORDER BY entry_seq DESC LIMIT 1),
                  'B2 t6: gl_amount = round2(after) - round2(before) and the warehouse account kept on the row');
SELECT pg_temp.ok((SELECT g.entry_date = current_setting('f.l')::date AND g.status = 'posted' AND g.idempotency_key = 'mfg-issue-214:manual-event:52140214-0000-0000-0000-00000000e002'
                   FROM public.gl_entries g WHERE g.reference_type = 'MATERIAL_ISSUE'),
                  'B3 k2: entry_date = the local posting date; key from the event');
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e002', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SELECT pg_temp.ok(pg_temp.entries() = 2, 'B4 the replayed event writes no second entry');
SELECT pg_temp.ok((pg_temp.recon()->>'all_balanced')::boolean, 'B5 reconciliation zero after the issue');
SELECT pg_temp.refused($q$UPDATE public.stock_ledger_entries SET gl_amount = 0 WHERE voucher_type = 'Material Consumption'
                          AND gl_amount IS NOT NULL$q$, 'SLE_GL_FIELDS_IMMUTABLE', 'B6 gl_amount immutable, even for the owner');

-- t6-a: P2 1 kg = 1.0050 (full quantity, full value): inventory 0 - 1.01 = -1.01; WIP 6.6667 -> 7.6717: 7.67 - 6.67 = 1.00;
-- the gap 0.01 needs the ROUNDING_DIFFERENCE account: refused without it, without any effect.
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e003', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]')$q$,
                       'ROUNDING_DIFFERENCE_MAPPING_MISSING', 'B7 non-zero rounding without the rounding account');
-- The setting RPC (201 guard): one P&L account on both sides, only for this event.
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a02',
  format('public.rpc_set_gl_event_mapping(%L, ''ROUNDING_DIFFERENCE'', ''1399'', ''1399'')', '52140214-0000-0000-0000-0000000000a1')),
  'GL_EVENT_MAPPING_ROUNDING_ACCOUNT_INVALID', 'B8a rounding account must be a P&L account');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a02',
  format('public.rpc_set_gl_event_mapping(%L, ''ROUNDING_DIFFERENCE'', ''5990'', ''5991'')', '52140214-0000-0000-0000-0000000000a1')),
  'GL_EVENT_MAPPING_ROUNDING_ACCOUNT_INVALID', 'B8b rounding mapping with two accounts');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a02',
  format('public.rpc_set_gl_event_mapping(%L, ''OH_APPLIED'', ''5991'', ''5991'')', '52140214-0000-0000-0000-0000000000a1')),
  'GL_EVENT_MAPPING_SAME_ACCOUNT', 'B8c any other event still refuses debit = credit');
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a02',
  format('public.rpc_set_gl_event_mapping(%L, ''ROUNDING_DIFFERENCE'', ''5990'', ''5990'')', '52140214-0000-0000-0000-0000000000a1'));
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e003', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1}]');
SELECT pg_temp.ok(pg_temp.bal('1310') = 4.34 - 1.01 AND pg_temp.bal('1340') = 6.67 + 1.00 AND pg_temp.bal('5990') = 0.01
                  AND pg_temp.wip() = 7.6717
                  AND (SELECT amount = 0.01 AND cardinality(sle_ids) = 1 AND cardinality(wip_ids) = 1
                       FROM wardah_internal.inventory_gl_rounding_sources_214),
                  'B9 P2: inventory -1.01, WIP +1.00, rounding +0.01 with its sources recorded');
SELECT pg_temp.ok((pg_temp.recon()->>'all_balanced')::boolean, 'B10 reconciliation zero (inventory, WIP, rounding identity)');

-- Returns of the e002 issue (1 kg, 3.3334), cumulative per original issue: 0.3 -> round(1.00002, 4) = 1.0000;
-- 0.3 -> round(2.00004, 4) - 1.0000 = 1.0000; 0.4 completes -> 3.3334 - 2.0000 = 1.3334; a fourth is refused.
SELECT set_config('f.c2', (SELECT (result->'consumption_ids'->>0) FROM wardah_internal.material_issue_events
                           WHERE event_id = '52140214-0000-0000-0000-00000000e002'), false);
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_return_material_issue_207(%L, %L, 0.3, ''back'', %L)',
  '52140214-0000-0000-0000-0000000000a1', current_setting('f.c2'), '52140214-0000-0000-0000-00000000f001'));
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_return_material_issue_207(%L, %L, 0.3, ''back'', %L)',
  '52140214-0000-0000-0000-0000000000a1', current_setting('f.c2'), '52140214-0000-0000-0000-00000000f002'));
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_return_material_issue_207(%L, %L, 0.4, ''back'', %L)',
  '52140214-0000-0000-0000-0000000000a1', current_setting('f.c2'), '52140214-0000-0000-0000-00000000f003'));
SELECT pg_temp.ok((SELECT array_agg(value ORDER BY seq) = ARRAY[1.0000, 1.0000, 1.3334]::numeric[]
                   FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id = current_setting('f.c2')::uuid
                     AND kind = 'return'),
                  'B11 t3: cumulative returns 1.0000, 1.0000, 1.3334 (the completing return takes the remainder)');
SELECT pg_temp.ok((SELECT array_agg(stock_value_difference ORDER BY entry_seq) = ARRAY[1.0000, 1.0000, 1.3334]::numeric[]
                   FROM public.stock_ledger_entries WHERE voucher_type = 'Material Return' AND org_id = '52140214-0000-0000-0000-0000000000a1'),
                  'B12 t4: the stock row takes the value as given, not value / quantity');
-- Third return: bin 5.3333 -> 6.6667: 6.67 - 5.33 = 1.34; WIP 5.6717 -> 4.3383: 4.34 - 5.67 = -1.33; rounding -0.01.
SELECT pg_temp.ok(pg_temp.entries() = 6 AND pg_temp.bal('5990') = 0 AND pg_temp.bal('1310') = 3.33 + 1.00 + 1.00 + 1.34
                  AND pg_temp.bal('1340') = 7.67 - 1.00 - 1.00 - 1.33,
                  'B13 one entry per return; the third return posts rounding -0.01');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a01',
  format('public.rpc_return_material_issue_207(%L, %L, 0.0001, ''back'', %L)', '52140214-0000-0000-0000-0000000000a1',
         current_setting('f.c2'), '52140214-0000-0000-0000-00000000f004')),
  'MFG_ISSUE_RETURN_EXCEEDS_ISSUE', 'B14 a fourth return beyond the issue');
SELECT pg_temp.ok((pg_temp.recon()->>'all_balanced')::boolean, 'B15 reconciliation zero after the returns');

-- F1: P1 bin 2 kg = 6.6667; issue 0.0003 kg: svd = -round(0.0003 x 3.33335, 4) = -0.0010; bin 6.6657 (6.67 unchanged);
-- WIP 4.3383 -> 4.3393 (4.34 unchanged): every line zero -> no entry, gl_amount 0; the period is checked anyway.
UPDATE public.accounting_periods SET status = 'closed'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e004', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.0003}]')$q$,
                       'PERIOD_CLOSED', 'F1a all-zero issue in a closed period');
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e005', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.5}]')$q$,
                       'PERIOD_CLOSED', 'F2a non-zero issue in a closed period (refused before any write)');
UPDATE public.accounting_periods SET status = 'open'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SAVEPOINT f1;
DELETE FROM public.accounting_periods
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e004', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.0003}]')$q$,
                       'ACCOUNTING_PERIOD_UNDEFINED', 'F1b all-zero issue with no period (no fail-open)');
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e005', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.5}]')$q$,
                       'ACCOUNTING_PERIOD_UNDEFINED', 'F2b non-zero issue with no period');
ROLLBACK TO SAVEPOINT f1;
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e004', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.0003}]');
SELECT pg_temp.ok(pg_temp.entries() = 6
                  AND (SELECT gl_amount = 0 AND gl_account_id IS NOT NULL AND stock_value_difference = -0.0010
                       FROM public.stock_ledger_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1' ORDER BY entry_seq DESC LIMIT 1)
                  AND (SELECT result ? 'gl' FROM wardah_internal.material_issue_events WHERE event_id = '52140214-0000-0000-0000-00000000e004'),
                  'F1c all-zero issue in an open period: accepted, no entry, gl_amount 0 with the account kept');
-- A4c (review item 7): the all-zero movement of F1c is neither posted nor missing. The commit-time check passes
-- (its pending rows were consumed by the poster), no pending row is left, and the reconciliation stays exactly zero;
-- it is classified by its own row (gl_amount = 0 with the account), not as a movement without an entry.
SET CONSTRAINTS wardah_internal.inventory_gl_pending_check_214 IMMEDIATE;
SET CONSTRAINTS wardah_internal.inventory_gl_pending_check_214 DEFERRED;
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214)
                  AND (pg_temp.recon()->>'all_balanced')::boolean
                  AND (SELECT count(*) FROM public.stock_ledger_entries s
                       WHERE s.org_id = '52140214-0000-0000-0000-0000000000a1'
                         AND s.entry_seq > (SELECT cutover_seq FROM wardah_internal.inventory_gl_cutover_214)
                         AND (s.gl_amount IS NULL OR s.gl_account_id IS NULL)) = 0,
                  'A4c all-zero movement: not treated as missing (commit check passes, nothing pending, recon zero, every row classified)');

-- Mapping and gate refusals.
UPDATE public.gl_event_mappings SET is_active = false
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND event_code = 'MATERIAL_ISSUE';
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e006', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.5}]')$q$,
                       'MATERIAL_ISSUE_MAPPING_MISSING', 'K3b issue without the MATERIAL_ISSUE mapping');
UPDATE public.gl_event_mappings SET is_active = true
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND event_code = 'MATERIAL_ISSUE';
SELECT set_config('request.jwt.claim.sub', '52140214-0000-0000-0000-000000000a01', false);
SELECT pg_temp.refused($q$SELECT public.wardah_apply_stock_incoming_value_214('52140214-0000-0000-0000-0000000000a1',
  '52140214-0000-0000-0000-0000000002f1', '52140214-0000-0000-0000-0000000000f1', 0.1, 1.0,
  'Material Return', gen_random_uuid(), 'X', NULL::date, gen_random_uuid())
  FROM (SELECT set_config('wardah.inventory_gl_gate_214', 'forged', true)) AS no_effect$q$, 'INVENTORY_GL_GATE_NOT_HELD', 'A4b a helper call without the gate after the cutover (a custom setting forges nothing)');
-- INVENTORY_DATE_BEFORE_REMAP: WB's account changed (pre-cutover event) dated today + 5; a movement into WB today.
SELECT pg_temp.refused($q$SELECT wardah_internal.inventory_gl_gate_take_214('52140214-0000-0000-0000-0000000000a1'),
  public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f1',
  '52140214-0000-0000-0000-0000000000f2', 1, 1, 'Material Receipt', gen_random_uuid(), 'X', NULL::date, NULL::uuid)$q$,
  'INVENTORY_DATE_BEFORE_REMAP', 'T27 movement dated before the last remap of its warehouse');
-- The check is deferred to COMMIT; inside this single test transaction it is forced IMMEDIATE for the one call.
CREATE FUNCTION pg_temp.k3c() RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM wardah_internal.inventory_gl_gate_take_214('52140214-0000-0000-0000-0000000000a1');
  PERFORM public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000002f1',
    '52140214-0000-0000-0000-0000000000f1', 1, 1, 'Material Receipt', gen_random_uuid(), 'X', NULL::date, NULL::uuid);
  SET CONSTRAINTS wardah_internal.inventory_gl_pending_check_214 IMMEDIATE;
END
$fn$;
SELECT pg_temp.refused($q$SELECT pg_temp.k3c()$q$,
  'INVENTORY_GL_POSTING_MISSING', 'K3c a stock row of a gated writer that never posts cannot commit');
SET CONSTRAINTS wardah_internal.inventory_gl_pending_check_214 DEFERRED;

-- G (review item 1): after the cutover no entry may carry a line on an inventory/WIP control account unless an
-- internal poster registered it in the same transaction. All attempts below are by the organization admin (a6),
-- whose admin bypass passes every journal permission: the guard reads no permission. The check is deferred to
-- COMMIT; here it is forced IMMEDIATE for the one call.
CREATE FUNCTION pg_temp.imm(p_user uuid, p_call text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM pg_temp.fx(p_user, p_call);
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 IMMEDIATE;
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 DEFERRED;
END
$fn$;
CREATE FUNCTION pg_temp.imm_je(p_ref_type text, p_ref_no text, p_idem text, p_acc uuid) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM pg_temp.manual_je('52140214-0000-0000-0000-000000000a06', p_ref_type, p_ref_no, p_idem, p_acc, 1.00);
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 IMMEDIATE;
  SET CONSTRAINTS zz_inventory_gl_control_account_guard_214 DEFERRED;
END
$fn$;
SELECT pg_temp.refused($q$SELECT pg_temp.imm_je(NULL, NULL, 'g214-1', '52140214-0000-0000-0000-000000001310')$q$,
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G1 manual draft on the inventory control account (org admin)');
SELECT pg_temp.refused($q$SELECT pg_temp.imm_je(NULL, NULL, 'g214-1w', '52140214-0000-0000-0000-000000001340')$q$,
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G1w manual draft on the WIP control account (org admin)');
SELECT pg_temp.refused($q$SELECT pg_temp.imm_je(NULL, NULL, 'g214-1x', '52140214-0000-0000-0000-000000001399')$q$,
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G1x manual draft on an account linked only through a remap event');
-- Forged reference: the system entry's reference type and number, an issue-like key, a system-like description.
SELECT pg_temp.refused(format($q$SELECT pg_temp.imm_je('MATERIAL_ISSUE', %L, %L, '52140214-0000-0000-0000-000000001340')$q$,
                              (SELECT g.reference_number FROM wardah_internal.inventory_gl_system_entries_214 r
                               JOIN public.gl_entries g ON g.id = r.entry_id WHERE r.source = 'material_issue' LIMIT 1),
                              'mfg-issue-214:manual-event:' || gen_random_uuid()::text),
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G2 forged reference of a system issue entry');
SELECT pg_temp.refused(format($q$SELECT pg_temp.imm(%L, %L)$q$, '52140214-0000-0000-0000-000000000a06',
                              format('to_jsonb(public.rpc_post_manual_event_journal(''MATERIAL_ISSUE'', 1.00, ''forged'', ''MATERIAL_ISSUE'', gen_random_uuid(), %L, ''g214-ev'', %L::date))',
                                     '52140214-0000-0000-0000-0000000000a1', current_setting('f.l'))),
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G3 the event journal path with the MATERIAL_ISSUE mapping (org admin)');
SELECT pg_temp.refused(format($q$SELECT pg_temp.imm(%L, %L)$q$, '52140214-0000-0000-0000-000000000a06',
                              format('to_jsonb(public.rpc_post_manual_journal_entry(%L))', current_setting('f.pre_draft'))),
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G4 posting a draft made before the cutover');
SELECT pg_temp.refused(format($q$SELECT pg_temp.imm(%L, %L)$q$, '52140214-0000-0000-0000-000000000a06',
                              format('to_jsonb(public.rpc_reverse_manual_journal_entry(%L, ''undo'', %L::date))',
                                     current_setting('f.pre_posted'), current_setting('f.l'))),
                       'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY', 'G5 reversing a manual entry on 1310 posted before the cutover');
SELECT pg_temp.refused(format($q$SELECT pg_temp.imm(%L, %L)$q$, '52140214-0000-0000-0000-000000000a06',
                              format('to_jsonb(public.rpc_reverse_manual_journal_entry(%L, ''undo'', %L::date))',
                                     (SELECT entry_id FROM wardah_internal.inventory_gl_system_entries_214 WHERE source = 'material_issue' LIMIT 1),
                                     current_setting('f.l'))),
                       'JOURNAL_SYSTEM_ENTRY_REQUIRES_SOURCE_DOCUMENT_REVERSAL', 'G5s reversing a system issue entry (178 refuses first; the control guard would too)');
SELECT pg_temp.imm('52140214-0000-0000-0000-000000000a06',
                   format('to_jsonb(public.rpc_delete_manual_journal_entry(%L))', current_setting('f.pre_draft')));
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.gl_entries WHERE id = current_setting('f.pre_draft')::uuid AND status = 'posted'),
                  'G6 the earlier draft can still be deleted or cancelled (it never posts)');
SELECT pg_temp.imm_je(NULL, NULL, 'g214-7', '52140214-0000-0000-0000-000000005990');
SELECT pg_temp.ok(true, 'G7 a manual draft on accounts that are not control accounts is unaffected');
-- V (review item 5): FIFO and LIFO keep their queue cost (not the weighted average); only the stored value is rounded
-- once to 4dp. Receipts 2 kg x 1.00 then 3 kg for 4.0000 (rate 1.333333). Weighted average of 3 kg would be 3.6000.
-- Inside a savepoint (the stock rows of this block are not posted; it is rolled back).
SAVEPOINT v214;
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT v.id::uuid, '52140214-0000-0000-0000-0000000000a1', v.code, v.code, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), v.m::public.valuation_method_enum, true
FROM (VALUES ('52140214-0000-0000-0000-0000000002f5', 'GL214-FIFO', 'FIFO'), ('52140214-0000-0000-0000-0000000002f6', 'GL214-LIFO', 'LIFO'),
             ('52140214-0000-0000-0000-0000000002f7', 'GL214-WAVG', 'Weighted Average')) v(id, code, m);
SELECT wardah_internal.inventory_gl_gate_take_214('52140214-0000-0000-0000-0000000000a1');
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', p::uuid, '52140214-0000-0000-0000-0000000000f1',
         2, 1.00, 'Manual Stock Movement', gen_random_uuid(), 'V214-R1', NULL::date, NULL::uuid),
       public.wardah_apply_stock_incoming_value_214('52140214-0000-0000-0000-0000000000a1', p::uuid, '52140214-0000-0000-0000-0000000000f1',
         3, 4.0000, 'Manual Stock Movement', gen_random_uuid(), 'V214-R2', NULL::date, NULL::uuid)
FROM unnest(ARRAY['52140214-0000-0000-0000-0000000002f5', '52140214-0000-0000-0000-0000000002f6']) p;
CREATE FUNCTION pg_temp.vout(p_product text, p_qty numeric) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT (public.wardah_apply_stock_outgoing('52140214-0000-0000-0000-0000000000a1', p_product::uuid, '52140214-0000-0000-0000-0000000000f1',
            p_qty, 'Manual Stock Movement', gen_random_uuid(), 'V214-I', NULL::date, NULL::uuid)->>'stock_value_difference')::numeric
$fn$;
CREATE FUNCTION pg_temp.vbin(p_product text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT stock_value FROM public.bins WHERE product_id = p_product::uuid AND warehouse_id = '52140214-0000-0000-0000-0000000000f1'
$fn$;
SELECT set_config('f.v', pg_temp.vout('52140214-0000-0000-0000-0000000002f5', 3)::text, false);
SELECT pg_temp.ok(current_setting('f.v')::numeric = -3.3333 AND pg_temp.vbin('52140214-0000-0000-0000-0000000002f5') = 2.6667,
                  'V1 FIFO partial: 2 x 1.00 + 1 x 1.333333 = 3.3333 (oldest first; not the average 3.6000)');
SELECT set_config('f.v', pg_temp.vout('52140214-0000-0000-0000-0000000002f5', 2)::text, false);
SELECT pg_temp.ok(current_setting('f.v')::numeric = -2.6667 AND pg_temp.vbin('52140214-0000-0000-0000-0000000002f5') = 0
                  AND (SELECT stock_queue FROM public.bins WHERE product_id = '52140214-0000-0000-0000-0000000002f5'::uuid
                       AND warehouse_id = '52140214-0000-0000-0000-0000000000f1') = '[]'::jsonb,
                  'V2 FIFO full: the remaining quantity takes the remaining value exactly; queue empty');
SELECT set_config('f.v', pg_temp.vout('52140214-0000-0000-0000-0000000002f6', 3)::text, false);
SELECT pg_temp.ok(current_setting('f.v')::numeric = -4.0000 AND pg_temp.vbin('52140214-0000-0000-0000-0000000002f6') = 2.0000,
                  'V3 LIFO partial: 3 x 1.333333 = 3.999999 -> 4.0000 (newest first; not the average 3.6000)');
SELECT set_config('f.v', pg_temp.vout('52140214-0000-0000-0000-0000000002f6', 2)::text, false);
SELECT pg_temp.ok(current_setting('f.v')::numeric = -2.0000 AND pg_temp.vbin('52140214-0000-0000-0000-0000000002f6') = 0,
                  'V4 LIFO full: the remaining quantity takes the remaining value exactly');
-- Unexplained negative value: a bin whose value no longer covers its queue cost, or a negative bin value, is refused
-- (before 214 it was capped at zero silently). The corrupt bins are prepared by the owner with the bin guards
-- disabled inside this savepoint only (test data preparation, not an operational path).
SELECT public.wardah_apply_stock_incoming('52140214-0000-0000-0000-0000000000a1', p::uuid, '52140214-0000-0000-0000-0000000000f1',
         2, 1.00, 'Manual Stock Movement', gen_random_uuid(), 'V214-R3', NULL::date, NULL::uuid)
FROM unnest(ARRAY['52140214-0000-0000-0000-0000000002f5', '52140214-0000-0000-0000-0000000002f7']) p;
DELETE FROM wardah_internal.inventory_gl_pending_214;  -- this block's unposted rows (rolled back with the savepoint)
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
ALTER TABLE public.bins DISABLE TRIGGER USER;
UPDATE public.bins SET stock_value = 0.5000 WHERE product_id = '52140214-0000-0000-0000-0000000002f5' AND warehouse_id = '52140214-0000-0000-0000-0000000000f1';
UPDATE public.bins SET stock_value = -0.0100 WHERE product_id = '52140214-0000-0000-0000-0000000002f7' AND warehouse_id = '52140214-0000-0000-0000-0000000000f1';
ALTER TABLE public.bins ENABLE TRIGGER USER;
SELECT pg_temp.refused($q$SELECT pg_temp.vout('52140214-0000-0000-0000-0000000002f5', 1)$q$, 'STOCK_VALUE_NEGATIVE_UNEXPLAINED',
                       'V5 FIFO partial issue whose queue cost (1.0000) exceeds the bin value (0.5000)');
SELECT pg_temp.refused($q$SELECT pg_temp.vout('52140214-0000-0000-0000-0000000002f7', 1)$q$, 'STOCK_VALUE_NEGATIVE_UNEXPLAINED',
                       'V6 weighted-average issue from a negative bin value');
ROLLBACK TO SAVEPOINT v214;
SELECT set_config('request.jwt.claim.sub', '', false);

-- Post-cutover remap of WA (1310 -> 1320) today: two zero-value rows per bin (P1 6.6657 -> -6.67 on 1310, +6.67 on
-- 1320; P2 0 -> 0 and 0), one reclass entry of 6.67; history keeps 1310 (as-of recon stays zero).
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''store merged'', ''r2'')',
         '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-000000001320',
         current_setting('f.l')));
SELECT pg_temp.ok((SELECT count(*) = 4 AND sum(gl_amount) = 0 AND sum(stock_value_difference) = 0
                          AND sum(gl_amount) FILTER (WHERE gl_account_id = '52140214-0000-0000-0000-000000001320') = 6.67
                   FROM public.stock_ledger_entries WHERE voucher_type = 'Warehouse Account Remap')
                  AND pg_temp.bal('1310') = 0 AND pg_temp.bal('1320') = 6.67,
                  'T26 remap after the cutover: zero-value rows, reclass entry 6.67, 1310 emptied');
SELECT pg_temp.ok(EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE voucher_type = 'Material Consumption'
                            AND gl_account_id = '52140214-0000-0000-0000-000000001310'),
                  'T26b history not re-routed: earlier rows keep 1310');
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e007', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.5}]');
SELECT pg_temp.ok((SELECT gl_account_id = '52140214-0000-0000-0000-000000001320' FROM public.stock_ledger_entries
                   WHERE org_id = '52140214-0000-0000-0000-0000000000a1' ORDER BY entry_seq DESC LIMIT 1)
                  AND (pg_temp.recon()->>'all_balanced')::boolean,
                  'T26c a later issue posts to 1320; reconciliation zero per account');

-- A manual line on a control account shows in the reconciliation (no tolerance).
SAVEPOINT m1;
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
VALUES ('52140214-0000-0000-0000-00000000c001', '52140214-0000-0000-0000-0000000000a1', 'GL214-M1', current_setting('f.l')::date, 'manual', 'draft', 0.01, 0.01);
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c001', 1, '52140214-0000-0000-0000-000000001320', 0.01, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000c001', 2, '52140214-0000-0000-0000-000000001399', 0, 0.01);
UPDATE public.gl_entries SET status = 'posted' WHERE id = '52140214-0000-0000-0000-00000000c001';
SELECT pg_temp.ok(NOT (pg_temp.recon()->>'all_balanced')::boolean
                  AND EXISTS (SELECT 1 FROM jsonb_array_elements(pg_temp.recon()->'p2'->'accounts') a
                              WHERE a->>'code' = '1320' AND (a->>'difference')::numeric = 0.01),
                  'T7 a manual 0.01 on 1320 shows as a 0.01 difference (no tolerance)');
ROLLBACK TO SAVEPOINT m1;

-- ===========================================================================================================
-- Y. Rounding account year close (§4.4). Year Y = the current local year (lines +0.01 and -0.01 so far: net zero).
-- ===========================================================================================================
SELECT set_config('f.ye', make_date(current_setting('f.y')::int, 12, 31)::text, false);
CREATE FUNCTION pg_temp.close_year(p_user text, p_year int, p_reason text DEFAULT 'year end') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx(p_user::uuid, format('public.rpc_close_rounding_year_214(%L, %s, %L, %L)', '52140214-0000-0000-0000-0000000000a1',
                                         p_year, '52140214-0000-0000-0000-000000003200', p_reason))
$fn$;
CREATE FUNCTION pg_temp.reopen_year(p_user text, p_year int) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx(p_user::uuid, format('public.rpc_reopen_rounding_year_214(%L, %s, ''correction'')',
                                         '52140214-0000-0000-0000-0000000000a1', p_year))
$fn$;
CREATE FUNCTION pg_temp.set_year_periods(p_year int, p_status text) RETURNS void LANGUAGE sql AS $fn$
  UPDATE public.accounting_periods SET status = p_status
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND fiscal_year = p_year AND status <> 'permanently_closed'
$fn$;
-- A posted manual entry on the rounding account (owner, period open), sign: + = rounding debit.
CREATE FUNCTION pg_temp.rounding_line(p_date date, p_amount numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL214-R-' || substr(v::text, 1, 8), p_date, 'manual', 'draft', abs(p_amount), abs(p_amount));
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
    ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, 1, '52140214-0000-0000-0000-000000005990', GREATEST(p_amount, 0), GREATEST(-p_amount, 0)),
    ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, 2, '52140214-0000-0000-0000-000000005991', GREATEST(-p_amount, 0), GREATEST(p_amount, 0));
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
$fn$;

-- ق9 (owner 2026-12-07): until fiscal_year_start is frozen the rounding close and reopen are refused, without effect.
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_FISCAL_START_NOT_FROZEN', 'Y14a close refused until ق9 (fiscal_year_start frozen)');
SELECT pg_temp.refused(format('SELECT pg_temp.reopen_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_FISCAL_START_NOT_FROZEN', 'Y14b reopen refused until ق9');
SELECT pg_temp.ok((SELECT prosrc = E'\n  SELECT false\n' FROM pg_proc
                   WHERE oid = 'wardah_internal.rounding_year_fiscal_start_frozen_214(uuid)'::regprocedure),
                  'Y14c the ق9 hook body in 214 is SELECT false');
-- The rest of Y runs as after ق9: the owner stands in for the ق9 migration inside this test transaction only.
CREATE OR REPLACE FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $fn$ SELECT true $fn$;
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a06', current_setting('f.y')),
                       'PERMISSION_DENIED', 'Y12a the org admin without accounting.rounding_year.close');
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s, '' '')', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_REASON_REQUIRED', 'Y0 reason required');
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_PERIODS_OPEN', 'Y3 a period of the year is open');
SAVEPOINT y4;
DELETE FROM public.accounting_periods WHERE org_id = '52140214-0000-0000-0000-0000000000a1'
  AND period_code = current_setting('f.y') || '-03';
SELECT pg_temp.set_year_periods(current_setting('f.y')::int, 'closed');
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_PERIODS_MISSING', 'Y8b (case 3) a month of the year has no period, at zero balance');
ROLLBACK TO SAVEPOINT y4;
SAVEPOINT y5;
SELECT pg_temp.set_year_periods(current_setting('f.y')::int, 'closed');
UPDATE public.accounting_periods SET status = 'permanently_closed'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND period_code = current_setting('f.y') || '-01';
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_PERIOD_PERMANENT', 'Y8c (case 4) a permanently closed period, at zero balance');
ROLLBACK TO SAVEPOINT y5;

-- Zero balance (lines +0.01 and -0.01): a close event without an entry.
SELECT pg_temp.set_year_periods(current_setting('f.y')::int, 'closed');
SELECT pg_temp.close_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int);
SELECT pg_temp.ok((SELECT count(*) = 1 AND bool_and(kind = 'close' AND amount = 0 AND entry_id IS NULL AND cycle_no = 1)
                   FROM wardah_internal.rounding_year_events_214),
                  'Y1a zero balance: a close event without an entry (Y13: no annual-engine object needed)');
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_ALREADY_CLOSED', 'Y2 a second close of a closed year');
-- A line on the rounding account dated in the closed year, after its period was reopened (210): refused.
UPDATE public.accounting_periods SET status = 'open'
 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND current_setting('f.l')::date BETWEEN start_date AND end_date;
SELECT pg_temp.refused(format('SELECT pg_temp.rounding_line(%L::date, 0.02)', current_setting('f.l')),
                       'ROUNDING_YEAR_CLOSED', 'Y4a manual line on the rounding account in a closed year');
SELECT pg_temp.refused($q$SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e008', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":0.1}]')$q$,
                       'ROUNDING_YEAR_CLOSED', 'Y4b (Y9) a movement dated in a closed rounding year, period open');
SELECT pg_temp.refused(format('SELECT pg_temp.reopen_year(%L, %s)', '52140214-0000-0000-0000-000000000a07', current_setting('f.y')),
                       'PERMISSION_DENIED', 'Y12b reopen needs accounting.rounding_year.reopen (close key alone is not enough)');
SELECT pg_temp.reopen_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int);
SELECT pg_temp.ok((SELECT kind = 'reopen' AND amount = 0 AND entry_id IS NULL AND cycle_no = 1 AND reopens_event_id IS NOT NULL
                   FROM wardah_internal.rounding_year_events_214 ORDER BY event_seq DESC LIMIT 1),
                  'Y5a reopen of a zero close: a reopen event without an entry');
SELECT pg_temp.refused(format('SELECT pg_temp.reopen_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_YEAR_NOT_CLOSED', 'Y5b reopen of an open year');

-- Debit balance 0.02: close cycle 2 posts Dr 3200 0.02 / Cr 5990 0.02 on the last day of the year, inside a closed
-- period (the registry-bound exception), through the registered poster.
SELECT pg_temp.rounding_line(current_setting('f.l')::date, 0.02);
SELECT pg_temp.set_year_periods(current_setting('f.y')::int, 'closed');
SELECT pg_temp.close_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int);
SELECT pg_temp.ok((SELECT e.amount = 0.02 AND e.cycle_no = 2 AND g.entry_date = current_setting('f.ye')::date AND g.status = 'posted'
                          AND g.entry_type = 'adjustment' AND g.journal_origin = 'system' AND g.reference_type = 'ROUNDING_YEAR_CLOSE'
                          AND g.idempotency_key = 'rounding-year:' || e.id::text
                   FROM wardah_internal.rounding_year_events_214 e JOIN public.gl_entries g ON g.id = e.entry_id
                   ORDER BY e.event_seq DESC LIMIT 1)
                  AND pg_temp.bal('5990') = 0 AND pg_temp.bal('3200') = -10.51 + 0.02,
                  'Y1b/Y8 debit 0.02: close entry Dr RE / Cr rounding, last day of the year, in a closed period');
SELECT pg_temp.refused(format('SELECT pg_temp.rounding_line(%L::date, 0.05)', current_setting('f.ye')),
                       'PERIOD_CLOSED', 'Y8d another entry on the same date in the same transaction, without an event');
SELECT pg_temp.refused($q$INSERT INTO public.gl_entries (org_id, entry_number, entry_date, entry_type, status, reference_type)
                          VALUES ('52140214-0000-0000-0000-0000000000a1', 'GL214-FORGED', current_setting('f.ye')::date, 'manual',
                                  'draft', 'ROUNDING_YEAR_CLOSE')$q$,
                       'ROUNDING_YEAR_CLOSE_FORGED', 'Y6 a ROUNDING_YEAR_CLOSE entry without its event (owner insert)');
-- Y6b (review item 2): a forged close entry cannot be written by any path (Y6). To show that the reconciliation would
-- still expose one, it is prepared here in an isolated savepoint with the guards disabled by the owner in this test
-- database only; the identity does not exclude an unregistered entry, so the rounding difference appears.
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SAVEPOINT y6b;
SELECT set_config('f.rd', pg_temp.recon()->'p2'->'rounding'->>'difference', false);
ALTER TABLE public.gl_entries DISABLE TRIGGER USER;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER USER;
INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit, reference_type)
VALUES ('52140214-0000-0000-0000-00000000f06b', '52140214-0000-0000-0000-0000000000a1', 'GL214-FORGED-B', current_setting('f.l')::date,
        'adjustment', 'posted', 0.07, 0.07, 'ROUNDING_YEAR_CLOSE');
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000f06b', 1, '52140214-0000-0000-0000-000000005990', 0, 0.07),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-00000000f06b', 2, '52140214-0000-0000-0000-000000003200', 0.07, 0);
ALTER TABLE public.gl_entries ENABLE TRIGGER USER;
ALTER TABLE public.gl_entry_lines ENABLE TRIGGER USER;
SELECT pg_temp.ok((pg_temp.recon()->'p2'->'rounding'->>'difference')::numeric = current_setting('f.rd')::numeric - 0.07
                  AND NOT (pg_temp.recon()->>'all_balanced')::boolean,
                  'Y6b a forged close entry prepared in isolation is not excluded by the identity: its 0.07 shows as a difference');
ROLLBACK TO SAVEPOINT y6b;
-- Flush this transaction's deferred checks first (ALTER TABLE refuses while trigger events are pending).
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SAVEPOINT y8e;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER trg_wardah_184_posted_entry_integrity_lines;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER zz_rounding_year_closed_line_guard_214;
INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
SELECT org_id, org_id, entry_id, 3, '52140214-0000-0000-0000-000000005991', 0.01, 0
FROM wardah_internal.rounding_year_events_214 WHERE entry_id IS NOT NULL ORDER BY event_seq DESC LIMIT 1;
SELECT pg_temp.refused('SET CONSTRAINTS zz_rounding_year_entry_shape_214 IMMEDIATE', 'ROUNDING_YEAR_CLOSE_ENTRY_INVALID',
                       'Y8e a third line on the close entry (owner, other guards disabled)');
ROLLBACK TO SAVEPOINT y8e;
SELECT pg_temp.ok((SELECT md5(prosrc) = '0ebc3215e2f69ea1d9b3aff99cd64d8a' FROM pg_proc WHERE oid = 'public.assert_period_open(uuid,date)'::regprocedure)
                  AND (SELECT md5(prosrc) = 'e7b43a41768475b457580a216cd18ea7' FROM pg_proc WHERE oid = 'public.rpc_create_journal_entry(jsonb)'::regprocedure),
                  'Y11a assert_period_open and rpc_create_journal_entry unchanged');
SELECT pg_temp.ok(NOT has_function_privilege('authenticated', 'wardah_internal.post_registered_period_end_entry(regclass,uuid)', 'EXECUTE')
                  AND NOT has_function_privilege('service_role', 'wardah_internal.post_registered_period_end_entry(regclass,uuid)', 'EXECUTE')
                  AND NOT has_function_privilege('authenticated', 'wardah_internal.rounding_year_engine_gate_214(uuid,integer,text)', 'EXECUTE'),
                  'Y11b/Y13 no client grant on the registered poster or the engine hook');
SELECT pg_temp.refused(format($q$SELECT wardah_internal.post_registered_period_end_entry('public.gl_entries'::regclass, %L)$q$,
                              (SELECT id FROM wardah_internal.rounding_year_events_214 ORDER BY event_seq DESC LIMIT 1)),
                       'PERIOD_END_REGISTRY_UNKNOWN', 'Y11c the poster accepts only its closed registry list');
SELECT pg_temp.refused($q$UPDATE wardah_internal.rounding_year_events_214 SET reason = 'x'$q$, 'ROUNDING_YEAR_EVENTS_APPEND_ONLY', 'Y7a UPDATE on the registry (owner)');
SELECT pg_temp.refused($q$DELETE FROM wardah_internal.rounding_year_events_214$q$, 'ROUNDING_YEAR_EVENTS_APPEND_ONLY', 'Y7b DELETE on the registry (owner)');
SELECT pg_temp.refused($q$TRUNCATE wardah_internal.rounding_year_events_214 CASCADE$q$, 'ROUNDING_YEAR_EVENTS_APPEND_ONLY', 'Y7c TRUNCATE on the registry (owner)');

-- Y9: the next year (no lines). Its periods open -> refused; closed -> zero close. Then the earlier year cannot be
-- reopened while the next is closed (case 2 of the owner's review: the whole call rolls back).
SELECT pg_temp.set_year_periods(current_setting('f.y')::int + 1, 'closed');
SELECT pg_temp.close_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int + 1);
SELECT pg_temp.refused(format('SELECT pg_temp.reopen_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'ROUNDING_NEXT_YEAR_CLOSED', 'Y9a (case 2) reopen of a year whose next year is closed');
-- Case 1: the next year cannot close while an earlier year with lines (here netting to zero after cycles) is open.
SELECT pg_temp.reopen_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int + 1);
SELECT pg_temp.reopen_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int);
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', (current_setting('f.y')::int + 1)::text),
                       'ROUNDING_PRIOR_YEAR_NOT_CLOSED', 'Y9b (case 1) close before the earlier year with lines');
-- Re-close the year (cycle 3: amount = lines of the year incl. cycle 2's close and reopen entries = 0.02).
SELECT pg_temp.close_year('52140214-0000-0000-0000-000000000a04', current_setting('f.y')::int);
SELECT pg_temp.ok((SELECT amount = 0.02 AND cycle_no = 3 FROM wardah_internal.rounding_year_events_214 ORDER BY event_seq DESC LIMIT 1)
                  AND pg_temp.bal('5990') = 0
                  AND (SELECT count(*) FROM wardah_internal.rounding_year_events_214) = 7,
                  'Y7 cycles: close(1) reopen(1) close(2) reopen(2) close(3); the year balance is zero; no row changed');
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SAVEPOINT y9c;
ALTER TABLE public.gl_entry_lines DISABLE TRIGGER zz_rounding_year_closed_line_guard_214;
ALTER TABLE public.gl_entries DISABLE TRIGGER gl_entries_period_guard;
SELECT pg_temp.rounding_line(current_setting('f.ye')::date, 0.01);
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
ALTER TABLE public.gl_entry_lines ENABLE TRIGGER zz_rounding_year_closed_line_guard_214;
ALTER TABLE public.gl_entries ENABLE TRIGGER gl_entries_period_guard;
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', (current_setting('f.y')::int + 1)::text),
                       'ROUNDING_PRIOR_YEAR_BALANCE_NONZERO', 'Y9c a line slipped into the closed year (owner, guards disabled)');
ROLLBACK TO SAVEPOINT y9c;
-- Y13: replacing the hook with a refusing body stops both RPCs without effect (test DB only).
SAVEPOINT y13;
CREATE OR REPLACE FUNCTION wardah_internal.rounding_year_engine_gate_214(p_org uuid, p_fiscal_year integer, p_action text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $hook$
BEGIN
  RAISE EXCEPTION 'HOOK_TEST_REFUSED';
END
$hook$;
SELECT pg_temp.refused(format('SELECT pg_temp.close_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', (current_setting('f.y')::int + 1)::text),
                       'HOOK_TEST_REFUSED', 'Y13a the hook runs first in the close RPC');
SELECT pg_temp.refused(format('SELECT pg_temp.reopen_year(%L, %s)', '52140214-0000-0000-0000-000000000a04', current_setting('f.y')),
                       'HOOK_TEST_REFUSED', 'Y13b the hook runs first in the reopen RPC');
ROLLBACK TO SAVEPOINT y13;
SELECT pg_temp.ok((SELECT prosrc = E'\nBEGIN\n  RETURN;\nEND\n' FROM pg_proc
                   WHERE oid = 'wardah_internal.rounding_year_engine_gate_214(uuid,integer,text)'::regprocedure),
                  'Y13c the hook body in 214 is RETURN only');

-- I1 (review item 2): the corrupt data of Y8e, Y9c and V5/V6 is prepared only inside savepoints of this test, with
-- the guards disabled by the owner; nothing of it survives, and 214 offers no operational bypass: every 214 guard
-- trigger is enabled, and no 214 function reads session_replication_role or a bypass setting.
SELECT pg_temp.ok(
  NOT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
              WHERE NOT t.tgisinternal AND f.proname ~ '_214$' AND t.tgenabled <> 'O')
  AND (SELECT count(*) FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid WHERE NOT t.tgisinternal AND f.proname ~ '_214$') >= 15
  AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE NOT tgisinternal AND tgenabled <> 'O'
                  AND tgrelid IN ('public.gl_entries'::regclass, 'public.gl_entry_lines'::regclass, 'public.bins'::regclass,
                                  'public.stock_ledger_entries'::regclass))
  AND NOT EXISTS (SELECT 1 FROM pg_proc WHERE (proname ~ '_214$' OR proname = 'post_registered_period_end_entry')
                  AND prosrc ~* 'session_replication_role|bypass|skip_guard|wardah\.allow')
  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_txn_markers_214),
  'I1 no corrupt data or disabled guard left; no operational bypass in 214; no transaction marker left behind');

-- L2 (review item 4): in every writer body the gate call precedes every lock statement (row locks, the 206/207/191
-- lock helpers, advisory locks). Real-session proof for the issue and the return: acceptance_214_concurrency.sh.
CREATE FUNCTION pg_temp.gate_first(p_src text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $fn$
  SELECT g.pos IS NOT NULL AND (l.pos IS NULL OR g.pos < l.pos)
  FROM (SELECT min(m.pos) AS pos FROM (SELECT position(t IN p_src) AS pos
          FROM unnest(ARRAY['inventory_gl_gate_take_214(', 'inventory_gl_writer_begin_214(']) t) m WHERE m.pos > 0) g,
       (SELECT min(m.pos) AS pos FROM (SELECT (regexp_match(p_src, t, 'in'))[1] AS hit,
                                              length(substring(p_src FROM '(?is)^(.*?)' || t)) AS pos
          FROM unnest(ARRAY['for update', 'for share', 'perform\s+[a-z_.]*lock[a-z_0-9]*\(', 'pg_advisory']) t) m
        WHERE m.pos IS NOT NULL) l
$fn$;
SELECT pg_temp.ok(bool_and(pg_temp.gate_first(prosrc)) AND count(*) = 4, 'L2 gate first in the issue, return, backflush and approval bodies')
FROM pg_proc WHERE oid IN ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'::regprocedure,
                           'public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)'::regprocedure,
                           'wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)'::regprocedure,
                           'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure);
SELECT pg_temp.ok(NOT pg_temp.gate_first(E'BEGIN\n  PERFORM wardah_internal.mfg_production_lock_mo_206(v_mo);\n  PERFORM wardah_internal.inventory_gl_gate_take_214(p_org);\nEND')
                  AND NOT pg_temp.gate_first(E'BEGIN\n  PERFORM 1 FROM public.manufacturing_orders WHERE id = x FOR UPDATE;\n  PERFORM wardah_internal.inventory_gl_writer_begin_214(p_org, d);\nEND')
                  AND NOT pg_temp.gate_first(E'BEGIN\n  PERFORM 1;\nEND'),
                  'L2n negative control: a lock before the gate, or no gate at all, is detected');

-- Every deferred check of the whole run (184 integrity, pending GL, rounding entry shape) fires here as at COMMIT.
SET CONSTRAINTS ALL IMMEDIATE;
SELECT 'GL214 ACCEPTANCE: ALL PASS' AS result;
ROLLBACK;
