-- Acceptance for Migration 214, runbook §8.1 (review 2026-12-07): the cutover readiness report
-- rpc_inventory_gl_cutover_report_214 (read-only; design §4.7, paper ت8) and the cutover RPC
-- rpc_execute_inventory_gl_cutover_214, which in 214 always refuses CUTOVER_WRITERS_NOT_CONVERTED without effect (s2).
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 214:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_214_cutover_report.sql
-- The checks do not stop at the first failure; the run ends with GL214_CUTOVER_REPORT: ALL PASS, or raises
-- GL214_CUTOVER_REPORT_FAIL listing every failed check. Corrupt data (bin drift, a WIP log without its source, two
-- diverging warehouse sources) is prepared by the owner inside savepoints only, with the guards disabled there.
--
-- History (mode none): fixture stock in WA (1310): P1 3 kg = 10.0000, P2 1 kg = 1.0050; a journal Dr 1310 11.01 /
-- Cr 3200 (the receipts as they were posted, at 2dp); an issue of P1 1 kg (svd -3.3333, never posted: K3); a journal
-- of 50.00 on 1395, an inventory account never linked to a warehouse.
\set ON_ERROR_STOP 1
BEGIN;
DO $chk$
BEGIN
  IF to_regprocedure('public.rpc_inventory_gl_cutover_report_214(uuid,date)') IS NULL THEN
    RAISE EXCEPTION 'GL214_CUTOVER_REPORT_FAIL (1 of 1 checks): rpc_inventory_gl_cutover_report_214 does not exist';
  END IF;
END
$chk$;
\i acceptance_214_fixtures.sql

CREATE TEMP TABLE t214c_results (n serial, label text, ok boolean, detail text);
CREATE FUNCTION pg_temp.ok(p boolean, p_label text, p_detail text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO t214c_results(label, ok, detail) VALUES (p_label, p IS TRUE, p_detail);
  RAISE NOTICE '% %', CASE WHEN p IS TRUE THEN 'PASS' ELSE 'FAIL' END, p_label;
END
$fn$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, stock_value, gl_amount, gl_account_id), ';' ORDER BY id) FROM public.stock_ledger_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, stock_value), ';' ORDER BY id) FROM public.bins WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, cost_material), ';' ORDER BY id) FROM public.stage_wip_log WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, status, total_debit), ';' ORDER BY id) FROM public.gl_entries WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT string_agg(concat_ws(',', id, account_id, debit, credit), ';' ORDER BY id) FROM public.gl_entry_lines WHERE org_id = '52140214-0000-0000-0000-0000000000a1'),
    (SELECT count(*) FROM wardah_internal.inventory_gl_cutover_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_openings_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_cutover_classifications_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_system_entries_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_txn_markers_214),
    (SELECT count(*) FROM public.audit_logs WHERE org_id = '52140214-0000-0000-0000-0000000000a1')))
$fn$;
-- p_sql must be refused with p_code and leave no effect.
CREATE FUNCTION pg_temp.refused(p_sql text, p_code text, p_label text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_msg text; v_detail text; v_before text := pg_temp.state();
BEGIN
  BEGIN
    EXECUTE p_sql;
    RAISE EXCEPTION 'T214C_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
  END;
  IF v_msg = 'T214C_ACCEPTED' THEN
    PERFORM pg_temp.ok(false, p_label, 'accepted, expected ' || p_code);
  ELSE
    PERFORM pg_temp.ok(v_msg LIKE p_code || '%' AND pg_temp.state() = v_before, p_label, v_msg);
  END IF;
  RETURN v_detail;
END
$fn$;
CREATE FUNCTION pg_temp.report(p_date date DEFAULT NULL, p_user text DEFAULT '52140214-0000-0000-0000-000000000a08') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx(p_user::uuid, format('public.rpc_inventory_gl_cutover_report_214(%L, %L::date)', '52140214-0000-0000-0000-0000000000a1', p_date))
$fn$;
CREATE FUNCTION pg_temp.acc(p_r jsonb, p_code text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT a FROM jsonb_array_elements(p_r->'accounts') a WHERE a->>'code' = p_code
$fn$;
CREATE FUNCTION pg_temp.blocks(p_r jsonb, p_code text) RETURNS boolean LANGUAGE sql AS $fn$
  SELECT (p_r->'blocking') ? p_code
$fn$;
CREATE FUNCTION pg_temp.je(p_date date, p_dr text, p_cr text, p_amount numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL214C-' || substr(v::text, 1, 8), p_date, 'manual', 'draft', p_amount, p_amount);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  SELECT '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, x.n, a.id, x.dr, x.cr
  FROM (VALUES (1, p_dr, p_amount, 0::numeric), (2, p_cr, 0::numeric, p_amount)) x(n, code, dr, cr)
  JOIN public.gl_accounts a ON a.org_id = '52140214-0000-0000-0000-0000000000a1' AND a.code = x.code;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
$fn$;
CREATE FUNCTION pg_temp.execute(p_user text, p_date date, p_key text DEFAULT 'cut-1') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx(p_user::uuid, format('public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, ''[]''::jsonb, ''[]''::jsonb, %L)',
                                         '52140214-0000-0000-0000-0000000000a1', p_date, p_key))
$fn$;

-- The explicit cutover key for the remap user (a5); the org admin (a6) does not hold it.
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT '52140214-0000-0000-0000-0000000000c5', id FROM public.permissions WHERE permission_key = 'accounting.inventory_cutover.execute';
SELECT set_config('f.d', date_trunc('month', current_setting('f.l')::date)::date::text, false);
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000001395', '52140214-0000-0000-0000-0000000000a1', '1395', 'Old inventory, unlinked', 'ASSET', 'inventory', 'DEBIT');
SELECT pg_temp.je(current_setting('f.d')::date, '1310', '3200', 11.01);
SELECT pg_temp.je(current_setting('f.d')::date, '1395', '3200', 50.00);
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000e301', '[{"p":"52140214-0000-0000-0000-0000000002f1","q":1}]');
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SELECT set_config('f.s0', pg_temp.state(), false);

-- ============================================================================================================
-- Report: permission, read-only, writers gate.
-- ============================================================================================================
SELECT pg_temp.refused(format('SELECT pg_temp.report(NULL, %L)', '52140214-0000-0000-0000-000000000a01'),
                       'PERMISSION', 'R1a the issuer without reports.financial.read cannot read the report');
SELECT set_config('f.r', pg_temp.report(current_setting('f.d')::date)::text, false);
SELECT pg_temp.ok(current_setting('f.r')::jsonb->>'mode' = 'none' AND pg_temp.state() = current_setting('f.s0'),
                  'R1b reports.financial.read reads it; mode none; nothing written');
SELECT pg_temp.ok(NOT (current_setting('f.r')::jsonb->>'ready')::boolean
                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_WRITERS_NOT_CONVERTED')
                  AND current_setting('f.r')::jsonb->'unconverted_writers' = jsonb_build_array(
                        'public.rpc_cancel_stock_adjustment(uuid,text)', 'public.rpc_manual_stock_movement_v2(jsonb)',
                        'public.rpc_post_delivery_note(jsonb)', 'public.rpc_post_goods_receipt(jsonb)', 'public.rpc_submit_stock_adjustment(uuid)'),
                  'R2 s2: not ready; the five writers left for ت10-ب are listed (CUTOVER_WRITERS_NOT_CONVERTED)',
                  current_setting('f.r')::jsonb->>'unconverted_writers');

-- ============================================================================================================
-- Named items per account (ت8-ب). 1310: bins P1 6.6667 + P2 1.0050 = 7.6717 -> opening 6.67 + 1.01 = 7.68; ledger 11.01;
-- cutover line 7.68 - 11.01 = -3.33 = bin rounding 0.0083 + unposted issue -3.3333 + unexplained -0.0050 (the P2
-- receipt posted at 1.01 for 1.0050: historical document rounding, not separated from the residual in 214).
-- ============================================================================================================
SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'ledger')::numeric = 11.01
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'opening')::numeric = 7.68
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'cutover_line')::numeric = -3.33,
                  'R3a 1310: ledger 11.01, opening Σ round2(bin) 7.68, cutover line -3.33',
                  pg_temp.acc(current_setting('f.r')::jsonb, '1310')::text);
SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r')::jsonb, '1310')->'items'->>'bin_rounding')::numeric = 0.0083
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->'items'->>'bin_drift')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->'items'->>'remap_transfer')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1310')->'items'->>'unposted_issues')::numeric = -3.3333,
                  'R3b named items: bin rounding 0.0083, drift 0, remap 0, unposted issue (K3) -3.3333');
SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'unexplained')::numeric = -0.0050
                  AND pg_temp.acc(current_setting('f.r')::jsonb, '1310')->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                  AND pg_temp.blocks(current_setting('f.r')::jsonb, 'CUTOVER_UNEXPLAINED_DIFFERENCE'),
                  'R3c the residual -0.0050 is reported and blocks (never buried in the rounding account)');
SELECT pg_temp.ok(pg_temp.acc(current_setting('f.r')::jsonb, '1395')->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1395')->>'ledger')::numeric = 50.00
                  AND (pg_temp.acc(current_setting('f.r')::jsonb, '1395')->>'opening')::numeric = 0,
                  'R3d GL-only inventory account 1395 (never linked) is in the report: ledger 50.00, opening 0, unexplained',
                  COALESCE(pg_temp.acc(current_setting('f.r')::jsonb, '1395')::text, 'absent'));
SELECT pg_temp.ok((current_setting('f.r')::jsonb->'wip'->>'opening')::numeric = 3.33
                  AND (current_setting('f.r')::jsonb->'wip'->>'cost_material')::numeric = 3.3333
                  AND (current_setting('f.r')::jsonb->'wip'->>'ledger')::numeric = 0
                  AND (current_setting('f.r')::jsonb->'wip'->>'cutover_line')::numeric = 3.33
                  AND jsonb_array_length(current_setting('f.r')::jsonb->'wip_keys_unexplained') = 0,
                  'R3e WIP: opening Σ round2(cost_material) 3.33, line 3.33, every log equal to its movements',
                  current_setting('f.r')::jsonb->>'wip');
-- A pre-cutover remap (s3) of WA to 1320 dated tomorrow: 1320 now holds the bins of rows posted under 1310.
SAVEPOINT r4;
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05',
  format('public.rpc_remap_warehouse_inventory_account_214(%L, %L, %L, %L::date, ''test'', ''r4'')', '52140214-0000-0000-0000-0000000000a1',
         '52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-000000001320', current_setting('f.l')::date + 1));
SELECT set_config('f.r4', pg_temp.report(current_setting('f.d')::date)::text, false);
SELECT pg_temp.ok((pg_temp.acc(current_setting('f.r4')::jsonb, '1320')->'items'->>'remap_transfer')::numeric = 7.6717
                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->'items'->>'remap_transfer')::numeric = -7.6717
                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->>'opening')::numeric = 0
                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1320')->>'opening')::numeric = 7.68
                  AND (pg_temp.acc(current_setting('f.r4')::jsonb, '1310')->>'unexplained')::numeric
                      + (pg_temp.acc(current_setting('f.r4')::jsonb, '1320')->>'unexplained')::numeric = -0.0050,
                  'R4 pre-cutover remap: the rows stay with 1310 (account in force), the bins with 1320; transfer ±7.6717, same residual');
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214c_results t \gset
ROLLBACK TO SAVEPOINT r4;
INSERT INTO t214c_results SELECT * FROM json_populate_recordset(NULL::t214c_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214c_results x WHERE x.n = k.n);

-- ============================================================================================================
-- ت8-ج bin drift with the replay; ت8-ط WIP per key; s1 warehouse sources; ت8-أ the date.
-- ============================================================================================================
SAVEPOINT r5;
ALTER TABLE public.bins DISABLE TRIGGER USER;
ALTER TABLE public.stock_ledger_entries DISABLE TRIGGER USER;
-- The bin and its last row both set to 6.6668 (Σ svd 6.6667) out of band: the old writer's arithmetic replays 6.6667, so
-- this is not proven (owner review of 4ac37173, P1; a real old-writer drift is D2 in acceptance_214_cutover_review.sh).
UPDATE public.stock_ledger_entries SET stock_value = 6.6668 WHERE id = (SELECT id FROM public.stock_ledger_entries
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND product_id = '52140214-0000-0000-0000-0000000002f1' ORDER BY entry_seq DESC NULLS LAST, created_at DESC, id DESC LIMIT 1);
UPDATE public.bins SET stock_value = 6.6668 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND product_id = '52140214-0000-0000-0000-0000000002f1';
-- P2: the bin moved to 8.0050 without any row (bin 8.0050, rows 1.0050, last row 1.0050): not reproduced.
UPDATE public.bins SET stock_value = 8.0050 WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND product_id = '52140214-0000-0000-0000-0000000002f2';
ALTER TABLE public.bins ENABLE TRIGGER USER;
ALTER TABLE public.stock_ledger_entries ENABLE TRIGGER USER;
SELECT set_config('f.r5', pg_temp.report(current_setting('f.d')::date)::text, false);
SELECT pg_temp.ok((SELECT b->>'status' = 'CUTOVER_BIN_DRIFT_UNEXPLAINED' AND (b->>'drift')::numeric = 0.0001
                          AND (b->>'replay')::numeric = 6.6667
                   FROM jsonb_array_elements(current_setting('f.r5')::jsonb->'bins_drift') b WHERE b->>'product_id' = '52140214-0000-0000-0000-0000000002f1')
                  AND (SELECT b->>'status' = 'CUTOVER_BIN_DRIFT_UNEXPLAINED' AND (b->>'drift')::numeric = 7.0000
                       FROM jsonb_array_elements(current_setting('f.r5')::jsonb->'bins_drift') b WHERE b->>'product_id' = '52140214-0000-0000-0000-0000000002f2')
                  AND pg_temp.blocks(current_setting('f.r5')::jsonb, 'CUTOVER_BIN_DRIFT_UNEXPLAINED'),
                  'R5 stored 6.6668 not produced by the replay (6.6667) and drift 7.0000 with no row: both CUTOVER_BIN_DRIFT_UNEXPLAINED',
                  current_setting('f.r5')::jsonb->>'bins_drift');
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214c_results t \gset
ROLLBACK TO SAVEPOINT r5;
INSERT INTO t214c_results SELECT * FROM json_populate_recordset(NULL::t214c_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214c_results x WHERE x.n = k.n);
SAVEPOINT r6;
-- Two logs whose totals agree but whose keys do not: the issue's log 3.3333 -> 0, a second log of the order holding
-- 3.3333 without any movement.
ALTER TABLE public.stage_wip_log DISABLE TRIGGER USER;
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end, cost_material) VALUES
  ('52140214-0000-0000-0000-0000000006a9', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000003a1',
   '52140214-0000-0000-0000-0000000000e1', (date_trunc('month', current_setting('f.l')::date) - interval '1 month')::date,
   (date_trunc('month', current_setting('f.l')::date) - interval '1 day')::date, 3.3333);
UPDATE public.stage_wip_log SET cost_material = 0 WHERE id = '52140214-0000-0000-0000-0000000006a1';
ALTER TABLE public.stage_wip_log ENABLE TRIGGER USER;
SELECT set_config('f.r6', pg_temp.report(current_setting('f.d')::date)::text, false);
SELECT pg_temp.ok(jsonb_array_length(current_setting('f.r6')::jsonb->'wip_keys_unexplained') = 2
                  AND (current_setting('f.r6')::jsonb->'wip'->>'cost_material')::numeric = 3.3333
                  AND pg_temp.blocks(current_setting('f.r6')::jsonb, 'CUTOVER_WIP_UNEXPLAINED'),
                  'R6 ت8-ط: two logs off by -3.3333 and +3.3333 (total unchanged) are both CUTOVER_WIP_UNEXPLAINED',
                  current_setting('f.r6')::jsonb->>'wip_keys_unexplained');
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214c_results t \gset
ROLLBACK TO SAVEPOINT r6;
INSERT INTO t214c_results SELECT * FROM json_populate_recordset(NULL::t214c_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214c_results x WHERE x.n = k.n);
SAVEPOINT r7;
ALTER TABLE public.warehouse_gl_mapping DISABLE TRIGGER USER;
INSERT INTO public.warehouse_gl_mapping (warehouse_id, org_id, stock_account)
VALUES ('52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001399')
ON CONFLICT (warehouse_id) DO UPDATE SET stock_account = EXCLUDED.stock_account;
ALTER TABLE public.warehouse_gl_mapping ENABLE TRIGGER USER;
SELECT pg_temp.ok(pg_temp.blocks(pg_temp.report(current_setting('f.d')::date), 'CUTOVER_WAREHOUSE_ACCOUNT_SOURCES_DIVERGE')
                  AND (SELECT count(*) = 1 FROM jsonb_array_elements(pg_temp.report(current_setting('f.d')::date)->'warehouse_sources_diverging') w
                       WHERE w->>'code' = 'GL214-WA'),
                  'R7 s1: WA with 1310 on the warehouse and 1399 in the mapping is listed and blocks');
-- The results recorded inside the savepoint are kept across its rollback (psql variable).
SELECT json_agg(t)::text AS keep FROM t214c_results t \gset
ROLLBACK TO SAVEPOINT r7;
INSERT INTO t214c_results SELECT * FROM json_populate_recordset(NULL::t214c_results, :'keep'::json) k
WHERE NOT EXISTS (SELECT 1 FROM t214c_results x WHERE x.n = k.n);
SELECT pg_temp.ok(pg_temp.blocks(pg_temp.report(current_setting('f.l')::date), 'CUTOVER_DATE_NOT_OPEN_PERIOD_START') = (current_setting('f.l') <> current_setting('f.d'))
                  AND NOT pg_temp.blocks(pg_temp.report(current_setting('f.d')::date), 'CUTOVER_DATE_NOT_OPEN_PERIOD_START')
                  AND pg_temp.blocks(pg_temp.report(current_setting('f.d')::date), 'CUTOVER_EARLIER_PERIOD_OPEN'),
                  'R8 ت8-أ: a date that is not the first day of its period blocks; earlier open periods block');

-- ============================================================================================================
-- Execute: explicit key only; the gate first; in 214 always CUTOVER_WRITERS_NOT_CONVERTED without effect.
-- ============================================================================================================
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L, %L::date)', '52140214-0000-0000-0000-000000000a06', current_setting('f.d')),
                       'PERMISSION_DENIED', 'X1 the organization admin without the explicit key accounting.inventory_cutover.execute');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L, NULL::date)', '52140214-0000-0000-0000-000000000a05'),
                       'CUTOVER_PARAMETERS_REQUIRED', 'X2 the date and the key are required');
SELECT set_config('f.x3', COALESCE(pg_temp.refused(format('SELECT pg_temp.execute(%L, %L::date)', '52140214-0000-0000-0000-000000000a05', current_setting('f.d')),
                       'CUTOVER_WRITERS_NOT_CONVERTED', 'X3 with the explicit key: CUTOVER_WRITERS_NOT_CONVERTED, no cutover row, opening, entry or marker'), ''), false);
SELECT pg_temp.ok(current_setting('f.x3') LIKE '%CUTOVER_UNEXPLAINED_DIFFERENCE%' AND current_setting('f.x3') LIKE '%rpc_post_goods_receipt(jsonb)%',
                  'X4 the refusal carries every blocking reason of the report and the writers left', current_setting('f.x3'));
SELECT pg_temp.ok(wardah_internal.inventory_gl_mode_214('52140214-0000-0000-0000-0000000000a1') = 'none'
                  AND pg_temp.state() = current_setting('f.s0'),
                  'X5 the organization stays in mode none; state exactly as before the report and the refusals');
SELECT pg_temp.ok((SELECT position('inventory_gl_gates_214' IN prosrc) > 0
                          AND position('inventory_gl_gates_214' IN prosrc) < position('inventory_gl_cutover_report_core_214' IN prosrc)
                          AND position('FOR UPDATE' IN prosrc) < position('inventory_gl_cutover_report_core_214' IN prosrc)
                          AND position('require_explicit_grant_214' IN prosrc) < position('inventory_gl_gates_214' IN prosrc)
                   FROM pg_proc WHERE oid = 'public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)'::regprocedure),
                  'X6 §4.7.1: the gate FOR UPDATE is the first lock, before any read of the sources');
SELECT pg_temp.ok(NOT has_function_privilege('anon', 'public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)', 'EXECUTE')
                  AND NOT has_function_privilege('anon', 'public.rpc_inventory_gl_cutover_report_214(uuid,date)', 'EXECUTE')
                  AND NOT has_function_privilege('authenticated', 'wardah_internal.inventory_gl_cutover_report_core_214(uuid,date)', 'EXECUTE'),
                  'X7 grants: the two RPCs to authenticated only; the core is internal');

-- ============================================================================================================
-- After a cutover (fixture: what the cutover writes, here without 1395): CUTOVER_ALREADY_EXECUTED, missing opening.
-- ============================================================================================================
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310', 'inventory', 7.68, 11.01),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320', 'inventory', 0, 0),
  ('52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001340', 'wip', 3.33, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq)
SELECT '52140214-0000-0000-0000-0000000000a1', current_setting('f.l')::date + 1, max(entry_seq) FROM public.stock_ledger_entries;
SELECT set_config('f.r9', pg_temp.report(NULL)::text, false);
SELECT pg_temp.ok(current_setting('f.r9')::jsonb->>'mode' = 'p2'
                  AND pg_temp.blocks(current_setting('f.r9')::jsonb, 'CUTOVER_ALREADY_EXECUTED')
                  AND pg_temp.acc(current_setting('f.r9')::jsonb, '1395')->>'status' = 'CUTOVER_OPENING_MISSING'
                  AND current_setting('f.r9')::jsonb->'accounts_missing_opening' = '["1395"]'::jsonb,
                  'R9 after the cutover: CUTOVER_ALREADY_EXECUTED; the GL-only historical 1395 without opening: CUTOVER_OPENING_MISSING');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L, %L::date, ''cut-2'')', '52140214-0000-0000-0000-000000000a05', current_setting('f.d')),
                       'CUTOVER_ALREADY_EXECUTED', 'X8 a second cutover is refused');

SET CONSTRAINTS ALL IMMEDIATE;
DO $end$
DECLARE v text;
BEGIN
  SELECT string_agg(label || COALESCE(' [' || detail || ']', ''), E'\n' ORDER BY n) INTO v FROM t214c_results WHERE NOT ok;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION E'GL214_CUTOVER_REPORT_FAIL (% of % checks):\n%', (SELECT count(*) FROM t214c_results WHERE NOT ok),
      (SELECT count(*) FROM t214c_results), v;
  END IF;
  RAISE NOTICE 'GL214_CUTOVER_REPORT: ALL PASS (% checks)', (SELECT count(*) FROM t214c_results);
END
$end$;
ROLLBACK;
