-- RED step for Migration 216: run on a Fresh DB through 215 ONLY (216 not applied). Every check passes when the defect
-- that 216 fixes is present on 215, so the GREEN suites (history, cutover, writers) are proven to test a real change:
--   R1 the 214 report blocks on the five unconverted writers, and the execution refuses (no p2 is possible);
--   R2 the owner's mixed history on one bin (a pre-214 delivery, then a 214 delivery, both written by the real writers)
--      is CUTOVER_BIN_DRIFT_UNEXPLAINED under inventory_gl_bin_replay_214 (its single arithmetic rejects the pre-214
--      row), although nothing was forged: the reason for the 216 walk that names the writer of each row (D1);
--   R3 the SLE sums diverge from the bin (get_stock_balance_at_date 994.5098 vs bin 994.5099): nothing on 215 aligns
--      them (216 writes the alignment row);
--   R4 an organization forced into p2 on 215: the goods receipt is refused by the 214 SLE trigger (the writer does not
--      take the gate), and so is the delivery.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db through 215> -f acceptance_216_red_on_215.sql
-- Ends with ACCEPTANCE_216_RED_ON_215: ALL PASS (= every defect reproduced), or raises ..._FAIL.
\set ON_ERROR_STOP 1
\set WA '52140214-0000-0000-0000-0000000000f1'
\set P3 '52160216-0000-0000-0000-0000000002f3'
\set ORG '52140214-0000-0000-0000-0000000000a1'
BEGIN;
DO $$ BEGIN
  IF to_regclass('wardah_internal.inventory_doc_postings_216') IS NOT NULL THEN
    RAISE EXCEPTION 'ACCEPTANCE_216_RED_ON_215: 216 is applied on this database; run this step on a database through 215';
  END IF;
END $$;
-- the fixture's 216-only helpers (state hash, refusals) are created but never called here
SET check_function_bodies = off;
\i acceptance_216_fixtures.sql
SET check_function_bodies = on;
CREATE FUNCTION pg_temp.err(p_sql text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v text;
BEGIN
  EXECUTE p_sql;
  RETURN 'ACCEPTED';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v = MESSAGE_TEXT;
  RETURN v;
END
$fn$;

SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb);
SELECT pg_temp.era('215');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":994.0099}]', :'P3')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb);
SELECT pg_temp.post_drafts();
SELECT pg_temp.close_earlier();
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;

SELECT pg_temp.report(current_setting('f.d')::date) AS rep \gset
SELECT pg_temp.ok(:'rep'::jsonb->'blocking' ? 'CUTOVER_WRITERS_NOT_CONVERTED' AND jsonb_array_length(:'rep'::jsonb->'unconverted_writers') = 5
                  AND pg_temp.err(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                                         jsonb_build_array(pg_temp.opening_cls()))) LIKE 'CUTOVER_WRITERS_NOT_CONVERTED%',
                  'R1 RED on 215: five unconverted writers block the report and the execution', :'rep'::jsonb->>'unconverted_writers');
SELECT pg_temp.ok(EXISTS (SELECT 1 FROM jsonb_array_elements(:'rep'::jsonb->'bins_drift') b
                          WHERE b->>'product_id' = :'P3' AND b->>'status' = 'CUTOVER_BIN_DRIFT_UNEXPLAINED'
                            AND (b->>'replay')::numeric = 994.5100 AND (b->>'stock_value')::numeric = 994.5099),
                  'R2 RED on 215: the mixed pre-214/214 history of P3 is unexplained under bin_replay_214 (replay 994.5100 vs 994.5099)',
                  :'rep'::jsonb->>'bins_drift');
SELECT pg_temp.ok((SELECT stock_value FROM public.get_stock_balance_at_date(:'P3', :'WA', current_setting('f.l')::date)) = 994.5098
                  AND pg_temp.bin_value(:'P3') = 994.5099,
                  'R3 RED on 215: get_stock_balance_at_date P3 = 994.5098 while the bin holds 994.5099, nothing aligns them');
-- R4 forced p2 (the 214 execution cannot run; the row is written directly, as the owner, in this rolled-back transaction)
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq)
SELECT :'ORG', current_setting('f.d')::date, max(entry_seq) FROM public.stock_ledger_entries;
SELECT pg_temp.ok(pg_temp.err(format('SELECT pg_temp.grn(%L, %L::jsonb)', :'WA',
                                     format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":1}]', :'P3'))) LIKE '%INVENTORY_GL_GATE_NOT_HELD%'
                  AND pg_temp.err(format('SELECT pg_temp.dn(%L, %L::jsonb)', :'WA', format('[{"p":"%s","q":0.5}]', :'P3'))) LIKE '%INVENTORY_GL_GATE_NOT_HELD%',
                  'R4 RED on 215: in p2 the goods receipt and the delivery are refused (INVENTORY_GL_GATE_NOT_HELD)');

SELECT pg_temp.verdict('ACCEPTANCE_216_RED_ON_215');
ROLLBACK;
