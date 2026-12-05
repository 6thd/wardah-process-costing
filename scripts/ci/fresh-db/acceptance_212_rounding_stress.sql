-- Migration 212 follow-up OPEN-212-3 (review of 2026-12-05, R3): how far the separate four-decimal rounding of
-- stock_ledger_entries.stock_value and stock_value_difference drifts apart over many movements. Measurement, not a fix:
-- the writers are unchanged by this file and by 212 (the rounding predates 212; runbook §6 and §10).
--
-- Two Weighted Average products, through the real writers, in insertion order:
--   A  1,000 receipts at rates in sevenths and 1,000 issues of quantities in thirds (non-terminating unit costs);
--   B  500 receipts all at 10.1235 and 500 issues of n + 0.5 (every issue costs an exact half of the fourth decimal:
--      the case where rounding the new stock_value and rounding the difference separately disagree).
-- Measured per product:
--   row drift      (stock_value(n) - stock_value(n-1)) - stock_value_difference(n): the per-row rounding difference
--   cumulative     last stock_value - SUM(stock_value_difference): what the readiness report's SLE_BIN_VALUE_MISMATCH
--                  and the 212 as-of balance (a sum) see against the bin
--   GL at 2 dp     SUM(stock_value_difference) - SUM(round(stock_value_difference, 2)): what the reconciliation would show
--                  if every movement were journalised at two decimals (gl_entry_lines.debit/credit are numeric(18,2))
-- and the first movement at which each crosses 0.005 (readiness threshold) and 0.01 (reconciliation threshold).
-- Bounds asserted (fail if broken): every row drift <= 0.0001; |cumulative| <= 0.0001 x issue rows. The measured values
-- are printed (MEASURE lines) for the runbook. Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL TimeZone = 'UTC';
SET LOCAL client_min_messages = warning;
\o /dev/null
INSERT INTO auth.users (id, email) VALUES ('52120212-0000-0000-0000-0000000000d9', 'rs@ap212.example.test');
SELECT set_config('request.jwt.claim.sub', '52120212-0000-0000-0000-0000000000d9', true);
INSERT INTO public.organizations (id, name, code, timezone) VALUES ('52120212-0000-0000-0000-0000000000da', 'AP212 rounding', 'AP212-RS', 'Asia/Riyadh');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
VALUES ('52120212-0000-0000-0000-0000000000d9', '52120212-0000-0000-0000-0000000000da', 'admin', true, true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES ('52120212-0000-0000-0000-0000000000df', '52120212-0000-0000-0000-0000000000da', 'AP212-RSW', 'W');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT v.id::uuid, '52120212-0000-0000-0000-0000000000da', v.code, 'Rounding product ' || v.code,
       (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM (VALUES ('52120212-0000-0000-0000-0000000000d1', 'AP212-RS-A'), ('52120212-0000-0000-0000-0000000000d2', 'AP212-RS-B')) v(id, code);

DO $load$
DECLARE
  c_org constant uuid := '52120212-0000-0000-0000-0000000000da';
  c_a constant uuid := '52120212-0000-0000-0000-0000000000d1';
  c_b constant uuid := '52120212-0000-0000-0000-0000000000d2';
  c_wh constant uuid := '52120212-0000-0000-0000-0000000000df';
BEGIN
  PERFORM public.wardah_apply_stock_incoming(c_org, c_a, c_wh, 10000, 10, 'Opening Stock', gen_random_uuid(), 'RS-A-OPEN', '2026-11-01');
  FOR i IN 1..1000 LOOP
    PERFORM public.wardah_apply_stock_incoming(c_org, c_a, c_wh, 7 + (i % 5), round(10 + (i % 7) / 7.0, 4),
      'Manual Stock Movement', gen_random_uuid(), 'RS-A-IN-' || i, '2026-11-02');
    PERFORM public.wardah_apply_stock_outgoing(c_org, c_a, c_wh, round(6 + (i % 4) / 3.0, 6),
      'Manual Stock Movement', gen_random_uuid(), 'RS-A-OUT-' || i, '2026-11-02');
  END LOOP;
  PERFORM public.wardah_apply_stock_incoming(c_org, c_b, c_wh, 10000, 10.1235, 'Opening Stock', gen_random_uuid(), 'RS-B-OPEN', '2026-11-01');
  FOR i IN 1..500 LOOP
    PERFORM public.wardah_apply_stock_incoming(c_org, c_b, c_wh, 7 + (i % 5), 10.1235,
      'Manual Stock Movement', gen_random_uuid(), 'RS-B-IN-' || i, '2026-11-02');
    PERFORM public.wardah_apply_stock_outgoing(c_org, c_b, c_wh, 6 + (i % 4) + 0.5,
      'Manual Stock Movement', gen_random_uuid(), 'RS-B-OUT-' || i, '2026-11-02');
  END LOOP;
END
$load$;

CREATE TEMP TABLE rs AS
SELECT code, n, actual_qty, stock_value_difference AS svd,
       stock_value - lag(stock_value, 1, 0::numeric) OVER w - stock_value_difference AS row_drift,
       stock_value - sum(stock_value_difference) OVER w AS cum_drift,
       sum(stock_value_difference) OVER w - sum(round(stock_value_difference, 2)) OVER w AS gl2_drift
FROM (SELECT s.*, p.code, row_number() OVER (PARTITION BY s.product_id ORDER BY s.entry_seq) AS n
      FROM public.stock_ledger_entries s JOIN public.products p ON p.id = s.product_id
      WHERE s.org_id = '52120212-0000-0000-0000-0000000000da') x
WINDOW w AS (PARTITION BY product_id ORDER BY entry_seq);

\o
SELECT 'MEASURE ' || code || ' rows=' || count(*) || ' issues=' || count(*) FILTER (WHERE actual_qty < 0)
       || ' rows_with_drift=' || count(*) FILTER (WHERE row_drift <> 0)
       || ' max_row_drift=' || max(abs(row_drift))
       || ' final_cum_drift=' || (SELECT r.cum_drift FROM rs r WHERE r.code = rs.code ORDER BY r.n DESC LIMIT 1)
       || ' max_abs_cum_drift=' || max(abs(cum_drift))
       || ' first_cum_ge_0.005=' || COALESCE(min(n) FILTER (WHERE abs(cum_drift) >= 0.005)::text, 'none')
       || ' first_cum_ge_0.01=' || COALESCE(min(n) FILTER (WHERE abs(cum_drift) >= 0.01)::text, 'none')
       || ' final_gl2_drift=' || (SELECT r.gl2_drift FROM rs r WHERE r.code = rs.code ORDER BY r.n DESC LIMIT 1)
       || ' max_abs_gl2_drift=' || max(abs(gl2_drift))
       || ' first_gl2_ge_0.01=' || COALESCE(min(n) FILTER (WHERE abs(gl2_drift) >= 0.01)::text, 'none')
FROM rs GROUP BY code ORDER BY code;
SELECT 'MEASURE ' || (SELECT code FROM public.products WHERE id = b.product_id) || ' bin_minus_sum=' || (b.stock_value - (SELECT sum(stock_value_difference) FROM public.stock_ledger_entries
         WHERE org_id = b.org_id AND product_id = b.product_id AND warehouse_id = b.warehouse_id))
FROM public.bins b WHERE b.org_id = '52120212-0000-0000-0000-0000000000da' ORDER BY 1;
DO $bounds$
DECLARE r record;
BEGIN
  IF (SELECT count(*) FROM rs) <> 3002 THEN RAISE EXCEPTION 'AP212RS_ROWS'; END IF;
  FOR r IN SELECT code, count(*) FILTER (WHERE actual_qty < 0) AS issues, max(abs(row_drift)) AS max_row,
                  max(abs(cum_drift)) AS max_cum FROM rs GROUP BY code LOOP
    IF r.max_row > 0.0001 THEN RAISE EXCEPTION 'AP212RS_ROW_DRIFT_BOUND %: %', r.code, r.max_row; END IF;
    IF r.max_cum > 0.0001 * r.issues THEN
      RAISE EXCEPTION 'AP212RS_CUMULATIVE_DRIFT_BOUND %: % > 0.0001 x %', r.code, r.max_cum, r.issues;
    END IF;
  END LOOP;
END
$bounds$;
ROLLBACK;
\echo ORG_LOCAL_DATE_212_ROUNDING_MEASURED
