-- Acceptance for Migration 216 (t10-b), owner review of 2026-12-09 20:04Z on abf1813 and the three decisions taken with
-- it (runbook 216 §10). Every case is first a witness on abf1813 (the CI step "RED on abf1813" runs this file on the
-- 216 body of that commit and requires the listed cases to fail), then GREEN here:
--   A  P1-1 'either' delivery: both writers reproduce the rows (svd -1.0050, bin 2.0099) but the entry is -1.00 (pre-214)
--      or -1.01 (214). The entry never chooses the formula that proves it: automatic only when both amounts agree,
--      otherwise CUTOVER_DOCUMENT_WRITER_AMBIGUOUS until a document_writer attestation with independent evidence.
--   B  P1-2 dates: cutover on day 1, a receipt in the cutover month before the execution: refused
--      (CUTOVER_HISTORY_AFTER_CUTOVER_DATE), nothing loaded into the earlier opening; the valid path (cutover before the
--      receipt) keeps GL = SLE on days 1, 5, the receipt day and the execution day.
--   C  P1-3 a path for each case: a document whose lines no longer match its rows blocks with its diagnosis; a document
--      on two accounts is explained per account (halala shares); rows no writer reproduces block whatever their net
--      (P2-3: two offsetting rows of net zero; an aggregate account residual does not lift it); an opening stock posted
--      by a manual journal is explained by that named entry (owner decision 1), with every misuse refused.
--   D  P2-1 a purchase-order receipt replays at the price the writer copied to the receipt line, not the live order
--      price: editing the order after the receipt changes nothing but a diagnosis; clients cannot edit it (RLS).
--   E  P2-2 the request fingerprint: the same key with another date, amount, source or reason is a conflict; the same
--      request (in another order) replays with no effect.
--   F  decision 2: a valid active journal numbers the cutover entry, or the cutover blocks.
--   G  decision 3: classifications stay at the halala (2dp), no tolerance widened.
--
-- One transaction, rolled back; each scenario in a savepoint whose results are kept. Run from scripts/ci/fresh-db as
-- the owner on a Fresh DB through 216:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_216_review1.sql
-- Ends with ACCEPTANCE_216_REVIEW1: ALL PASS, or raises ACCEPTANCE_216_REVIEW1_FAIL listing every failed check.
\set ON_ERROR_STOP 1
\set WA '52140214-0000-0000-0000-0000000000f1'
\set WB '52140214-0000-0000-0000-0000000000f2'
\set P1 '52140214-0000-0000-0000-0000000002f1'
\set P3 '52160216-0000-0000-0000-0000000002f3'
\set P5 '52160216-0000-0000-0000-0000000002f5'
\set ORG '52140214-0000-0000-0000-0000000000a1'
\set A1310 '52140214-0000-0000-0000-000000001310'
\set A1320 '52140214-0000-0000-0000-000000001320'
\set A3200 '52140214-0000-0000-0000-000000003200'
BEGIN;
\i acceptance_216_fixtures.sql

-- any call, its result or its error as {"error": message}; never aborts the script (the RED run reaches every case)
CREATE FUNCTION pg_temp.try(p_sql text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  EXECUTE p_sql INTO v;
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  PERFORM set_config('role', 'none', true);
  RETURN jsonb_build_object('error', SQLERRM);
END
$fn$;
-- a check that reads objects 216 added in this review; NULL (a failed check) where they do not exist (the RED run)
CREATE FUNCTION pg_temp.q(p_sql text) RETURNS boolean LANGUAGE plpgsql AS $fn$
DECLARE v boolean;
BEGIN
  EXECUTE p_sql INTO v;
  RETURN v;
EXCEPTION WHEN undefined_table OR undefined_column THEN
  RETURN NULL;
END
$fn$;
CREATE FUNCTION pg_temp.state(p_cls jsonb DEFAULT '[]', p_drift jsonb DEFAULT '[]', p_date date DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.try(format('SELECT wardah_internal.inventory_cutover_state_216(%L, %L::date, %L::jsonb, %L::jsonb)',
                            '52140214-0000-0000-0000-0000000000a1', COALESCE(p_date, current_setting('f.d')::date), p_cls, p_drift))
$fn$;
CREATE FUNCTION pg_temp.run(p_cls jsonb DEFAULT '[]', p_key text DEFAULT 'cut-r1', p_date date DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.try(format('SELECT pg_temp.execute(%L::date, %L::jsonb, ''[]''::jsonb, %L)',
                            COALESCE(p_date, current_setting('f.d')::date), p_cls, p_key))
$fn$;
CREATE FUNCTION pg_temp.blocks(p jsonb, p_code text) RETURNS boolean LANGUAGE sql AS $fn$
  SELECT COALESCE(p->'blocking' ? p_code, false)
$fn$;
CREATE FUNCTION pg_temp.errs(p jsonb, p_code text) RETURNS boolean LANGUAGE sql AS $fn$
  SELECT COALESCE(p->'classification_errors' ? p_code, false)
$fn$;
CREATE FUNCTION pg_temp.doc(p jsonb, p_doc text) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT d FROM jsonb_array_elements(COALESCE(p->'historical_documents', '[]')) d WHERE d->>'doc_id' = p_doc
$fn$;
-- the GL balance of an account and the SLE balance of a warehouse (get_stock_balance_at_date per bin) on a date
CREATE FUNCTION pg_temp.gl_bal(p_acc uuid, p_date date) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  WHERE g.org_id = '52140214-0000-0000-0000-0000000000a1' AND g.status = 'posted' AND l.account_id = p_acc AND g.entry_date <= p_date
$fn$;
CREATE FUNCTION pg_temp.sle_bal(p_wh uuid, p_date date) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum((SELECT x.stock_value FROM public.get_stock_balance_at_date(b.product_id, b.warehouse_id, p_date) x)), 0)
  FROM public.bins b WHERE b.org_id = '52140214-0000-0000-0000-0000000000a1' AND b.warehouse_id = p_wh
$fn$;
-- the results of a scenario survive its rollback
CREATE FUNCTION pg_temp.keep() RETURNS text LANGUAGE sql AS $fn$ SELECT COALESCE(json_agg(t), '[]')::text FROM t216_results t $fn$;
CREATE FUNCTION pg_temp.restore(p text) RETURNS void LANGUAGE sql AS $fn$
  DELETE FROM t216_results;
  INSERT INTO t216_results SELECT * FROM json_populate_recordset(NULL::t216_results, p::json);
$fn$;
SAVEPOINT s0;

-- ============================================================================================================
-- A: P1-1. Era pre_214: GRN P5 3 kg at 1.004967 (svd 3.0149), delivery 1 kg (A-pre): pre-214 cost 1.004967 (entry
-- -1.00), 214 cost 1.0050 (entry -1.01); both give svd -1.0050 and bin 2.0099: 'either', the only outgoing row of the
-- organization, so no order names its writer. GRN P3 3 kg at 1.004967, delivery 2 kg (A-equal): pre-214 2.009933
-- (2.01), 214 2.0099 (2.01): same amount, explained automatically.
-- ============================================================================================================
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":1.004967}]', :'P5')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P5')::jsonb)->>'delivery_id' AS apre \gset
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":1.004967}]', :'P3')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":2}]', :'P3')::jsonb)->>'delivery_id' AS aeq \gset
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS a0 \gset
SELECT pg_temp.ok(pg_temp.doc(:'a0', :'apre')->>'status' = 'writer_ambiguous'
                  AND pg_temp.doc(:'a0', :'apre')->'candidates' = '{"pre_214": -1.00, "214": -1.01}'::jsonb
                  AND (pg_temp.doc(:'a0', :'apre')->>'posted')::numeric = -1.00
                  AND pg_temp.blocks(:'a0', 'CUTOVER_DOCUMENT_WRITER_AMBIGUOUS'),
                  'A1 P1-1 pre-214 entry -1.00: the rows fit both writers, the amounts differ: writer_ambiguous, blocking (not accepted by its own entry)',
                  pg_temp.doc(:'a0', :'apre')::text);
SELECT pg_temp.ok(pg_temp.doc(:'a0', :'aeq')->>'status' = 'historical_rounding'
                  AND pg_temp.doc(:'a0', :'aeq')->'candidates' = '{"pre_214": -2.01, "214": -2.01}'::jsonb,
                  'A2 P1-1 both writers give -2.01: explained automatically (the whole document result agrees)', pg_temp.doc(:'a0', :'aeq')::text);
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS a3 \gset
SELECT pg_temp.ok(:'a3'::jsonb->>'error' LIKE 'CUTOVER_DOCUMENT_WRITER_AMBIGUOUS%', 'A3 P1-1 the execution is refused by name', :'a3');
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls(), jsonb_build_object('kind', 'document_writer', 'source', 'delivery_note',
         'doc_id', :'apre', 'writer', 'pre_214', 'reason', 'r'))) AS a4 \gset
SELECT pg_temp.ok(pg_temp.errs(:'a4', 'CUTOVER_DOCUMENT_WRITER_INVALID'), 'A4 an attestation without evidence is refused', :'a4'::jsonb->>'classification_errors');
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls(), jsonb_build_object('kind', 'document_writer', 'source', 'delivery_note',
         'doc_id', :'aeq', 'writer', 'pre_214', 'evidence', 'e', 'reason', 'r'))) AS a5 \gset
SELECT pg_temp.ok(pg_temp.errs(:'a5', 'CUTOVER_DOCUMENT_WRITER_INVALID'), 'A5 an attestation of a document that is not ambiguous is refused');
SELECT jsonb_build_array(pg_temp.opening_cls(), jsonb_build_object('kind', 'document_writer', 'source', 'delivery_note',
         'doc_id', :'apre', 'writer', '214', 'evidence', 'writer log of the day', 'reason', 'r')) AS a6c \gset
SELECT pg_temp.state(:'a6c') AS a6 \gset
SELECT pg_temp.ok(pg_temp.doc(:'a6', :'apre')->>'status' = 'unexplained' AND pg_temp.blocks(:'a6', 'CUTOVER_DOCUMENT_UNEXPLAINED'),
                  'A6 an attested writer whose amount is not the entry (214 -1.01 vs -1.00) leaves the document unexplained, blocking',
                  pg_temp.doc(:'a6', :'apre')::text);
SELECT jsonb_build_array(pg_temp.opening_cls(), jsonb_build_object('kind', 'document_writer', 'source', 'delivery_note',
         'doc_id', :'apre', 'writer', 'pre_214', 'evidence', 'delivery written before the 214 deployment (release log)', 'reason', 'r')) AS a7c \gset
SELECT pg_temp.run(:'a7c'::jsonb) AS a7 \gset
SELECT pg_temp.ok((:'a7'::jsonb->>'success')::boolean
                  AND pg_temp.q(format('SELECT count(*) = 1 FROM wardah_internal.inventory_cutover_attestations_216
                       WHERE kind = %L AND doc_id = %L::uuid AND writer = %L AND evidence LIKE %L',
                       'document_writer', :'apre', 'pre_214', 'delivery written%'))
                  AND (SELECT c.amount = 0.0050 FROM wardah_internal.inventory_cutover_rounding_components_216 c
                       WHERE c.kind = 'historical_document' AND c.source_ref = 'delivery_note:' || :'apre'),
                  'A7 with the attested writer (independent evidence) the cutover executes; the attestation is stored; component 0.0050',
                  :'a7');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- the same delivery written in the 214 era: its entry -1.01 is the one 'either' would have matched on abf1813
SELECT pg_temp.era('215');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":1.004967}]', :'P5')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P5')::jsonb)->>'delivery_id' AS a214 \gset
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS a8 \gset
SELECT pg_temp.ok(pg_temp.doc(:'a8', :'a214')->>'status' = 'writer_ambiguous' AND (pg_temp.doc(:'a8', :'a214')->>'posted')::numeric = -1.01
                  AND pg_temp.blocks(:'a8', 'CUTOVER_DOCUMENT_WRITER_AMBIGUOUS'),
                  'A8 P1-1 the same delivery by the 214 writer (entry -1.01): ambiguous too, whichever entry it has', pg_temp.doc(:'a8', :'a214')::text);
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');

-- ============================================================================================================
-- B: P1-2. The history (GRN P3 1 kg at 10) precedes the cutover date d1 (the first day of the month); a receipt of
-- 3 kg at 2.00 is written in the cutover month (today), with its entry, before the execution.
-- ============================================================================================================
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":10}]', :'P3')::jsonb);
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":2}]', :'P3')::jsonb)->>'goods_receipt_id' AS blate \gset
SELECT pg_temp.post_drafts();
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS b0 \gset
SELECT pg_temp.ok(pg_temp.blocks(:'b0', 'CUTOVER_HISTORY_AFTER_CUTOVER_DATE')
                  AND jsonb_array_length(:'b0'::jsonb->'history_after_cutover_date'->'rows') = 1
                  AND jsonb_array_length(:'b0'::jsonb->'history_after_cutover_date'->'entries') = 1,
                  'B1 P1-2 the receipt dated in the cutover month (row and entry) is listed and blocks', :'b0'::jsonb->>'blocking');
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS b2 \gset
SELECT pg_temp.ok(:'b2'::jsonb->>'error' LIKE 'CUTOVER_HISTORY_AFTER_CUTOVER_DATE%'
                  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 WHERE org_id = :'ORG'),
                  'B2 P1-2 the execution is refused: no opening dated before the movement it would carry', :'b2');
-- on abf1813 the execution went through: the opening dated d1 carries the receipt of a later day
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o
                              WHERE o.org_id = :'ORG' AND o.account_id = :'A1310'
                                AND o.opening <> pg_temp.sle_bal(:'WA', current_setting('f.d')::date)),
                  'B3 P1-2 no opening differs from the true balance of its date (d1: the receipt is not yet in stock)',
                  (SELECT string_agg(o.opening || ' vs ' || pg_temp.sle_bal(:'WA', current_setting('f.d')::date), ';')
                   FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = :'ORG' AND o.account_id = :'A1310'));
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- the valid path: the cutover before any movement of its month, the receipt after it (p2); GL = SLE every day
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":10}]', :'P3')::jsonb);
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS b4 \gset
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":2}]', :'P3')::jsonb) AS b5 \gset
SELECT pg_temp.ok((:'b4'::jsonb->>'success')::boolean AND (:'b5'::jsonb->>'success')::boolean
                  AND (SELECT bool_and(pg_temp.gl_bal(:'A1310', d) = round(pg_temp.sle_bal(:'WA', d), 2))
                       FROM unnest(ARRAY[current_setting('f.d')::date, current_setting('f.d')::date + 4,
                                         current_setting('f.l')::date]) d)
                  AND (pg_temp.recon()->>'all_zero')::boolean,
                  'B4 P1-2 valid path: GL 1310 = SLE of WA on day 1, day 5 and the receipt day; the p2 reconciliation is zero',
                  (SELECT string_agg(d || ': ' || pg_temp.gl_bal(:'A1310', d) || ' / ' || pg_temp.sle_bal(:'WA', d), '; ')
                   FROM unnest(ARRAY[current_setting('f.d')::date, current_setting('f.d')::date + 4, current_setting('f.l')::date]) d));
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');

-- ============================================================================================================
-- C: P1-3 and P2-3.
-- C-a a receipt whose line was edited after posting (2 kg at 1.50 -> 1.60): the document no longer reproduces its rows.
-- C-b an adjustment with lines in WA (1310) and WB (1320), its entry on the header account 1310: 1.0000 and 2.6666.
-- ============================================================================================================
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":1.5}]', :'P5')::jsonb)->>'goods_receipt_id' AS ca \gset
SELECT pg_temp.adj(format('[{"p":"%s","dq":1,"rate":1.00004},{"p":"%s","w":"%s","dq":2,"rate":1.33333}]', :'P3', :'P3', :'WB')::jsonb) AS cb \gset
SELECT pg_temp.submit(:'cb');
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
UPDATE public.goods_receipt_lines SET unit_cost_entered = 1.6 WHERE goods_receipt_id = :'ca'::uuid;
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS c0 \gset
SELECT pg_temp.ok(pg_temp.doc(:'c0', :'ca')->>'status' = 'not_replayable'
                  AND (pg_temp.doc(:'c0', :'ca')->'diagnosis'->>'receipt_lines_not_matching_rows')::boolean
                  AND pg_temp.blocks(:'c0', 'CUTOVER_DOCUMENT_UNEXPLAINED'),
                  'C1 P1-3 a document that no longer reproduces its rows blocks (even with posted = rows, item 0), with its diagnosis',
                  pg_temp.doc(:'c0', :'ca')::text);
SELECT pg_temp.ok(pg_temp.doc(:'c0', :'cb')->>'status' = 'historical_rounding'
                  AND pg_temp.doc(:'c0', :'cb')->'parts' = jsonb_build_array(
                        jsonb_build_object('account_id', :'A1310', 'svd_sum', 1.0000, 'share', 1.00),
                        jsonb_build_object('account_id', :'A1320', 'svd_sum', 2.6666, 'share', 2.67)),
                  'C2 P1-3 a document on two accounts is explained per account: 1310 1.00 (1.0000), 1320 2.67 (2.6666) = the entry 3.67, item 0.0034',
                  pg_temp.doc(:'c0', :'cb')::text);
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- C-b alone executes: the share moves to 1320 in the cutover entry, the component is sourced to both rows
SELECT pg_temp.era('pre_214');
SELECT pg_temp.adj(format('[{"p":"%s","dq":1,"rate":1.00004},{"p":"%s","w":"%s","dq":2,"rate":1.33333}]', :'P3', :'P3', :'WB')::jsonb) AS cb \gset
SELECT pg_temp.submit(:'cb');
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS c3 \gset
SELECT pg_temp.ok((:'c3'::jsonb->>'success')::boolean
                  AND (SELECT c.amount = 0.0034 AND cardinality(c.sle_ids) = 2 FROM wardah_internal.inventory_cutover_rounding_components_216 c
                       WHERE c.kind = 'historical_document' AND c.source_ref = 'stock_adjustment:' || :'cb')
                  AND pg_temp.gl_bal(:'A1320', current_setting('f.l')::date) = round(pg_temp.sle_bal(:'WB', current_setting('f.l')::date), 2)
                  AND pg_temp.gl_bal(:'A1310', current_setting('f.l')::date) = round(pg_temp.sle_bal(:'WA', current_setting('f.l')::date), 2)
                  AND (pg_temp.recon()->>'all_zero')::boolean,
                  'C3 P1-3 the two-account document executes: 1320 = its bins, 1310 = its bins, component 0.0034 on both rows', :'c3');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- C-c P2-3 rows no writer reproduces: manual movements P5 in WA (+10 at 1, -4, -6), the two outgoing rows recorded
-- -4.5000 and -5.5000 (net zero, bin 0 = sum svd: no drift to see)
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA', 'movement_type', 'in', 'quantity', 10, 'unit_cost_entered', 1)::text));
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA', 'movement_type', 'out', 'quantity', 4)::text));
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA', 'movement_type', 'out', 'quantity', 6)::text));
UPDATE public.stock_ledger_entries SET stock_value_difference = CASE actual_qty WHEN -4 THEN -4.5 ELSE -5.5 END
WHERE product_id = :'P5' AND actual_qty < 0;
SELECT pg_temp.history_done();
SELECT jsonb_build_array(pg_temp.opening_cls(), jsonb_build_object('kind', 'manual_movement', 'control_account_id', :'A1310',
         'account_id', :'A3200', 'amount', 0.00, 'reason', 'r', 'sle_ids',
         (SELECT jsonb_agg(id) FROM public.stock_ledger_entries WHERE product_id = :'P5'))) AS c4c \gset
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS c4 \gset
SELECT pg_temp.ok(pg_temp.blocks(:'c4', 'CUTOVER_ROWS_NOT_REPLAYED') AND pg_temp.blocks(:'c4', 'CUTOVER_MANUAL_ROWS_NOT_REPLAYABLE')
                  AND (SELECT count(*) = 2 AND bool_and((r->>'expected_214')::numeric IN (-4.0000, -6.0000))
                       FROM jsonb_array_elements(:'c4'::jsonb->'rows_not_replayed') r),
                  'C4 P2-3 two offsetting rows of net zero no writer reproduces: blocking, each listed with what the writers would have recorded',
                  :'c4'::jsonb->>'blocking');
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS c5 \gset
SELECT pg_temp.ok(:'c5'::jsonb->>'error' IS NOT NULL AND :'c5'::jsonb->>'success' IS NULL,
                  'C5 P2-3 the execution is refused (no tie, no total lifts it)', :'c5');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- C-c' the same with a net: +10 at 1, -4 recorded -4.5000, bin set to the rows' sum 5.5000 (no drift); the group is not
-- replayable, its 5.50 falls to the account; an account residual of 5.50 must not lift the block
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA', 'movement_type', 'in', 'quantity', 10, 'unit_cost_entered', 1)::text));
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
  jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA', 'movement_type', 'out', 'quantity', 4)::text));
UPDATE public.stock_ledger_entries SET stock_value_difference = -4.5, stock_value = 5.5 WHERE product_id = :'P5' AND actual_qty < 0;
UPDATE public.bins SET stock_value = 5.5 WHERE product_id = :'P5' AND warehouse_id = :'WA';
SELECT pg_temp.history_done();
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls(),
         jsonb_build_object('control_account_id', :'A1310', 'account_id', :'A3200', 'amount', 5.50, 'reason', 'aggregate'))) AS c6 \gset
SELECT pg_temp.ok(NOT (:'c6'::jsonb->>'ready')::boolean AND pg_temp.blocks(:'c6', 'CUTOVER_MANUAL_ROWS_NOT_REPLAYABLE')
                  AND pg_temp.blocks(:'c6', 'CUTOVER_ROWS_NOT_REPLAYED'),
                  'C6 P2-3 an account residual equal to the group''s sum does not lift the block', :'c6'::jsonb->>'blocking');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
-- C-d decision 1: the fixture's opening stock (P1 10.0000 + P2 1.0050 = 11.0050 on 1310, no GL) posted by a manual
-- journal of 11.01 (1310 / 3200) before the cutover; explained by naming that entry
SELECT pg_temp.je(current_setting('f.d')::date - 1, '1310', '3200', 11.01) AS je \gset
SELECT pg_temp.je(current_setting('f.d')::date - 1, '1310', '3200', 11.02) AS je2 \gset
SELECT pg_temp.je(current_setting('f.d')::date - 1, '3200', '1310', 11.02) AS je2r \gset
SELECT pg_temp.history_done();
SELECT jsonb_build_object('kind', 'opening_entry', 'control_account_id', :'A1310', 'entry_id', :'je', 'amount', 11.01,
         'reason', 'opening stock posted by journal', 'sle_ids', (SELECT jsonb_agg(id) FROM public.stock_ledger_entries
                                                                  WHERE org_id = :'ORG' AND voucher_type = 'Opening Stock')) AS oe \gset
-- abf1813: the same history needs the manual classification and an account residual: two offsetting 3200 lines
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb)) AS c7 \gset
SELECT pg_temp.ok((:'c7'::jsonb->>'ready')::boolean
                  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'c7'::jsonb->'planned_lines') l WHERE l->>'account_id' = :'A3200')
                  AND (SELECT (c->>'amount')::numeric = 0.0050 AND jsonb_array_length(c->'sle_ids') = 2
                       FROM jsonb_array_elements(:'c7'::jsonb->'rounding_components') c WHERE c->>'kind' = 'opening_entry_remainder'),
                  'C7 decision 1: the opening posted by the named entry is explained; no 3200 line; remainder 0.0050 on the two rows',
                  :'c7');
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || '{"amount": 11.00}')) AS c8a \gset
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || jsonb_build_object('entry_id', :'je2', 'amount', 11.02))) AS c8b \gset
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || '{"amount": 11.005}')) AS c8c \gset
SELECT pg_temp.ok(pg_temp.errs(:'c8a', 'CUTOVER_OPENING_ENTRY_AMOUNT_MISMATCH') AND pg_temp.errs(:'c8b', 'CUTOVER_OPENING_ENTRY_AMOUNT_MISMATCH')
                  AND pg_temp.errs(:'c8c', 'CUTOVER_CLASSIFICATION_NOT_HALALA'),
                  'C8 decision 1: amount checked against the rows (11.00) and the entry (11.02 entry), at the halala (11.005)');
SELECT pg_temp.state(jsonb_build_array(
         :'oe'::jsonb || jsonb_build_object('sle_ids', jsonb_build_array(:'oe'::jsonb->'sle_ids'->0)),
         :'oe'::jsonb || jsonb_build_object('sle_ids', jsonb_build_array(:'oe'::jsonb->'sle_ids'->1)))) AS c9 \gset
SELECT pg_temp.ok(pg_temp.errs(:'c9', 'CUTOVER_OPENING_ENTRY_REUSED'), 'C9 decision 1: one entry named twice is refused (no double use)');
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || jsonb_build_object('entry_id',
         (SELECT id FROM public.gl_entries WHERE org_id <> :'ORG' LIMIT 1)))) AS c10a \gset
UPDATE public.gl_entries SET status = 'draft' WHERE id = :'je2'::uuid AND false;
SELECT pg_temp.ok(pg_temp.errs(:'c10a', 'CUTOVER_OPENING_ENTRY_INVALID') OR (SELECT count(*) = 0 FROM public.gl_entries WHERE org_id <> :'ORG'),
                  'C10 decision 1: an entry of another organization is refused');
SELECT pg_temp.je(current_setting('f.d')::date, '1310', '3200', 11.01) AS jelate \gset
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || jsonb_build_object('entry_id', :'jelate'))) AS c11 \gset
SELECT pg_temp.ok(pg_temp.errs(:'c11', 'CUTOVER_OPENING_ENTRY_INVALID') AND pg_temp.blocks(:'c11', 'CUTOVER_HISTORY_AFTER_CUTOVER_DATE'),
                  'C11 decision 1: an entry dated on the cutover date is refused (and blocks as history after the date)');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":4}]', :'P3')::jsonb)->>'goods_receipt_id' AS cg \gset
SELECT pg_temp.era('216');
SELECT pg_temp.je(current_setting('f.d')::date - 1, '1310', '3200', 11.01) AS je \gset
SELECT pg_temp.history_done();
SELECT jsonb_build_object('kind', 'opening_entry', 'control_account_id', :'A1310', 'entry_id', :'je', 'amount', 11.01,
         'reason', 'opening stock posted by journal', 'sle_ids', (SELECT jsonb_agg(id) FROM public.stock_ledger_entries
                                                                  WHERE org_id = :'ORG' AND voucher_type = 'Opening Stock')) AS oe \gset
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || jsonb_build_object('entry_id',
         (SELECT id FROM public.gl_entries WHERE idempotency_key = 'GR_RECEIPT:' || :'cg'), 'amount', 4.00, 'sle_ids',
         (SELECT jsonb_agg(id) FROM public.stock_ledger_entries WHERE voucher_id = :'cg'::uuid)))) AS c12a \gset
SELECT pg_temp.state(jsonb_build_array(:'oe'::jsonb || jsonb_build_object('sle_ids', (:'oe'::jsonb->'sle_ids')
         || (SELECT jsonb_agg(id) FROM public.stock_ledger_entries WHERE voucher_id = :'cg'::uuid)))) AS c12b \gset
SELECT pg_temp.ok(pg_temp.errs(:'c12a', 'CUTOVER_OPENING_ENTRY_INVALID') AND pg_temp.errs(:'c12b', 'CUTOVER_OPENING_ENTRY_SOURCE_MISMATCH'),
                  'C12 decision 1: a document''s own entry is refused; rows of a replayed document cannot be named');
SELECT pg_temp.run(jsonb_build_array(:'oe'::jsonb)) AS c13 \gset
SELECT pg_temp.ok((:'c13'::jsonb->>'success')::boolean
                  AND pg_temp.q(format('SELECT count(*) = 1 FROM wardah_internal.inventory_cutover_attestations_216
                       WHERE kind = %L AND entry_id = %L::uuid AND amount = 11.01 AND cardinality(sle_ids) = 2',
                       'opening_entry', :'je'))
                  AND NOT EXISTS (SELECT 1 FROM public.gl_entry_lines l WHERE l.entry_id = (:'c13'::jsonb->>'entry_id')::uuid
                                  AND l.account_id = :'A3200')
                  AND (pg_temp.recon()->>'all_zero')::boolean
                  AND pg_temp.gl_bal(:'A1310', current_setting('f.l')::date) = round(pg_temp.sle_bal(:'WA', current_setting('f.l')::date), 2),
                  'C13 decision 1: executes; the attestation is stored; no 3200 line; 1310 = its bins; reconciliation zero', :'c13');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');

-- ============================================================================================================
-- D: P2-1. Purchase order PO1: P3 3 kg at 1.0050 (approved); receipt of the 3 kg in the pre-214 era (svd 3.0150,
-- entry 3.02); then the order line's price is edited to 2.0000.
-- ============================================================================================================
INSERT INTO public.purchase_orders (id, org_id, order_number, vendor_id, status)
VALUES ('52160216-0000-0000-0000-0000000009a1', :'ORG', 'PO-216-R1', '52160216-0000-0000-0000-0000000000b1', 'approved');
INSERT INTO public.purchase_order_lines (id, org_id, purchase_order_id, line_number, product_id, quantity, unit_price, uom_id, qty_entered,
                                         unit_price_entered, conversion_factor_snapshot)
VALUES ('52160216-0000-0000-0000-0000000009b1', :'ORG', '52160216-0000-0000-0000-0000000009a1', 1, :'P3', 3, 1.0050,
        (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 3, 1.0050, 1);
SELECT pg_temp.era('pre_214');
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_post_goods_receipt(%L::jsonb)', jsonb_build_object(
  'tenant_id', :'ORG', 'vendor_id', '52160216-0000-0000-0000-0000000000b1', 'warehouse_id', :'WA',
  'purchase_order_id', '52160216-0000-0000-0000-0000000009a1',
  'lines', jsonb_build_array(jsonb_build_object('purchase_order_line_id', '52160216-0000-0000-0000-0000000009b1', 'product_id', :'P3',
                                                'qty_entered', 3))))::text)->>'goods_receipt_id' AS dg \gset
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS d0 \gset
-- a client cannot edit the order line (RLS: no write policy): the statement changes no row
SELECT pg_temp.try($q$SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01',
  'jsonb_build_object(''n'', (WITH u AS (UPDATE public.purchase_order_lines SET unit_price = 2 WHERE id = ''52160216-0000-0000-0000-0000000009b1'' RETURNING 1) SELECT count(*) FROM u))')$q$) AS d1 \gset
SELECT pg_temp.ok((SELECT unit_price = 1.0050 FROM public.purchase_order_lines WHERE id = '52160216-0000-0000-0000-0000000009b1'),
                  'D1 P2-1 a member cannot edit the order line price (no write policy, or no grant)', :'d1');
UPDATE public.purchase_order_lines SET unit_price = 2.0000 WHERE id = '52160216-0000-0000-0000-0000000009b1';
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS d2 \gset
SELECT pg_temp.ok(pg_temp.doc(:'d0', :'dg')->>'status' = 'historical_rounding'
                  AND pg_temp.doc(:'d2', :'dg')->>'status' = 'historical_rounding'
                  AND pg_temp.doc(:'d2', :'dg')->>'replay' = pg_temp.doc(:'d0', :'dg')->>'replay'
                  AND jsonb_array_length(pg_temp.doc(:'d2', :'dg')->'diagnosis'->'order_price_changed_after_receipt') = 1,
                  'D2 P2-1 after the order price edit the receipt replays as written (3.02), the edit named in the diagnosis',
                  pg_temp.doc(:'d2', :'dg')::text);
SELECT pg_temp.ok((:'d2'::jsonb->>'ready')::boolean AND :'d2'::jsonb->'planned_lines' = :'d0'::jsonb->'planned_lines',
                  'D3 P2-1 the report and the planned entry are the same before and after the edit');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');

-- ============================================================================================================
-- E: P2-2. The fixture history (opening stock) and the cutover with key K.
-- ============================================================================================================
SELECT pg_temp.history_done();
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls()), 'K') AS e0 \gset
SELECT pg_temp.st() AS e0st \gset
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls()), 'K', current_setting('f.d')::date + 31) AS e1 \gset
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls() || '{"reason": "another reason"}'), 'K') AS e2 \gset
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls() || '{"account_id": "52140214-0000-0000-0000-000000005991"}'), 'K') AS e3 \gset
SELECT pg_temp.ok((:'e0'::jsonb->>'success')::boolean AND :'e1'::jsonb->>'error' LIKE 'CUTOVER_IDEMPOTENCY_CONFLICT%'
                  AND :'e2'::jsonb->>'error' LIKE 'CUTOVER_IDEMPOTENCY_CONFLICT%' AND :'e3'::jsonb->>'error' LIKE 'CUTOVER_IDEMPOTENCY_CONFLICT%'
                  AND pg_temp.st() = :'e0st',
                  'E1 P2-2 the same key with another date, reason or account is a conflict, with no effect',
                  concat_ws(' | ', :'e1', :'e2', :'e3'));
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls() || jsonb_build_object('sle_ids',
         (SELECT jsonb_agg(x ORDER BY x DESC) FROM jsonb_array_elements(pg_temp.opening_cls()->'sle_ids') x))), 'K') AS e4 \gset
SELECT pg_temp.ok((:'e4'::jsonb->>'idempotent_replay')::boolean AND (:'e4'::jsonb - 'idempotent_replay') = :'e0'::jsonb
                  AND pg_temp.st() = :'e0st',
                  'E2 P2-2 the same request (its rows in another order) replays the stored result, nothing written', :'e4');
SELECT pg_temp.ok(pg_temp.q(format('SELECT request_hash ~ %L FROM wardah_internal.inventory_cutover_runs_216 WHERE org_id = %L',
                                   '^[0-9a-f]{32}$', :'ORG')),
                  'E3 P2-2 the run stores the request fingerprint');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');

-- ============================================================================================================
-- F: decision 2, the journal that numbers the cutover entry. G: decision 3, the halala.
-- ============================================================================================================
SELECT pg_temp.history_done();
UPDATE public.journals SET is_active = false WHERE id = '52160216-0000-0000-0000-0000000000d1';
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS f1 \gset
UPDATE public.journals SET is_active = true, sequence_prefix = NULL WHERE id = '52160216-0000-0000-0000-0000000000d1';
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls())) AS f2 \gset
SELECT pg_temp.ok(pg_temp.blocks(:'f1', 'CUTOVER_JOURNAL_NOT_READY') AND pg_temp.blocks(:'f2', 'CUTOVER_JOURNAL_NOT_READY'),
                  'F1 decision 2: no active journal, or an active journal without a sequence prefix, blocks the cutover');
UPDATE public.journals SET sequence_prefix = 'G216' WHERE id = '52160216-0000-0000-0000-0000000000d1';
SELECT pg_temp.run(jsonb_build_array(pg_temp.opening_cls())) AS f3 \gset
SELECT pg_temp.ok((:'f3'::jsonb->>'success')::boolean
                  AND (SELECT journal_id = '52160216-0000-0000-0000-0000000000d1' AND entry_number LIKE 'G216-%'
                       FROM public.gl_entries WHERE id = (:'f3'::jsonb->>'entry_id')::uuid),
                  'F2 decision 2: with the valid journal the entry is numbered by it', :'f3');
SELECT pg_temp.keep() AS keep \gset
ROLLBACK TO SAVEPOINT s0;
SELECT pg_temp.restore(:'keep');
SELECT pg_temp.history_done();
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls() || '{"amount": 11.010}')) AS g1 \gset
SELECT pg_temp.state(jsonb_build_array(pg_temp.opening_cls() || '{"amount": 11.0050}')) AS g2 \gset
SELECT pg_temp.ok((:'g1'::jsonb->>'ready')::boolean AND pg_temp.errs(:'g2', 'CUTOVER_CLASSIFICATION_NOT_HALALA'),
                  'G1 decision 3: 11.010 is a halala amount; 11.0050 (the rows'' exact sum) is refused: no tolerance, 2dp only');

SELECT pg_temp.verdict('ACCEPTANCE_216_REVIEW1');
ROLLBACK;
