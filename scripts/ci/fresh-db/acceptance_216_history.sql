-- Acceptance for Migration 216 (t10-b), part 1: the history and the cutover (design §4.0-§4.3أ, runbook §5):
--   one walk for the documents and the bins (owner condition of 2026-12-09 on card D1: both writer arithmetics, the
--   writer named, no tolerance widened, a mixed history on one bin, documents and bins never disagree on a row);
--   the alignment rows (owner condition: the owner's 995.0100 / 995.0099 case before and after the cutover and after a
--   later issue and receipt, on every consumer of SLE sums);
--   the rounding components (card D2: the 6dp WIP kinds; each source once; sum = the rounding line).
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 216:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_216_history.sql
-- Ends with ACCEPTANCE_216_HISTORY: ALL PASS, or raises ACCEPTANCE_216_HISTORY_FAIL listing every failed check.
-- The history is written by the bodies that wrote it (pg_temp.era, exact bodies from acceptance_216_old_bodies.sql).
\set ON_ERROR_STOP 1
\set WA '52140214-0000-0000-0000-0000000000f1'
\set WB '52140214-0000-0000-0000-0000000000f2'
\set P1 '52140214-0000-0000-0000-0000000002f1'
\set P2 '52140214-0000-0000-0000-0000000002f2'
\set P3 '52160216-0000-0000-0000-0000000002f3'
\set P5 '52160216-0000-0000-0000-0000000002f5'
\set ORG '52140214-0000-0000-0000-0000000000a1'
BEGIN;
\i acceptance_216_fixtures.sql

-- ============================================================================================================
-- History. Era pre_214 (the helpers before 214):
--   H1 the owner's case: GRN P3 2 kg at 995.00995 (svd 1990.0199), delivery 1 kg: cost 995.00995 is at half of the
--      fourth decimal, so both arithmetics give svd -995.0100 but leave different bins: pre-214 995.0100, 214 995.0099.
--      The writer left 995.0100: the row is named pre_214 by its recorded stock_value. Bin 995.0100, sum svd 995.0099.
--   H2 GRN P5 3 kg at 3.33, delivery 1 kg: both arithmetics give -3.3300 and the same bin: 'either'; it lies between
--      the last pre-214 row (H1) and the first 214 row (H4), so nothing names its writer: it stays 'either'.
-- Era 215 (the 214 helpers, the writers as 215 left them):
--   H3 GRN P3 1 kg at 994.0099 (bin 1989.0199); H4 delivery P3 1 kg: cost 994.50995 at half again: the writer (214)
--      left 994.5099, named 214. The bin now has a pre-214 row and a 214 row (mixed history).
--   H5 material issue P1 1 kg of 3 kg = 10.0000: -3.3333, the same bin either way: 'either', after the first 214 row:
--      214; WIP cost_material 3.333300.
--   H6 adjustment decrease P5 0.5 kg of 2 kg = 6.6600 (-1.6650; 'either', after the first 214 row: 214), H7 its cancel.
--   H8 manual movement in P1 WB 1 kg at 2.00005 (no GL ever: the manual group of 1320).
-- ============================================================================================================
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb) AS h1g \gset
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb) AS h1d \gset
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":3.33}]', :'P5')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P5')::jsonb) AS h2d \gset
SELECT pg_temp.era('215');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":994.0099}]', :'P3')::jsonb) AS h3g \gset
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb) AS h4d \gset
SELECT pg_temp.issue('52160216-0000-0000-0000-00000000e501', format('[{"p":"%s","q":1}]', :'P1')::jsonb);
SELECT pg_temp.adj(format('[{"p":"%s","dq":-0.5}]', :'P5')::jsonb) AS h6 \gset
SELECT pg_temp.submit(:'h6');
SELECT pg_temp.cancel(:'h6');
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P1', 'warehouse_id', :'WB', 'movement_type', 'in', 'quantity', 1, 'unit_cost_entered', 2.00005)::text));
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();

SELECT pg_temp.ok(pg_temp.bin_value(:'P3') = 994.5099 AND pg_temp.sum_svd(:'P3') = 994.5098
                  AND pg_temp.bin_value(:'P1') = 6.6667 AND pg_temp.sum_svd(:'P1') = 6.6667,
                  'H0 the history as written: P3 bin 994.5099 / sum svd 994.5098 (drift 0.0001 from H1); P1 6.6667 both',
                  concat_ws(' ', pg_temp.bin_value(:'P3'), pg_temp.sum_svd(:'P3'), pg_temp.bin_value(:'P1'), pg_temp.sum_svd(:'P1')));

-- ============================================================================================================
-- W: the walk names the writer of every outgoing row, exactly, and the documents and the bins read the same walk.
-- ============================================================================================================
CREATE TEMP TABLE t216_rows AS
SELECT r.*, s.voucher_number FROM wardah_internal.inventory_gl_rows_216(:'ORG', false, NULL) r
JOIN public.stock_ledger_entries s ON s.id = r.id;
SELECT pg_temp.ok((SELECT matched = 'pre_214' AND writer = 'pre_214' AND svd = -995.0100 AND recorded_value = 995.0100
                   FROM t216_rows WHERE voucher_id = (:'h1d'::jsonb->>'delivery_id')::uuid),
                  'W1 H1: svd fits both arithmetics; the recorded bin 995.0100 names the pre-214 writer');
SELECT pg_temp.ok((SELECT matched = 'either' AND writer = 'either' FROM t216_rows WHERE voucher_id = (:'h2d'::jsonb->>'delivery_id')::uuid)
                  AND (SELECT d->>'status' = 'historical_rounding' AND d->>'outgoing_order' = 'either'
                       FROM jsonb_array_elements(pg_temp.report(current_setting('f.d')::date)->'historical_documents') d
                       WHERE d->>'doc_id' = :'h2d'::jsonb->>'delivery_id'),
                  'W2 H2: both arithmetics leave the same row and bin; between the last pre-214 row and the first 214 row nothing '
                  || 'names the writer: either, and the document is explained because both give the posted amount');
SELECT pg_temp.ok((SELECT matched = '214' AND writer = '214' AND recorded_value = 994.5099
                   FROM t216_rows WHERE voucher_id = (:'h4d'::jsonb->>'delivery_id')::uuid),
                  'W3 H4: the recorded bin 994.5099 names the 214 writer (the pre-214 arithmetic leaves 994.5100)');
SELECT pg_temp.ok((SELECT matched = 'either' AND writer = '214' AND svd = -3.3333 FROM t216_rows WHERE voucher_type = 'Material Consumption'),
                  'W4 H5: the issue row: either, after the first 214 row: 214');
SELECT pg_temp.ok((SELECT matched = 'either' AND writer = '214' FROM t216_rows WHERE voucher_type = 'Stock Adjustment')
                  AND (SELECT matched = 'reversal' FROM t216_rows WHERE voucher_type = 'Stock Adjustment Reversal'),
                  'W5 H6/H7: the adjustment row (either, after the first 214 row: 214) and its reversal');
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM t216_rows WHERE writer IS NULL OR order_conflict),
                  'W6 every historical row is reproduced; no order conflict');

SELECT pg_temp.report(current_setting('f.d')::date) AS r0 \gset
SELECT pg_temp.ok((SELECT b->>'status' = 'explained_by_old_writer' AND b->>'replay_order' = '214,pre_214'
                          AND (b->>'replay')::numeric = 994.5099 AND (b->>'drift')::numeric = 0.0001
                          AND (b->>'replay_214')::numeric = 994.5100
                   FROM jsonb_array_elements(:'r0'::jsonb->'bins_drift') b WHERE b->>'product_id' = :'P3'),
                  'W7 mixed bin P3 (pre_214 then 214): explained by the one walk (replay 994.5099 = bin); the 214 replay alone '
                  || '(994.5100) would not reproduce it - the owner''s decision D1, reported beside it',
                  :'r0'::jsonb->>'bins_drift');
SELECT pg_temp.ok((SELECT d->>'status' = 'historical_rounding' AND d->>'outgoing_order' = 'pre_214' AND (d->>'posted')::numeric = -995.01
                   FROM jsonb_array_elements(:'r0'::jsonb->'historical_documents') d WHERE d->>'doc_id' = :'h1d'::jsonb->>'delivery_id')
                  AND (SELECT d->>'status' = 'historical_rounding' AND d->>'outgoing_order' = '214' AND (d->>'posted')::numeric = -994.51
                       FROM jsonb_array_elements(:'r0'::jsonb->'historical_documents') d WHERE d->>'doc_id' = :'h4d'::jsonb->>'delivery_id'),
                  'W8 each delivery replayed with the arithmetic of its own writer: H1 -995.01 (pre_214), H4 -994.51 (214)');
-- W9 the documents and the bins never disagree on a row: a document is explained only if every one of its rows is
-- reproduced by the walk, and a row the bin check lists as not reproduced belongs to no explained document
SELECT pg_temp.ok(NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'r0'::jsonb->'historical_documents') d, jsonb_array_elements_text(d->'sle_ids') i
    WHERE d->>'status' = 'historical_rounding'
      AND (EXISTS (SELECT 1 FROM t216_rows r WHERE r.id = i::uuid AND r.writer IS NULL)
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(:'r0'::jsonb->'bins_drift') b,
                             jsonb_array_elements(b->'outgoing_svd_mismatches') m WHERE m->>'sle_id' = i))),
                  'W9 no row is accepted by the document replay and refused by the bin check (one walk)');

-- ============================================================================================================
-- R: the report before the cutover. Ready with the classification of the opening stock (no replayed source).
-- ============================================================================================================
SELECT pg_temp.ok(:'r0'::jsonb->'blocking' = '["CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED"]'::jsonb,
                  'R1 without classifications only the unposted manual rows block (opening stock and H8)', :'r0'::jsonb->>'blocking');
SELECT jsonb_build_array(pg_temp.opening_cls(),
         jsonb_build_object('kind', 'manual_movement', 'control_account_id', '52140214-0000-0000-0000-000000001320',
           'account_id', '52140214-0000-0000-0000-000000003200', 'amount', 2.00, 'reason', 'manual receipt never posted',
           'sle_ids', (SELECT jsonb_agg(id) FROM public.stock_ledger_entries WHERE voucher_type = 'Manual Stock Movement'))) AS cls \gset
SELECT wardah_internal.inventory_cutover_state_216(:'ORG', current_setting('f.d')::date, :'cls'::jsonb, '[]'::jsonb) AS s0 \gset
SELECT pg_temp.ok((:'s0'::jsonb->>'ready')::boolean AND jsonb_array_length(:'s0'::jsonb->'classification_errors') = 0,
                  'R2 with the two manual classifications the state is ready', :'s0'::jsonb->>'blocking');
SELECT pg_temp.ok((SELECT count(*) = count(DISTINCT (c->>'kind') || (c->>'source_ref')) FROM jsonb_array_elements(:'s0'::jsonb->'rounding_components') c)
                  AND (SELECT sum((c->>'amount')::numeric) FROM jsonb_array_elements(:'s0'::jsonb->'rounding_components') c)
                      = (:'s0'::jsonb->>'rounding')::numeric,
                  'R3 D2: each source once (no double count); the components sum to the rounding line',
                  (:'s0'::jsonb->>'rounding') || ' vs ' || (:'s0'::jsonb->>'rounding_components_sum'));
SELECT pg_temp.ok((SELECT (c->>'amount')::numeric = 0.003300 FROM jsonb_array_elements(:'s0'::jsonb->'rounding_components') c
                   WHERE c->>'kind' = 'wip_opening_rounding')
                  AND (SELECT (c->>'amount')::numeric = -0.0001 AND c->'sle_ids' = '[]'::jsonb FROM jsonb_array_elements(:'s0'::jsonb->'rounding_components') c
                       WHERE c->>'kind' = 'bin_drift'),
                  'R4 D2: the WIP rounding at 6dp (3.333300 - 3.33); the drift of P3 (sum svd - bin = -0.0001), not yet sourced (no '
                  || 'alignment row before the cutover)');

-- ============================================================================================================
-- AL: the alignment (owner condition). Before the cutover the SLE sums read 995.0099-type values; the cutover writes
-- one zero-quantity row per listed bin (no GL), after which every consumer of SLE sums reads the bins, and keeps them
-- after a later issue and receipt. The p2 reconciliation reads gl_amount and the openings, not SLE sums.
-- ============================================================================================================
SELECT pg_temp.ok((SELECT stock_value FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.l')::date)) = 994.5098,
                  'AL1 RED witness, before the cutover: get_stock_balance_at_date P3 = 994.5098 while the bin holds 994.5099');
SELECT pg_temp.execute(current_setting('f.d')::date, :'cls'::jsonb) AS x0 \gset
SELECT pg_temp.ok((:'x0'::jsonb->>'success')::boolean, 'AL2 the cutover executes', :'x0');
SELECT pg_temp.ok((SELECT count(*) = 1 AND bool_and(actual_qty = 0 AND stock_value_difference = 0.0001 AND stock_value = 994.5099
                                                 AND gl_amount IS NULL AND entry_seq <= (:'x0'::jsonb->>'cutover_seq')::bigint
                                                 AND posting_date = current_setting('f.d')::date)
                   FROM public.stock_ledger_entries WHERE voucher_type = 'Inventory Cutover Alignment'),
                  'AL3 one alignment row (P3): qty 0, svd 0.0001, no GL, historical, dated the cutover date (the history precedes it, P1-2)');
SELECT pg_temp.ok((SELECT c.sle_ids = ARRAY[(SELECT id FROM public.stock_ledger_entries WHERE voucher_type = 'Inventory Cutover Alignment')]
                   FROM wardah_internal.inventory_cutover_rounding_components_216 c WHERE c.kind = 'bin_drift'),
                  'AL4 the bin_drift component is sourced to its alignment row');
CREATE TEMP TABLE t216_consumers AS
SELECT b.product_id, b.warehouse_id, b.stock_value AS bin,
       (SELECT stock_value FROM public.get_stock_balance_at_date(b.product_id, b.warehouse_id, current_setting('f.l')::date)) AS as_of
FROM public.bins b WHERE b.org_id = :'ORG';
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM t216_consumers WHERE COALESCE(as_of, 0) <> COALESCE(bin, 0)),
                  'AL5 after the cutover get_stock_balance_at_date = the bin for every bin (P3 994.5099)',
                  (SELECT string_agg(concat_ws(' ', product_id, bin, as_of), '; ') FROM t216_consumers WHERE COALESCE(as_of, 0) <> COALESCE(bin, 0)));
SELECT pg_temp.ok((SELECT sum(stock_value_difference) FROM public.stock_ledger_entries WHERE org_id = :'ORG')
                  = (SELECT sum(stock_value) FROM public.bins WHERE org_id = :'ORG'),
                  'AL6 the organization''s sum of svd (rpc_subledger_gl_reconciliation''s SLE subledger) = the sum of the bins');
SELECT pg_temp.ok((pg_temp.recon()->>'all_zero')::boolean, 'AL7 the p2 reconciliation is zero right after the cutover', pg_temp.recon()::text);
-- a later full issue and a later receipt, through the 216 writers in p2
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb) AS a1 \gset
SELECT pg_temp.ok((SELECT quantity = 0 AND stock_value = 0 FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.l')::date))
                  AND pg_temp.bin_value(:'P3') = 0 AND (:'a1'::jsonb->>'posted')::boolean,
                  'AL8 after a full delivery: quantity 0 and value 0.0000 (without the alignment: -0.0001 forever)');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":10}]', :'P3')::jsonb) AS a2 \gset
SELECT pg_temp.ok((SELECT stock_value = 30 FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.l')::date))
                  AND pg_temp.bin_value(:'P3') = 30 AND (pg_temp.recon()->>'all_zero')::boolean,
                  'AL9 after a later receipt: 30.0000 = the bin; the p2 reconciliation stays zero');
SELECT pg_temp.ok((SELECT stock_value FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.d')::date - 2)) IS NULL
                  AND (SELECT stock_value FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.d')::date - 1)) = 994.5098,
                  'AL10 before the history nothing; on the history''s day 994.5098 (the alignment is dated the cutover date, not back-dated)');

-- ============================================================================================================
-- C: an order conflict (a pre-214 row written after a 214 row) is not reproduced, by the documents nor the bins.
-- ============================================================================================================
SELECT json_agg(t)::text AS keep FROM t216_results t \gset
ROLLBACK;
BEGIN;
\i acceptance_216_fixtures.sql
INSERT INTO t216_results SELECT * FROM json_populate_recordset(NULL::t216_results, :'keep'::json);
SELECT pg_temp.era('215');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb) AS c1 \gset
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WB', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P5')::jsonb);
SELECT pg_temp.dn(:'WB', format('[{"p":"%s","q":1}]', :'P5')::jsonb) AS c2 \gset
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.report(current_setting('f.d')::date) AS rc \gset
SELECT pg_temp.ok((SELECT count(*) = 2 FROM jsonb_array_elements(:'rc'::jsonb->'replay_order_conflicts'))
                  AND (SELECT d->>'status' = 'not_replayable' FROM jsonb_array_elements(:'rc'::jsonb->'historical_documents') d
                       WHERE d->>'doc_id' = :'c2'::jsonb->>'delivery_id')
                  AND (SELECT jsonb_array_length(b->'outgoing_svd_mismatches') = 1 FROM jsonb_array_elements(:'rc'::jsonb->'bins_drift') b
                       WHERE b->>'product_id' = :'P5')
                  AND (:'rc'::jsonb->'blocking') ? 'CUTOVER_BIN_DRIFT_UNEXPLAINED',
                  'C1 a pre-214 row after a 214 row: both listed as order conflicts; the document is not replayable and the bin '
                  || 'not explained (CUTOVER_BIN_DRIFT_UNEXPLAINED): neither report accepts it',
                  :'rc'::jsonb->>'replay_order_conflicts');

SELECT pg_temp.verdict('ACCEPTANCE_216_HISTORY');
ROLLBACK;
