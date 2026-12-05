-- Migration 212: behaviour probe that runs on 211 (RED) and on 212 (GREEN) alike. It uses only objects that exist
-- before 212 and checks literal expected values from the owner's example (insertion order: 30 Nov receipt 100 @ 10,
-- 1 Dec issue 20, 30 Nov late receipt 5 @ 16) and the cancel of an adjustment after a backdated movement. Every check
-- is collected; the run ends with AP212_PROBE_FAILED and the list of differences, or prints
-- ORG_LOCAL_DATE_212_PROBE_OK. Rolled back at the end.
--   On 211 the workflow requires exactly these findings: B 30 Nov, B 1 Dec, B rec 30 Nov, B rec 1 Dec, cancel.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null
SET LOCAL TimeZone = 'UTC';
SET LOCAL client_min_messages = warning;
CREATE TEMP TABLE probe (label text, got text, want text);
INSERT INTO auth.users (id, email) VALUES ('52120212-0000-0000-0000-0000000000b1', 'p1@ap212.example.test');
SELECT set_config('request.jwt.claim.sub', '52120212-0000-0000-0000-0000000000b1', true);
INSERT INTO public.organizations (id, name, code, timezone) VALUES ('52120212-0000-0000-0000-0000000000ba', 'AP212 probe', 'AP212-PB', 'Asia/Riyadh');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
VALUES ('52120212-0000-0000-0000-0000000000b1', '52120212-0000-0000-0000-0000000000ba', 'admin', true, true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES ('52120212-0000-0000-0000-0000000000bf', '52120212-0000-0000-0000-0000000000ba', 'AP212-PBW', 'W');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT v.id::uuid, '52120212-0000-0000-0000-0000000000ba', v.code, v.code || ' product', (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM (VALUES ('52120212-0000-0000-0000-0000000000c1', 'AP212-PB-1'), ('52120212-0000-0000-0000-0000000000c2', 'AP212-PB-2')) v(id, code);
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance, allow_posting, is_active)
SELECT gen_random_uuid(), '52120212-0000-0000-0000-0000000000ba', a.c, a.n, a.cat, a.sub, a.nb, true, true
FROM (VALUES ('1310', 'Inventory', 'ASSET', 'CURRENT_ASSET', 'DEBIT'), ('2110', 'GRNI', 'LIABILITY', 'CURRENT_LIABILITY', 'CREDIT'),
             ('5110', 'Loss', 'EXPENSE', 'OPERATING_EXPENSE', 'DEBIT'), ('4910', 'Gain', 'REVENUE', 'OTHER_INCOME', 'CREDIT')) a(c, n, cat, sub, nb);
CREATE FUNCTION pg_temp.acc(p_code text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT id FROM public.gl_accounts WHERE org_id = '52120212-0000-0000-0000-0000000000ba' AND code = p_code $fn$;
CREATE FUNCTION pg_temp.gl(p_date date, p_dr text, p_cr text, p_amount numeric) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_e uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, description, total_debit, total_credit, status, journal_origin)
  VALUES (v_e, '52120212-0000-0000-0000-0000000000ba', 'AP212-PB-' || substr(v_e::text, 1, 8), p_date, 'manual', 'probe', p_amount, p_amount, 'posted', 'system');
  INSERT INTO public.gl_entry_lines (org_id, entry_id, line_number, account_id, debit, credit, currency_code) VALUES
    ('52120212-0000-0000-0000-0000000000ba', v_e, 1, pg_temp.acc(p_dr), p_amount, 0, 'SAR'),
    ('52120212-0000-0000-0000-0000000000ba', v_e, 2, pg_temp.acc(p_cr), 0, p_amount, 'SAR');
END
$fn$;
CREATE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO probe SELECT p_label, p_got, p_want WHERE p_got IS DISTINCT FROM p_want $fn$;
CREATE FUNCTION pg_temp.bal(p_prod uuid, p_date date) RETURNS text LANGUAGE sql AS $fn$
  SELECT b.quantity::numeric(18,4)::text || '/' || b.stock_value::numeric(18,4)::text
  FROM public.get_stock_balance_at_date(p_prod, '52120212-0000-0000-0000-0000000000bf', p_date) b $fn$;
CREATE FUNCTION pg_temp.rec(p_date date) RETURNS text LANGUAGE sql AS $fn$
  SELECT (s->>'subledger_balance')::numeric(18,2)::text || ' ' || (s->>'status')
  FROM (SELECT public.rpc_subledger_gl_reconciliation(p_date, '52120212-0000-0000-0000-0000000000ba') -> 'sections' -> 0 AS s) x $fn$;

-- B: the owner's example with the unit-cost change, in insertion order; GL with literal amounts.
SELECT public.wardah_apply_stock_incoming('52120212-0000-0000-0000-0000000000ba', '52120212-0000-0000-0000-0000000000c2', '52120212-0000-0000-0000-0000000000bf', 100, 10, 'Manual Stock Movement', gen_random_uuid(), 'B-1', '2026-11-30');
SELECT public.wardah_apply_stock_outgoing('52120212-0000-0000-0000-0000000000ba', '52120212-0000-0000-0000-0000000000c2', '52120212-0000-0000-0000-0000000000bf', 20, 'Manual Stock Movement', gen_random_uuid(), 'B-2', '2026-12-01');
SELECT public.wardah_apply_stock_incoming('52120212-0000-0000-0000-0000000000ba', '52120212-0000-0000-0000-0000000000c2', '52120212-0000-0000-0000-0000000000bf', 5, 16, 'Manual Stock Movement', gen_random_uuid(), 'B-3', '2026-11-30');
SELECT pg_temp.gl('2026-11-30', '1310', '2110', 1000), pg_temp.gl('2026-12-01', '5110', '1310', 200), pg_temp.gl('2026-11-30', '1310', '2110', 80);
SELECT pg_temp.chk('B 30 Nov', pg_temp.bal('52120212-0000-0000-0000-0000000000c2', '2026-11-30'), '105.0000/1080.0000');
SELECT pg_temp.chk('B 1 Dec', pg_temp.bal('52120212-0000-0000-0000-0000000000c2', '2026-12-01'), '85.0000/880.0000');
SELECT pg_temp.chk('B rec 30 Nov', pg_temp.rec('2026-11-30'), '1080.00 balanced');
SELECT pg_temp.chk('B rec 1 Dec', pg_temp.rec('2026-12-01'), '880.00 balanced');

-- P1: receipt 50 on 20 Nov, adjustment +10 on 25 Nov, then a receipt of 2 dated 22 Nov (entered after the adjustment).
-- The cancel must be refused: restoring the bin to the row before the adjustment would drop the later receipt.
SELECT public.wardah_apply_stock_incoming('52120212-0000-0000-0000-0000000000ba', '52120212-0000-0000-0000-0000000000c1', '52120212-0000-0000-0000-0000000000bf', 50, 10, 'Manual Stock Movement', gen_random_uuid(), 'P1-1', '2026-11-20');
SELECT set_config('pb.adj', public.rpc_create_stock_adjustment(jsonb_build_object('org_id', '52120212-0000-0000-0000-0000000000ba',
  'adjustment_type', 'PHYSICAL_COUNT', 'reason', 'probe', 'warehouse_id', '52120212-0000-0000-0000-0000000000bf',
  'adjustment_date', '2026-11-25', 'posting_date', '2026-11-25', 'requires_approval', false,
  'inventory_account_id', pg_temp.acc('1310'), 'increase_account_id', pg_temp.acc('4910'), 'decrease_account_id', pg_temp.acc('5110'),
  'items', jsonb_build_array(jsonb_build_object('product_id', '52120212-0000-0000-0000-0000000000c1', 'warehouse_id', '52120212-0000-0000-0000-0000000000bf',
    'current_qty', 50, 'new_qty', 60, 'difference_qty', 10, 'current_rate', 10, 'new_rate', 10, 'value_difference', 100))))->>'adjustment_id', true);
SELECT public.rpc_submit_stock_adjustment(current_setting('pb.adj')::uuid);
SELECT public.wardah_apply_stock_incoming('52120212-0000-0000-0000-0000000000ba', '52120212-0000-0000-0000-0000000000c1', '52120212-0000-0000-0000-0000000000bf', 2, 10, 'Manual Stock Movement', gen_random_uuid(), 'P1-late', '2026-11-22');
DO $c$
DECLARE v text := 'cancel accepted';
BEGIN
  BEGIN
    PERFORM public.rpc_cancel_stock_adjustment(current_setting('pb.adj')::uuid, 'probe');
  EXCEPTION WHEN OTHERS THEN
    v := CASE WHEN SQLERRM LIKE 'LATER_STOCK_MOVEMENT_EXISTS%' THEN 'refused' ELSE SQLERRM END;
  END;
  PERFORM pg_temp.chk('cancel', v, 'refused');
END
$c$;

\o
SELECT 'PROBE ' || label || ': got ' || COALESCE(got, '<none>') || ' want ' || want FROM probe ORDER BY label;
DO $end$
BEGIN
  IF EXISTS (SELECT 1 FROM probe) THEN
    RAISE EXCEPTION 'AP212_PROBE_FAILED: %', (SELECT string_agg(label, ', ' ORDER BY label) FROM probe);
  END IF;
END
$end$;
ROLLBACK;
\echo ORG_LOCAL_DATE_212_PROBE_OK
