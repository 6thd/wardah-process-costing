-- Acceptance for Migration 216 (t10-b), part 3: the five stock writers (design §3; owner decisions b1-b4 and review 1):
--   N  mode none: each writer gives exactly what the 215 body gives (SLE rows, bins, journals) — b2;
--   W  p2: one posted entry per document by its own poster, the counter rounded once (GRNI round2 of the exact
--      amount; COGS = minus inventory; adjustment increase round2 exact, decrease = minus inventory, no netting), the
--      p2 cancellation = the exact negative, the register (ALL_LINES_ZERO included), the replays, the refusals, and the
--      p2 reconciliation zero after every document.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 216:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_216_writers.sql
-- Ends with ACCEPTANCE_216_WRITERS: ALL PASS, or raises ACCEPTANCE_216_WRITERS_FAIL listing every failed check.
\set ON_ERROR_STOP 1
\set WA '52140214-0000-0000-0000-0000000000f1'
\set P3 '52160216-0000-0000-0000-0000000002f3'
\set P5 '52160216-0000-0000-0000-0000000002f5'
\set ORG '52140214-0000-0000-0000-0000000000a1'
BEGIN;
\i acceptance_216_fixtures.sql

-- History: H1 (pre-214) GRN P3 2 kg at 995.00995 with a key, delivery 1 kg; GRN P5 3 kg at 3.33; (215) adjustment
-- decrease P5 0.5 kg, submitted (the pre-cutover adjustment of W7/W8).
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb, NULL, 'h-grn-1') AS h1 \gset
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb);
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":3.33}]', :'P5')::jsonb);
SELECT pg_temp.era('215');
SELECT pg_temp.adj(format('[{"p":"%s","dq":-0.5}]', :'P5')::jsonb) AS hadj \gset
SELECT pg_temp.submit(:'hadj');
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();

-- ============================================================================================================
-- N: mode none (no cutover yet). Each scenario runs twice in a rolled-back subtransaction, once with the 215 bodies
-- and once with the 216 bodies; the signature (new SLE rows, bins, new journal lines, statuses; no ids, no numbers)
-- must be identical, and nothing may reach the 216 register.
-- ============================================================================================================
CREATE FUNCTION pg_temp.none_sig(p_era text, p_case text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE
  v_sle uuid[] := ARRAY(SELECT id FROM public.stock_ledger_entries);
  v_je uuid[] := ARRAY(SELECT id FROM public.gl_entries);
  v_a uuid;
  v_sig text;
BEGIN
  BEGIN
    PERFORM pg_temp.era(p_era);
    CASE p_case
      WHEN 'grn' THEN PERFORM pg_temp.grn('52140214-0000-0000-0000-0000000000f1',
        '[{"product_id":"52160216-0000-0000-0000-0000000002f3","qty_entered":3,"unit_cost_entered":1.00333}]');
      WHEN 'dn' THEN PERFORM pg_temp.dn('52140214-0000-0000-0000-0000000000f1', '[{"p":"52160216-0000-0000-0000-0000000002f3","q":0.3}]');
      WHEN 'adj' THEN
        v_a := pg_temp.adj('[{"p":"52160216-0000-0000-0000-0000000002f5","dq":1,"rate":1.005},{"p":"52160216-0000-0000-0000-0000000002f3","dq":-0.25}]');
        PERFORM pg_temp.submit(v_a);
        PERFORM pg_temp.cancel(v_a);
      WHEN 'manual' THEN PERFORM pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_manual_stock_movement_v2(%L::jsonb)',
        jsonb_build_object('product_id', '52160216-0000-0000-0000-0000000002f5', 'warehouse_id', '52140214-0000-0000-0000-0000000000f1',
                           'movement_type', 'in', 'quantity', 1, 'unit_cost_entered', 2.00005)::text));
    END CASE;
    v_sig := concat_ws(' | ',
      (SELECT string_agg(concat_ws(',', voucher_type, product_id, actual_qty, stock_value_difference, stock_value, gl_amount, gl_account_id), ';'
                         ORDER BY voucher_type, product_id, actual_qty, stock_value_difference)
       FROM public.stock_ledger_entries WHERE NOT (id = ANY (v_sle))),
      (SELECT string_agg(concat_ws(',', product_id, warehouse_id, actual_qty, stock_value), ';' ORDER BY product_id, warehouse_id) FROM public.bins),
      (SELECT string_agg(concat_ws(',', e.status, e.entry_date, e.total_debit, l.account_id, l.debit, l.credit), ';'
                         ORDER BY e.total_debit, l.account_id, l.debit, l.credit)
       FROM public.gl_entries e JOIN public.gl_entry_lines l ON l.entry_id = e.id WHERE NOT (e.id = ANY (v_je))),
      (SELECT string_agg(concat_ws(',', status, canonical_gl_entry_id IS NULL, canonical_reversal_gl_entry_id IS NULL), ';' ORDER BY status)
       FROM public.stock_adjustments WHERE id = v_a),
      (SELECT count(*) FROM wardah_internal.inventory_doc_postings_216));
    RAISE EXCEPTION 'T216_SIG %', v_sig;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sig = MESSAGE_TEXT;
  END;
  RETURN v_sig;
END
$fn$;
SELECT pg_temp.ok(pg_temp.none_sig('215', c) = pg_temp.none_sig('216', c) AND pg_temp.none_sig('216', c) LIKE 'T216_SIG %| 0',
                  'N' || n || ' mode none, ' || c || ': the 216 body gives exactly what the 215 body gives; no register row',
                  pg_temp.none_sig('216', c))
FROM unnest(ARRAY['grn', 'dn', 'adj', 'manual']) WITH ORDINALITY u(c, n);

-- The cutover (G with its opening-stock classification).
SELECT jsonb_build_array(pg_temp.opening_cls()) AS cls \gset
SELECT pg_temp.execute(current_setting('f.d')::date, :'cls'::jsonb) AS cut \gset
SELECT pg_temp.ok((:'cut'::jsonb->>'success')::boolean AND (pg_temp.recon()->>'all_zero')::boolean, 'W0 the cutover executes; the p2 reconciliation is zero', :'cut');

-- ============================================================================================================
-- W: p2.
-- ============================================================================================================
-- the posted lines of a document's entry, by account code: {code: debit - credit}
CREATE FUNCTION pg_temp.lines(p_entry uuid) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT COALESCE(jsonb_object_agg(x.code, x.net), '{}'::jsonb)
  FROM (SELECT a.code, sum(l.debit - l.credit) AS net FROM public.gl_entry_lines l JOIN public.gl_accounts a ON a.id = l.account_id
        WHERE l.entry_id = p_entry GROUP BY a.code) x
$fn$;
CREATE FUNCTION pg_temp.reg(p_source text, p_doc uuid) RETURNS wardah_internal.inventory_doc_postings_216 LANGUAGE sql AS $fn$
  SELECT * FROM wardah_internal.inventory_doc_postings_216 WHERE source = p_source AND doc_id = p_doc
$fn$;
CREATE FUNCTION pg_temp.posted_ok(p_entry uuid, p_source text, p_doc uuid) RETURNS boolean LANGUAGE sql AS $fn$
  SELECT (SELECT status = 'posted' AND total_debit = total_credit FROM public.gl_entries WHERE id = p_entry)
     AND (SELECT sum(debit) = sum(credit) FROM public.gl_entry_lines WHERE entry_id = p_entry)
     AND EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_system_entries_214 WHERE entry_id = p_entry AND source = p_source AND source_ref = p_doc::text)
     AND (pg_temp.reg(p_source, p_doc)).entry_id = p_entry
     AND (pg_temp.recon()->>'all_zero')::boolean
     AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 WHERE xact = pg_current_xact_id())
$fn$;

-- W1 goods receipt P3 3 kg at 1.00333: exact 3.00999; GRNI credit round2 = 3.01 (rounded once); inventory 1310 = the
-- gl_amount of its row; the difference (if any) on 5990.
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":1.00333}]', :'P3')::jsonb, NULL, 'w-grn-1') AS w1 \gset
SELECT (:'w1'::jsonb->>'gl_entry_id')::uuid AS w1e, (:'w1'::jsonb->>'goods_receipt_id')::uuid AS w1d \gset
SELECT pg_temp.ok((:'w1'::jsonb->>'posted')::boolean AND :'w1'::jsonb->>'side' = 'p2' AND pg_temp.posted_ok(:'w1e', 'goods_receipt', :'w1d')
                  AND (pg_temp.lines(:'w1e')->>'2101')::numeric = -3.01
                  AND (pg_temp.lines(:'w1e')->>'1310')::numeric = (SELECT sum(gl_amount) FROM public.stock_ledger_entries
                                                                   WHERE voucher_id = :'w1d' AND voucher_type = 'Goods Receipt')
                  AND (pg_temp.reg('goods_receipt', :'w1d')).counters = '[{"role": "grni", "amount": -3.01, "account_id": "52140214-0000-0000-0000-000000002101"}]'::jsonb,
                  'W1 goods receipt in p2: one posted entry, GRNI -3.01 = round2(3.00999) once, inventory = gl_amount, registered, reconciliation zero',
                  pg_temp.lines(:'w1e')::text);
-- W2 the same key replays the first result, nothing written
SELECT pg_temp.st() AS s \gset
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":3,"unit_cost_entered":1.00333}]', :'P3')::jsonb, NULL, 'w-grn-1') AS w2 \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND (:'w2'::jsonb->>'posted')::boolean AND :'w2'::jsonb->>'gl_entry_id' = :'w1e'::text
                  AND :'w2'::jsonb->>'side' = 'p2', 'W2 goods receipt replay: the same result object, nothing written', :'w2');
-- W3 replay of the pre-cutover receipt: side before_cutover, nothing written, no register row
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb, NULL, 'h-grn-1') AS w3 \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND :'w3'::jsonb->>'side' = 'before_cutover'
                  AND :'w3'::jsonb->>'goods_receipt_id' = :'h1'::jsonb->>'goods_receipt_id',
                  'W3 replay of a pre-cutover receipt: side before_cutover, nothing written', :'w3');

-- W4 delivery P3 1 kg: COGS 5110 = minus the inventory lines, no rounding line
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb, NULL, 'w-dn-1') AS w4 \gset
SELECT (:'w4'::jsonb->>'gl_entry_id')::uuid AS w4e, (:'w4'::jsonb->>'delivery_id')::uuid AS w4d \gset
SELECT pg_temp.ok((:'w4'::jsonb->>'posted')::boolean AND pg_temp.posted_ok(:'w4e', 'delivery_note', :'w4d')
                  AND (pg_temp.lines(:'w4e')->>'5110')::numeric = -(pg_temp.lines(:'w4e')->>'1310')::numeric
                  AND (pg_temp.lines(:'w4e')->>'5110')::numeric > 0 AND NOT pg_temp.lines(:'w4e') ? '5990',
                  'W4 delivery in p2: COGS = minus inventory, no rounding line, registered, reconciliation zero', pg_temp.lines(:'w4e')::text);
SELECT pg_temp.st() AS s \gset
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb, NULL, 'w-dn-1') AS w4r \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND :'w4r'::jsonb->>'gl_entry_id' = :'w4e'::text, 'W5 delivery replay: the same result, nothing written', :'w4r');

-- W6 adjustment with an increase (P5 +3 at 1.00333, exact 3.00999) and a decrease (P3 -0.5): no netting; the increase
-- counter 4910 = -round2(3.00999) = -3.01, the decrease counter 5910 = minus the inventory of the outgoing row
SELECT pg_temp.adj(format('[{"p":"%s","dq":3,"rate":1.00333},{"p":"%s","dq":-0.5}]', :'P5', :'P3')::jsonb) AS w6a \gset
SELECT pg_temp.submit(:'w6a') AS w6 \gset
SELECT (:'w6'::jsonb->>'gl_entry_id')::uuid AS w6e \gset
SELECT pg_temp.ok((:'w6'::jsonb->>'posted')::boolean AND pg_temp.posted_ok(:'w6e', 'stock_adjustment', :'w6a')
                  AND (pg_temp.lines(:'w6e')->>'4910')::numeric = -3.01
                  AND (pg_temp.lines(:'w6e')->>'5910')::numeric = -(SELECT sum(gl_amount) FROM public.stock_ledger_entries
                                                                    WHERE voucher_id = :'w6a' AND actual_qty < 0)
                  AND (SELECT canonical_gl_entry_id FROM public.stock_adjustments WHERE id = :'w6a') = :'w6e',
                  'W6 adjustment in p2: increase 4910 -3.01 (round2 of the exact amount), decrease 5910 = minus its inventory, no netting',
                  pg_temp.lines(:'w6e')::text);
SELECT pg_temp.st() AS s \gset
SELECT pg_temp.submit(:'w6a') AS w6r \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND :'w6r'::jsonb->>'gl_entry_id' = :'w6e'::text AND :'w6r'::jsonb->>'side' = 'p2',
                  'W7 submit replay: the same result, nothing written', :'w6r');
-- W8 the p2 cancellation: the exact negative of the counters, inventory from the reversal rows
SELECT pg_temp.cancel(:'w6a') AS w8 \gset
SELECT (:'w8'::jsonb->>'gl_entry_id')::uuid AS w8e \gset
SELECT pg_temp.ok((:'w8'::jsonb->>'posted')::boolean AND pg_temp.posted_ok(:'w8e', 'stock_adjustment_cancel', :'w6a')
                  AND (pg_temp.lines(:'w8e')->>'4910')::numeric = 3.01
                  AND (pg_temp.lines(:'w8e')->>'5910')::numeric = -(pg_temp.lines(:'w6e')->>'5910')::numeric
                  AND (SELECT jsonb_agg(jsonb_build_object('role', c->>'role', 'amount', -(c->>'amount')::numeric) ORDER BY c->>'role')
                       FROM jsonb_array_elements((pg_temp.reg('stock_adjustment', :'w6a')).counters) c)
                    = (SELECT jsonb_agg(jsonb_build_object('role', c->>'role', 'amount', (c->>'amount')::numeric) ORDER BY c->>'role')
                       FROM jsonb_array_elements((pg_temp.reg('stock_adjustment_cancel', :'w6a')).counters) c),
                  'W8 cancellation in p2: the exact negative of the original counters; registered; reconciliation zero',
                  pg_temp.lines(:'w8e')::text);
SELECT pg_temp.st() AS s \gset
SELECT pg_temp.cancel(:'w6a') AS w8r \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND :'w8r'::jsonb->>'gl_entry_id' = :'w8e'::text AND (:'w8r'::jsonb->>'duplicate')::boolean,
                  'W9 cancel replay: the same result, nothing written', :'w8r');

-- W10 ALL_LINES_ZERO: an increase at rate 0 has no line; registered once with its reason and audited; the replay
-- returns the same object
SELECT pg_temp.adj(format('[{"p":"%s","dq":1,"rate":0}]', :'P5')::jsonb) AS w10a \gset
SELECT count(*) AS audit0 FROM public.audit_logs WHERE action = 'inventory_doc_all_lines_zero' \gset
SELECT pg_temp.submit(:'w10a') AS w10 \gset
SELECT pg_temp.ok(NOT (:'w10'::jsonb->>'posted')::boolean AND :'w10'::jsonb->>'reason' = 'ALL_LINES_ZERO' AND :'w10'::jsonb->>'gl_entry_id' IS NULL
                  AND (pg_temp.reg('stock_adjustment', :'w10a')).reason = 'ALL_LINES_ZERO'
                  AND (SELECT count(*) FROM public.audit_logs WHERE action = 'inventory_doc_all_lines_zero') = :audit0 + 1
                  AND (pg_temp.recon()->>'all_zero')::boolean,
                  'W10 ALL_LINES_ZERO: no entry, registered with its reason, audited once', :'w10');
SELECT pg_temp.st() AS s \gset
SELECT pg_temp.submit(:'w10a') AS w10r \gset
SELECT pg_temp.ok(pg_temp.st() = :'s' AND :'w10r'::jsonb->>'reason' = 'ALL_LINES_ZERO' AND NOT (:'w10r'::jsonb->>'posted')::boolean,
                  'W11 ALL_LINES_ZERO replay: the same object, nothing written', :'w10r');

-- W12-W17 refusals, each with no effect
SELECT pg_temp.refused(format('SELECT pg_temp.cancel(%L)', :'hadj'), 'STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER',
                       'W12 a pre-cutover adjustment cannot be cancelled in p2 (its legacy entry is inside the openings)');
SELECT pg_temp.refused(format($q$SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', %L)$q$,
                              format('public.rpc_manual_stock_movement_v2(%L::jsonb)', jsonb_build_object('product_id', :'P5', 'warehouse_id', :'WA',
                                     'movement_type', 'in', 'quantity', 1, 'unit_cost_entered', 2)::text)),
                       'MANUAL_STOCK_MOVEMENT_NOT_IN_P2', 'W13 the manual movement is refused in p2 (b1)');
SELECT pg_temp.refused(format($q$SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', %L)$q$,
                              format('public.rpc_manual_stock_movement(%L, 1, %L, %L, %L)', :'P5', 'in', :'WA', 'x')),
                       'MANUAL_STOCK_MOVEMENT_NOT_IN_P2', 'W14 the v1 wrapper is refused the same way');
SELECT pg_temp.refused(format($q$WITH f AS (INSERT INTO wardah_internal.inventory_gl_pending_214 (org_id, kind, sle_id, account_id, amount, posting_date)
                                            SELECT %L, 'sle', id, gl_account_id, 1, posting_date FROM public.stock_ledger_entries
                                            WHERE voucher_type = 'Goods Receipt' LIMIT 1 RETURNING 1)
                                   SELECT pg_temp.grn(%L, %L::jsonb) FROM f$q$,
                              :'ORG', :'WA', format('[{"product_id":"%s","qty_entered":1,"unit_cost_entered":1}]', :'P3')),
                       'INVENTORY_DOC_FOREIGN_PENDING', 'W15 a pending row of another writer in the transaction: the poster refuses to take it');
SELECT pg_temp.refused(format($q$WITH g AS (SELECT wardah_internal.inventory_gl_writer_begin_214(%L, current_setting('f.l')::date) AS m)
                                   SELECT wardah_internal.inventory_doc_post_p2_216(%L, 'goods_receipt', %L, 'x', current_setting('f.l')::date,
                                          '[]'::jsonb, 'k-again', 'GOODS_RECEIPT', 'again') FROM g$q$, :'ORG', :'ORG', :'w1d'),
                       'INVENTORY_DOC_ALREADY_POSTED', 'W16 the inner poster on a registered document');
SELECT pg_temp.refused(format('SELECT wardah_internal.inventory_doc_post_p2_216(%L, %L, %L, %L, %L::date, %L::jsonb, %L, %L, %L)',
                              :'ORG', 'goods_receipt', gen_random_uuid(), 'x', current_setting('f.l'), '[]', 'k', 'GOODS_RECEIPT', 'x'),
                       'INVENTORY_GL_GATE_NOT_HELD', 'W17 the inner poster without the gate');

-- W18-W21 the correction link of a pre-cutover adjustment
SELECT pg_temp.adj(format('[{"p":"%s","dq":0.5,"rate":3.33}]', :'P5')::jsonb) AS w18a \gset
SELECT count(*) AS audit1 FROM public.audit_logs WHERE action = 'inventory.stock_adjustment.correction_link' \gset
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', format('public.rpc_link_stock_adjustment_correction_216(%L, %L)', :'w18a', :'hadj')) AS w18 \gset
SELECT pg_temp.ok((:'w18'::jsonb->>'success')::boolean
                  AND (SELECT corrects_adjustment_id FROM public.stock_adjustments WHERE id = :'w18a') = :'hadj'
                  AND (SELECT count(*) FROM public.audit_logs WHERE action = 'inventory.stock_adjustment.correction_link') = :audit1 + 1,
                  'W18 a DRAFT correction is linked to the pre-cutover adjustment; audited', :'w18');
SELECT pg_temp.refused(format($q$SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', %L)$q$,
                              format('public.rpc_link_stock_adjustment_correction_216(%L, %L)', :'w18a', :'w10a')),
                       'STOCK_ADJUSTMENT_CORRECTION_LINK_IMMUTABLE', 'W19 the link is written once');
SELECT pg_temp.adj(format('[{"p":"%s","dq":0.5,"rate":3.33}]', :'P5')::jsonb) AS w20a \gset
SELECT pg_temp.refused(format($q$SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', %L)$q$,
                              format('public.rpc_link_stock_adjustment_correction_216(%L, %L)', :'w20a', :'w10a')),
                       'STOCK_ADJUSTMENT_CORRECTION_TARGET_INVALID', 'W20 a p2 adjustment is not a correction target');
SELECT pg_temp.submit(:'w18a') AS w21 \gset
SELECT pg_temp.ok((:'w21'::jsonb->>'posted')::boolean AND pg_temp.posted_ok((:'w21'::jsonb->>'gl_entry_id')::uuid, 'stock_adjustment', :'w18a'),
                  'W21 the correction posts in p2 like any adjustment', :'w21');

-- W22 every document left the reconciliation zero and the bins equal to the sum of their recorded values
SELECT pg_temp.ok((pg_temp.recon()->>'all_zero')::boolean
                  AND NOT EXISTS (SELECT 1 FROM public.bins b WHERE b.org_id = :'ORG' AND b.stock_value <>
                                  (SELECT COALESCE(sum(s.stock_value_difference), 0) FROM public.stock_ledger_entries s
                                   WHERE s.product_id = b.product_id AND s.warehouse_id = b.warehouse_id)),
                  'W22 after all documents: reconciliation zero; every bin = the sum of its recorded values', pg_temp.recon()::text);

SELECT pg_temp.verdict('ACCEPTANCE_216_WRITERS');
ROLLBACK;
