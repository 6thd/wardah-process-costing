-- M212 design, review 2: as-of balance experiment (owner example + unit-cost change + cancelled adjustment).
--
-- NOT a migration. Run only on a DISPOSABLE database built through 211 (e.g. Fresh DB), with psql in
-- autocommit mode (each statement its own transaction, so created_at/posting_time differ as in real use):
--   psql -X -v ON_ERROR_STOP=1 -d <scratch_db> -f asof_balance_experiment_212.sql
-- It creates fixtures, three orgs (A same cost, B unit-cost change, C cancelled adjustment), two prototype functions (proto212_*) and GL rows, and does not clean up.
-- "before" = current public.get_stock_balance_at_date / public.rpc_subledger_gl_reconciliation (no change).
-- "after"  = prototypes of the 212 design §4.3: sum of actual_qty / stock_value_difference with
--            posting_date <= as_of, all rows including cancelled originals (their reversal rows offset them).
SET client_min_messages = warning;
SELECT set_config('request.jwt.claim.sub','21200000-0000-0000-0000-0000000000a1',false);
INSERT INTO auth.users (id,email) VALUES ('21200000-0000-0000-0000-0000000000a1','exp212@example.test');
INSERT INTO public.organizations (id,name,code) VALUES
 ('21200000-0000-0000-0000-00000000000a','Exp212 A same cost','E212A'),
 ('21200000-0000-0000-0000-00000000000b','Exp212 B cost change','E212B'),
 ('21200000-0000-0000-0000-00000000000c','Exp212 C cancelled adjustment','E212C');
INSERT INTO public.user_organizations (user_id,org_id,is_active,is_org_admin) VALUES
 ('21200000-0000-0000-0000-0000000000a1','21200000-0000-0000-0000-00000000000a',true,true),
 ('21200000-0000-0000-0000-0000000000a1','21200000-0000-0000-0000-00000000000b',true,true),
 ('21200000-0000-0000-0000-0000000000a1','21200000-0000-0000-0000-00000000000c',true,true);
INSERT INTO public.warehouses (id,org_id,code,name) VALUES
 ('21200000-0000-0000-0000-0000000000f1','21200000-0000-0000-0000-00000000000a','E212-WA','WA')
 ON CONFLICT DO NOTHING;
INSERT INTO public.warehouses (id,org_id,code,name) VALUES
 ('21200000-0000-0000-0000-0000000000f2','21200000-0000-0000-0000-00000000000b','E212-WB','WB'),
 ('21200000-0000-0000-0000-0000000000f3','21200000-0000-0000-0000-00000000000c','E212-WC','WC');
INSERT INTO public.products (id,org_id,code,name,is_stockable,base_uom_id)
SELECT v.id::uuid, v.org::uuid, v.code, v.code || ' product', true, u.id
FROM (VALUES ('21200000-0000-0000-0000-0000000000c1','21200000-0000-0000-0000-00000000000a','E212-P1'),
             ('21200000-0000-0000-0000-0000000000c2','21200000-0000-0000-0000-00000000000b','E212-P2')) v(id,org,code)
CROSS JOIN LATERAL (SELECT id FROM public.uoms WHERE org_id IS NULL AND is_active AND NOT is_product_specific ORDER BY code LIMIT 1) u;

-- Insertion order exactly as the owner's example.
-- A: all at 10.   B: late receipt at 16 (unit cost changes).
SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000a','21200000-0000-0000-0000-0000000000c1','21200000-0000-0000-0000-0000000000f1',100,10,'Manual Stock Movement',gen_random_uuid(),'A-1 receipt 100','2026-11-30');
SELECT public.wardah_apply_stock_outgoing('21200000-0000-0000-0000-00000000000a','21200000-0000-0000-0000-0000000000c1','21200000-0000-0000-0000-0000000000f1',20,'Manual Stock Movement',gen_random_uuid(),'A-2 issue 20','2026-12-01');
SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000a','21200000-0000-0000-0000-0000000000c1','21200000-0000-0000-0000-0000000000f1',5,10,'Manual Stock Movement',gen_random_uuid(),'A-3 late receipt 5','2026-11-30');

SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000b','21200000-0000-0000-0000-0000000000c2','21200000-0000-0000-0000-0000000000f2',100,10,'Manual Stock Movement',gen_random_uuid(),'B-1 receipt 100@10','2026-11-30');
SELECT public.wardah_apply_stock_outgoing('21200000-0000-0000-0000-00000000000b','21200000-0000-0000-0000-0000000000c2','21200000-0000-0000-0000-0000000000f2',20,'Manual Stock Movement',gen_random_uuid(),'B-2 issue 20','2026-12-01');
SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000b','21200000-0000-0000-0000-0000000000c2','21200000-0000-0000-0000-0000000000f2',5,16,'Manual Stock Movement',gen_random_uuid(),'B-3 late receipt 5@16','2026-11-30');

INSERT INTO public.products (id,org_id,code,name,is_stockable,base_uom_id)
SELECT '21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-00000000000c','E212-P3','E212-P3',true,id
FROM public.uoms WHERE org_id IS NULL AND is_active AND NOT is_product_specific ORDER BY code LIMIT 1;
SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000c','21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-0000000000f3',50,10,'Manual Stock Movement',gen_random_uuid(),'C-1 receipt 50','2026-11-28') \g /dev/null
INSERT INTO public.stock_adjustments (id, organization_id, org_id, adjustment_number, adjustment_date, posting_date, adjustment_type, reason, warehouse_id, status, created_by)
VALUES ('21200000-0000-0000-0000-0000000000d1','21200000-0000-0000-0000-00000000000c','21200000-0000-0000-0000-00000000000c','E212-ADJ','2026-11-29','2026-11-29','OTHER','exp','21200000-0000-0000-0000-0000000000f3','DRAFT','21200000-0000-0000-0000-0000000000a1');
INSERT INTO public.stock_adjustment_items (id, adjustment_id, organization_id, product_id, warehouse_id, current_qty, new_qty, difference_qty, current_rate, new_rate, value_difference)
VALUES ('21200000-0000-0000-0000-0000000000d2','21200000-0000-0000-0000-0000000000d1','21200000-0000-0000-0000-00000000000c','21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-0000000000f3',50,60,10,10,10,100);
SELECT public.wardah_apply_stock_incoming('21200000-0000-0000-0000-00000000000c','21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-0000000000f3',10,10,'Stock Adjustment','21200000-0000-0000-0000-0000000000d1','E212-ADJ','2026-11-29','21200000-0000-0000-0000-0000000000d2') \g /dev/null
UPDATE public.stock_adjustments SET status='SUBMITTED' WHERE id='21200000-0000-0000-0000-0000000000d1';
SELECT public.rpc_cancel_stock_adjustment('21200000-0000-0000-0000-0000000000d1','exp212 cancel') \g /dev/null

BEGIN;
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance, allow_posting, is_active)
SELECT gen_random_uuid(), o, c, n, cat, sub, nb, true, true
FROM unnest(ARRAY['21200000-0000-0000-0000-00000000000a','21200000-0000-0000-0000-00000000000b','21200000-0000-0000-0000-00000000000c']::uuid[]) o
CROSS JOIN (VALUES ('1310','Inventory','ASSET','CURRENT_ASSET','DEBIT'),
                   ('2110','GRNI','LIABILITY','CURRENT_LIABILITY','CREDIT'),
                   ('5110','Material expense','EXPENSE','OPERATING_EXPENSE','DEBIT')) a(c,n,cat,sub,nb);
DO $$
DECLARE r record; v_e uuid; v_inv uuid; v_contra uuid; v_amt numeric; i int := 0;
BEGIN
  FOR r IN SELECT * FROM public.stock_ledger_entries
           WHERE org_id IN ('21200000-0000-0000-0000-00000000000a','21200000-0000-0000-0000-00000000000b','21200000-0000-0000-0000-00000000000c') ORDER BY created_at LOOP
    i := i + 1;
    SELECT id INTO v_inv FROM public.gl_accounts WHERE org_id = r.org_id AND code = '1310';
    SELECT id INTO v_contra FROM public.gl_accounts WHERE org_id = r.org_id AND code = CASE WHEN r.actual_qty > 0 THEN '2110' ELSE '5110' END;
    v_amt := abs(r.stock_value_difference);
    v_e := gen_random_uuid();
    INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, description, total_debit, total_credit, status, journal_origin)
    VALUES (v_e, r.org_id, 'E212-' || i, r.posting_date, 'manual', r.voucher_number, v_amt, v_amt, 'posted', 'system');
    INSERT INTO public.gl_entry_lines (org_id, entry_id, line_number, account_id, debit, credit, currency_code) VALUES
      (r.org_id, v_e, 1, CASE WHEN r.actual_qty > 0 THEN v_inv ELSE v_contra END, v_amt, 0, 'SAR'),
      (r.org_id, v_e, 2, CASE WHEN r.actual_qty > 0 THEN v_contra ELSE v_inv END, 0, v_amt, 'SAR');
  END LOOP;
END $$;
COMMIT;

CREATE FUNCTION public.proto212_get_stock_balance_at_date(p_product_id uuid, p_warehouse_id uuid, p_posting_date date)
RETURNS TABLE(quantity numeric, valuation_rate numeric, stock_value numeric)
LANGUAGE sql STABLE SET search_path TO 'public','pg_temp' AS $$
  SELECT COALESCE(SUM(sle.actual_qty),0),
         CASE WHEN COALESCE(SUM(sle.actual_qty),0) <> 0
              THEN round(SUM(sle.stock_value_difference)/SUM(sle.actual_qty), 4) ELSE 0 END,
         COALESCE(SUM(sle.stock_value_difference),0)
  FROM stock_ledger_entries sle
  WHERE sle.product_id = p_product_id AND sle.warehouse_id = p_warehouse_id
    AND sle.posting_date <= p_posting_date
$$;

-- Prototype reconciliation: identical body to public.rpc_subledger_gl_reconciliation except the
-- stock_ledger_entries subledger block (SUM(stock_value_difference) with posting_date <= as_of).
-- Generated at run time from the live definition so no other line can differ:
DO $proto$
DECLARE v_def text; v_old text; v_new text;
BEGIN
  v_def := pg_get_functiondef('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])'::regprocedure);
  v_old := $o$            SELECT COALESCE(SUM(stock_value), 0), 'stock_ledger_entries'
            INTO v_sub_inventory, v_sub_inventory_source
            FROM (
                SELECT DISTINCT ON (product_id, warehouse_id) stock_value
                FROM stock_ledger_entries
                WHERE org_id = v_org
                  AND posting_date <= p_as_of_date
                  AND COALESCE(is_cancelled, FALSE) = FALSE
                ORDER BY product_id, warehouse_id, posting_datetime DESC
            ) latest;$o$;
  v_new := $n$            SELECT COALESCE(SUM(stock_value_difference), 0), 'stock_ledger_entries'
            INTO v_sub_inventory, v_sub_inventory_source
            FROM stock_ledger_entries
            WHERE org_id = v_org
              AND posting_date <= p_as_of_date;$n$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'EXP212_RECON_BLOCK_NOT_FOUND'; END IF;
  v_def := replace(replace(v_def, v_old, v_new), 'FUNCTION public.rpc_subledger_gl_reconciliation(', 'FUNCTION public.proto212_subledger_gl_reconciliation(');
  EXECUTE v_def;
END $proto$;

\pset footer off
\echo '== SLE rows (insertion order) =='
SELECT o.code AS org, voucher_number, posting_date, actual_qty::numeric(10,2) qty, qty_after_transaction::numeric(10,2) qty_after, stock_value::numeric(10,2) value, stock_value_difference::numeric(10,2) diff, is_cancelled FROM public.stock_ledger_entries s JOIN public.organizations o ON o.id = s.org_id WHERE o.code LIKE 'E212%' ORDER BY o.code, s.created_at;
\echo '== get_stock_balance_at_date: before vs after =='
SELECT c.case_, d::date AS as_of,
       b.quantity::numeric(10,2) AS before_qty, b.stock_value::numeric(10,2) AS before_value,
       a.quantity::numeric(10,2) AS after_qty, a.stock_value::numeric(10,2) AS after_value
FROM (VALUES ('A same cost','21200000-0000-0000-0000-0000000000c1'::uuid,'21200000-0000-0000-0000-0000000000f1'::uuid),
             ('B cost change','21200000-0000-0000-0000-0000000000c2','21200000-0000-0000-0000-0000000000f2')) c(case_,p,w)
CROSS JOIN (VALUES ('2026-11-29'::date),('2026-11-30'),('2026-12-01')) dd(d)
LEFT JOIN LATERAL public.get_stock_balance_at_date(c.p,c.w,dd.d) b ON true
LEFT JOIN LATERAL public.proto212_get_stock_balance_at_date(c.p,c.w,dd.d) a ON true
ORDER BY 1,2;
\echo '== C cancelled adjustment: before vs after; sum excluding cancelled rows shown for contrast =='
SELECT d AS as_of, b.quantity::numeric(8,2) before_qty, b.stock_value::numeric(10,2) before_value,
       a.quantity::numeric(8,2) after_qty, a.stock_value::numeric(10,2) after_value,
       (SELECT SUM(actual_qty) FROM stock_ledger_entries WHERE product_id='21200000-0000-0000-0000-0000000000c3' AND posting_date<=d AND NOT is_cancelled)::numeric(8,2) sum_excl_cancelled
FROM (VALUES ('2026-11-28'::date),('2026-11-29'),(CURRENT_DATE)) x(d)
LEFT JOIN LATERAL public.get_stock_balance_at_date('21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-0000000000f3',d) b ON true
LEFT JOIN LATERAL public.proto212_get_stock_balance_at_date('21200000-0000-0000-0000-0000000000c3','21200000-0000-0000-0000-0000000000f3',d) a ON true;
\echo '== rpc_subledger_gl_reconciliation (inventory section): before vs after =='
WITH r AS (
  SELECT c.case_, dd.d,
         public.rpc_subledger_gl_reconciliation(dd.d, c.o) -> 'sections' -> 0 AS b,
         public.proto212_subledger_gl_reconciliation(dd.d, c.o) -> 'sections' -> 0 AS a
  FROM (VALUES ('A same cost','21200000-0000-0000-0000-00000000000a'::uuid),
               ('B cost change','21200000-0000-0000-0000-00000000000b'),
               ('C cancelled adj','21200000-0000-0000-0000-00000000000c')) c(case_,o)
  CROSS JOIN (VALUES ('2026-11-29'::date),('2026-11-30'),('2026-12-01')) dd(d))
SELECT case_, d AS as_of, (b->>'gl_balance')::numeric(10,2) gl,
       (b->>'subledger_balance')::numeric(10,2) before_sub, b->>'status' before_status,
       (a->>'subledger_balance')::numeric(10,2) after_sub, a->>'status' after_status
FROM r ORDER BY 1,2;
