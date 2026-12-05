-- Migration 212 readiness report (design docs/db/ORG_LOCAL_DATE_212_DESIGN.md §5, owner conditions of 2026-12-04).
-- READ ONLY: run before applying 212 (and again after it), on the target database, inside a read-only transaction:
--   psql -X -At -F '|' -v ON_ERROR_STOP=1 -c 'SET default_transaction_read_only = on' -f readiness_212.sql
-- It changes nothing and grants nothing. Every row is a decision for the owner, not an automatic fix. It reads only
-- objects that exist before 212 (no entry_seq), so the same file runs on 211 and on 212.
--
-- One row per finding: finding | org_id | subject | detail (json). Tolerances are separate: a quantity differs when
-- |difference| > 0.000001; a value differs when |difference| >= 0.005, so a difference of one halala (0.01) is always
-- reported. A missing side (no bin, or no stock ledger row) counts as zero and is named in the detail.
--
-- Must be zero before applying (or an explicit owner decision recorded with the application):
--   ORG_TIMEZONE_INVALID            organizations.timezone is NULL, blank or, trimmed, not a name in pg_timezone_names
--                                   (a POSIX specification or another spelling included): after 212 every stock and GL
--                                   write of the organization is refused (no UTC fallback, decision E7)
--   ORG_CALENDAR_TIMEZONE_MISMATCH  a 206 calendar version names a zone other than the organization's: refused after 212
--   SLE_BIN_QTY_MISMATCH            SUM(actual_qty) of every stock ledger row of a product and warehouse <> bins.actual_qty
--   SLE_BIN_VALUE_MISMATCH          SUM(stock_value_difference) of every row <> bins.stock_value
--                                   (both: the 212 as-of balance is that sum; side = both | sle_only | bin_only)
--   SLE_CANCELLED_WITHOUT_REVERSAL  cancelled rows of a voucher, product and warehouse with no active reversal row there
--   SLE_REVERSAL_MISMATCH           reversal rows that do not offset the cancelled rows (quantity or value)
--   SLE_REVERSAL_DUPLICATE          more reversal rows than cancelled rows for a voucher, product and warehouse
--   SLE_REVERSAL_WITHOUT_ORIGINAL   reversal rows with no cancelled row of the same voucher, product and warehouse
--   INVENTORY_LEGACY_LEDGER_PRESENT public.inventory_ledger exists: the reconciliation reads it BEFORE the stock ledger,
--                                   so 212's stock-ledger change is not what the report shows (decide before applying)
-- Information (attached to the application record; no correction):
--   ORG_NEGATIVE_OFFSET             current UTC offset below zero (§4.4)
--   ORG_TIMEZONE_HAS_DST            January and July offsets differ (ordering is protected by entry_seq)
--   SLE_SAME_INSTANT_TIES           groups of rows of one product and warehouse with the same posting_datetime
--   SLE_BACKDATED_AFTER_LATER       rows entered after a row of the same product and warehouse with a later posting
--                                   date: their as-of results for earlier dates change with 212 (a correction)
--   SLE_CREATED_AT_NULL             rows without created_at
--   SLE_LATE_UTC_WINDOW             rows whose posting_date is the UTC day of created_at while the local day differs
--                                   (the "today" default before 212), per organization and month
--   GL_DEFAULT_DATED_ROWS           entries whose entry_date is the UTC day of created_at while the local day differs
WITH org AS (
  -- One criterion for a usable zone, the same as 212's helper (wardah_internal.org_timezone_name_212), its freeze
  -- trigger and the 204/206 writers: the name with blanks trimmed is a name in pg_timezone_names. AT TIME ZONE alone
  -- would also accept POSIX specifications ('UTC+3') and other spellings ('asia/riyadh'): both are reported here.
  SELECT o.id, o.timezone, NULLIF(btrim(o.timezone), '') AS tz,
         EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name = NULLIF(btrim(o.timezone), '')) AS tz_ok
  FROM public.organizations o
), sle AS (
  SELECT s.org_id, s.product_id, s.warehouse_id, sum(s.actual_qty) AS qty, sum(s.stock_value_difference) AS value,
         count(*) AS rows_
  FROM public.stock_ledger_entries s GROUP BY 1, 2, 3
), sle_bin AS (
  SELECT COALESCE(s.org_id, b.org_id) AS org_id, COALESCE(s.product_id, b.product_id) AS product_id,
         COALESCE(s.warehouse_id, b.warehouse_id) AS warehouse_id,
         CASE WHEN s.org_id IS NULL THEN 'bin_only' WHEN b.id IS NULL THEN 'sle_only' ELSE 'both' END AS side,
         COALESCE(s.qty, 0) AS sle_qty, COALESCE(s.value, 0) AS sle_value,
         COALESCE(b.actual_qty, 0) AS bin_qty, COALESCE(b.stock_value, 0) AS bin_value
  FROM sle s
  FULL JOIN public.bins b ON b.org_id = s.org_id AND b.product_id = s.product_id AND b.warehouse_id = s.warehouse_id
), cancelled AS (
  SELECT s.org_id, s.voucher_type, s.voucher_id, s.product_id, s.warehouse_id, count(*) AS n,
         sum(s.actual_qty) AS qty, sum(s.stock_value_difference) AS value
  FROM public.stock_ledger_entries s WHERE s.is_cancelled IS TRUE GROUP BY 1, 2, 3, 4, 5
), reversal AS (
  SELECT s.org_id, s.voucher_id, s.product_id, s.warehouse_id, count(*) AS n,
         sum(s.actual_qty) AS qty, sum(s.stock_value_difference) AS value
  FROM public.stock_ledger_entries s
  WHERE s.voucher_type = 'Stock Adjustment Reversal' AND s.is_cancelled IS NOT TRUE GROUP BY 1, 2, 3, 4
), pairs AS (
  SELECT COALESCE(c.org_id, r.org_id) AS org_id, COALESCE(c.voucher_id, r.voucher_id) AS voucher_id,
         COALESCE(c.product_id, r.product_id) AS product_id, COALESCE(c.warehouse_id, r.warehouse_id) AS warehouse_id,
         c.voucher_type, c.n AS c_n, c.qty AS c_qty, c.value AS c_value, r.n AS r_n, r.qty AS r_qty, r.value AS r_value
  FROM cancelled c
  FULL JOIN reversal r ON r.org_id = c.org_id AND r.voucher_id = c.voucher_id AND r.product_id = c.product_id
                      AND r.warehouse_id = c.warehouse_id AND c.voucher_type = 'Stock Adjustment'
), findings AS (
  SELECT 'ORG_TIMEZONE_INVALID' AS finding, o.id AS org_id, 'organization' AS subject,
         jsonb_build_object('timezone', o.timezone) AS detail
  FROM org o WHERE o.tz IS NULL OR NOT o.tz_ok
  UNION ALL
  SELECT 'ORG_CALENDAR_TIMEZONE_MISMATCH', c.org_id, 'calendar ' || c.id,
         jsonb_build_object('calendar_timezone', c.timezone, 'organization_timezone', o.timezone,
                            'version_no', c.version_no, 'effective_from', c.effective_from)
  FROM wardah_internal.mfg_period_calendars_206 c JOIN org o ON o.id = c.org_id
  WHERE c.timezone IS DISTINCT FROM o.tz
  UNION ALL
  SELECT 'SLE_BIN_QTY_MISMATCH', x.org_id, 'product ' || x.product_id || ' warehouse ' || x.warehouse_id,
         jsonb_build_object('side', x.side, 'sle_qty', x.sle_qty, 'bin_qty', x.bin_qty, 'difference', x.sle_qty - x.bin_qty)
  FROM sle_bin x WHERE abs(x.sle_qty - x.bin_qty) > 0.000001
  UNION ALL
  SELECT 'SLE_BIN_VALUE_MISMATCH', x.org_id, 'product ' || x.product_id || ' warehouse ' || x.warehouse_id,
         jsonb_build_object('side', x.side, 'sle_value', x.sle_value, 'bin_value', x.bin_value,
                            'difference', x.sle_value - x.bin_value)
  FROM sle_bin x WHERE abs(x.sle_value - x.bin_value) >= 0.005
  UNION ALL
  SELECT 'SLE_CANCELLED_WITHOUT_REVERSAL', p.org_id, p.voucher_type || ' ' || p.voucher_id || ' product ' || p.product_id
         || ' warehouse ' || p.warehouse_id,
         jsonb_build_object('cancelled_rows', p.c_n, 'cancelled_qty', p.c_qty, 'cancelled_value', p.c_value)
  FROM pairs p WHERE p.c_n IS NOT NULL AND p.r_n IS NULL
  UNION ALL
  SELECT 'SLE_REVERSAL_MISMATCH', p.org_id, 'Stock Adjustment ' || p.voucher_id || ' product ' || p.product_id
         || ' warehouse ' || p.warehouse_id,
         jsonb_build_object('cancelled_qty', p.c_qty, 'reversal_qty', p.r_qty, 'cancelled_value', p.c_value,
                            'reversal_value', p.r_value, 'qty_net', p.c_qty + p.r_qty, 'value_net', p.c_value + p.r_value)
  FROM pairs p WHERE p.c_n IS NOT NULL AND p.r_n IS NOT NULL
    AND (abs(p.c_qty + p.r_qty) > 0.000001 OR abs(p.c_value + p.r_value) >= 0.005)
  UNION ALL
  SELECT 'SLE_REVERSAL_DUPLICATE', p.org_id, 'Stock Adjustment ' || p.voucher_id || ' product ' || p.product_id
         || ' warehouse ' || p.warehouse_id,
         jsonb_build_object('cancelled_rows', p.c_n, 'reversal_rows', p.r_n)
  FROM pairs p WHERE p.c_n IS NOT NULL AND p.r_n > p.c_n
  UNION ALL
  SELECT 'SLE_REVERSAL_WITHOUT_ORIGINAL', p.org_id, 'Stock Adjustment ' || p.voucher_id || ' product ' || p.product_id
         || ' warehouse ' || p.warehouse_id,
         jsonb_build_object('reversal_rows', p.r_n, 'reversal_qty', p.r_qty, 'reversal_value', p.r_value)
  FROM pairs p WHERE p.c_n IS NULL
  UNION ALL
  SELECT 'INVENTORY_LEGACY_LEDGER_PRESENT', NULL::uuid, 'public.inventory_ledger', jsonb_build_object(
           'note', 'rpc_subledger_gl_reconciliation reads this table before stock_ledger_entries')
  WHERE to_regclass('public.inventory_ledger') IS NOT NULL
  UNION ALL
  SELECT 'ORG_NEGATIVE_OFFSET', o.id, 'organization', jsonb_build_object('timezone', o.timezone, 'utc_offset', z.utc_offset::text)
  FROM org o JOIN pg_catalog.pg_timezone_names z ON z.name = o.tz WHERE z.utc_offset < interval '0'
  UNION ALL
  SELECT 'ORG_TIMEZONE_HAS_DST', o.id, 'organization', jsonb_build_object('timezone', o.timezone)
  FROM org o WHERE o.tz_ok AND o.tz IS NOT NULL
    AND (timestamptz '2026-01-15 12:00+00' AT TIME ZONE o.tz) - timestamp '2026-01-15 12:00'
        <> (timestamptz '2026-07-15 12:00+00' AT TIME ZONE o.tz) - timestamp '2026-07-15 12:00'
  UNION ALL
  SELECT 'SLE_SAME_INSTANT_TIES', t.org_id, 'stock ledger', jsonb_build_object('groups', count(*), 'rows', sum(t.n))
  FROM (SELECT s.org_id, count(*) AS n FROM public.stock_ledger_entries s
        GROUP BY s.org_id, s.product_id, s.warehouse_id, s.posting_datetime HAVING count(*) > 1) t
  GROUP BY t.org_id
  UNION ALL
  SELECT 'SLE_BACKDATED_AFTER_LATER', s.org_id, 'stock ledger', jsonb_build_object('rows', count(*))
  FROM public.stock_ledger_entries s
  WHERE EXISTS (SELECT 1 FROM public.stock_ledger_entries e
                WHERE e.org_id = s.org_id AND e.product_id = s.product_id AND e.warehouse_id = s.warehouse_id
                  AND e.created_at < s.created_at AND e.posting_date > s.posting_date)
  GROUP BY s.org_id
  UNION ALL
  SELECT 'SLE_CREATED_AT_NULL', s.org_id, 'stock ledger', jsonb_build_object('rows', count(*))
  FROM public.stock_ledger_entries s WHERE s.created_at IS NULL GROUP BY s.org_id
  UNION ALL
  SELECT 'SLE_LATE_UTC_WINDOW', s.org_id, 'month ' || to_char(s.posting_date, 'YYYY-MM'), jsonb_build_object('rows', count(*))
  FROM public.stock_ledger_entries s JOIN org o ON o.id = s.org_id AND o.tz_ok AND o.tz IS NOT NULL
  WHERE s.posting_date = (s.created_at AT TIME ZONE 'UTC')::date
    AND (s.created_at AT TIME ZONE o.tz)::date <> (s.created_at AT TIME ZONE 'UTC')::date
  GROUP BY s.org_id, to_char(s.posting_date, 'YYYY-MM')
  UNION ALL
  SELECT 'GL_DEFAULT_DATED_ROWS', e.org_id, 'gl entries', jsonb_build_object('rows', count(*))
  FROM public.gl_entries e JOIN org o ON o.id = e.org_id AND o.tz_ok AND o.tz IS NOT NULL
  WHERE e.entry_date = (e.created_at AT TIME ZONE 'UTC')::date
    AND (e.created_at AT TIME ZONE o.tz)::date <> (e.created_at AT TIME ZONE 'UTC')::date
  GROUP BY e.org_id
)
SELECT finding, org_id, subject, detail::text FROM findings ORDER BY finding, org_id NULLS FIRST, subject;
