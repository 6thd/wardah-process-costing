#!/usr/bin/env bash
# Migration 212 readiness report acceptance: seeds one example of every finding (committed, in separate transactions so
# created_at differs), runs docs/db/org-local-date-212/readiness_212.sql read-only, and requires exactly the expected
# rows for the seeded organizations. Checks in particular:
#   - quantity and value use separate tolerances: a bin quantity off by 0.00001 is a quantity finding only; a value off
#     by 0.01 (one halala) is a value finding; a value off by 0.004 is not reported;
#   - both sides are compared when one is missing (stock ledger rows without a bin, a bin without stock ledger rows);
#   - cancelled rows and reversal rows: a correct cancel is silent; missing, non-offsetting (by one halala), duplicate
#     and orphan reversals are each reported;
#   - the legacy inventory_ledger table is reported when present.
# Usage: PGDATABASE=<db through 212> bash acceptance_212_readiness.sh   (creates and drops one database from it).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPORT=${READINESS_212:-$HERE/../../../docs/db/org-local-date-212/readiness_212.sql}
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_r212"
OUT=$(mktemp -d)
U=52120212-0000-0000-0000-0000000000e9
RS=52120212-0000-0000-0000-0000000000e1   # stock findings (Asia/Riyadh)
WH=52120212-0000-0000-0000-0000000000ef
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
q() { psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" "$@"; }
P() { printf '52120212-0000-0000-0000-0000000001%02d' "$1"; }   # product n

q <<SQL > "$OUT/seed.out"
INSERT INTO auth.users (id, email) VALUES ('$U', 'r@ap212.example.test');
INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('$RS', 'AP212R stock', 'AP212R-S', 'Asia/Riyadh'),
  ('52120212-0000-0000-0000-0000000000e2', 'AP212R invalid', 'AP212R-I', 'Mars/Olympus'),
  ('52120212-0000-0000-0000-0000000000e3', 'AP212R blank', 'AP212R-B', ' '),
  ('52120212-0000-0000-0000-0000000000e4', 'AP212R calendar', 'AP212R-C', 'Asia/Riyadh'),
  ('52120212-0000-0000-0000-0000000000e5', 'AP212R Los Angeles', 'AP212R-L', 'America/Los_Angeles'),
  ('52120212-0000-0000-0000-0000000000e6', 'AP212R GMT+5', 'AP212R-G', 'Etc/GMT+5'),
  -- Review R2: one criterion (trimmed name in pg_timezone_names). A POSIX specification and another spelling are
  -- accepted by AT TIME ZONE but invalid; a padded listed name is valid (the 204/206 writers trim too).
  ('52120212-0000-0000-0000-0000000000e7', 'AP212R POSIX', 'AP212R-X', 'UTC+3'),
  ('52120212-0000-0000-0000-0000000000e8', 'AP212R spelling', 'AP212R-S2', 'asia/riyadh'),
  ('52120212-0000-0000-0000-0000000000e9', 'AP212R padded', 'AP212R-PD', ' Asia/Riyadh ');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin) VALUES
  ('$U', '$RS', 'admin', true, true), ('$U', '52120212-0000-0000-0000-0000000000e4', 'admin', true, true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES ('$WH', '$RS', 'AP212R-W', 'W');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT ('52120212-0000-0000-0000-0000000001' || lpad(n::text, 2, '0'))::uuid, '$RS', 'AP212R-P' || n, 'P' || n,
       (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM generate_series(1, 14) n;
-- C: a calendar, then (as an operator outside 212 could have done before it) a different organization zone.
SET request.jwt.claim.sub = '$U';
SELECT public.rpc_add_mfg_period_calendar_206('52120212-0000-0000-0000-0000000000e4', '2026-01-01', 'ap212r');
ALTER TABLE public.organizations DISABLE TRIGGER USER;
UPDATE public.organizations SET timezone = 'Asia/Dubai' WHERE id = '52120212-0000-0000-0000-0000000000e4';
ALTER TABLE public.organizations ENABLE TRIGGER USER;
SQL

as_u="SET request.jwt.claim.sub = '$U';"
inc() { q -c "$as_u" -c "SELECT public.wardah_apply_stock_incoming('$RS', '$(P "$1")', '$WH', $2, $3, 'Manual Stock Movement', gen_random_uuid(), 'R-$1', '$4')" > /dev/null; }
# Raw stock ledger rows (operator inserts): product, voucher type, voucher id, qty, value, cancelled
raw() { q -c "INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date, actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, is_cancelled, docstatus, org_id) VALUES ('$2', '$3', 'R-raw', '$(P "$1")', '$WH', '2026-11-29', $4, 0, 0, 0, $5, $6, 1, '$RS')"; }

inc 1 10 10 2026-11-25                         # P1  clean
inc 2 10 10 2026-11-25                         # P2  bin value +0.01   -> value finding only
inc 3 10 10 2026-11-25                         # P3  bin qty +0.00001  -> quantity finding only
inc 4 10 10 2026-11-25                         # P4  bin value +0.004  -> no finding (below one halala)
q -c "UPDATE public.bins SET stock_value = stock_value + 0.01 WHERE product_id = '$(P 2)'" \
  -c "UPDATE public.bins SET actual_qty = actual_qty + 0.00001 WHERE product_id = '$(P 3)'" \
  -c "UPDATE public.bins SET stock_value = stock_value + 0.004 WHERE product_id = '$(P 4)'"
raw 5 'Manual Stock Movement' 52120212-0000-0000-0000-000000000205 5 50 false   # P5 stock ledger without a bin
q -c "INSERT INTO public.bins (org_id, product_id, warehouse_id, actual_qty, valuation_rate, stock_value) VALUES ('$RS', '$(P 6)', '$WH', 3, 10, 30)"  # P6 bin without rows
# P7: a correct cancel (silent).
q -c "$as_u" -c "SELECT public.rpc_submit_stock_adjustment((public.rpc_create_stock_adjustment(jsonb_build_object('org_id', '$RS', 'adjustment_type', 'PHYSICAL_COUNT', 'reason', 'r', 'warehouse_id', '$WH', 'adjustment_date', '2026-11-26', 'posting_date', '2026-11-26', 'requires_approval', false, 'items', jsonb_build_array(jsonb_build_object('product_id', '$(P 7)', 'warehouse_id', '$WH', 'current_qty', 0, 'new_qty', 4, 'difference_qty', 4, 'current_rate', 0, 'new_rate', 0, 'value_difference', 0))))->>'adjustment_id')::uuid)" > /dev/null
q -c "$as_u" -c "SELECT public.rpc_cancel_stock_adjustment(id, 'r') FROM public.stock_adjustments WHERE org_id = '$RS'" > /dev/null
# P8 cancelled without reversal; P9 reversal one halala short; P10 two reversals; P11 reversal without original.
# (Operator rows without an adjustment line: the 187 source-line trigger is set aside for these inserts only.)
q -c 'ALTER TABLE public.stock_ledger_entries DISABLE TRIGGER trg_sle_stock_adjustment_source_line_v187'
raw 8  'Stock Adjustment' 52120212-0000-0000-0000-000000000208 2 20 true
raw 9  'Stock Adjustment' 52120212-0000-0000-0000-000000000209 2 20 true
raw 9  'Stock Adjustment Reversal' 52120212-0000-0000-0000-000000000209 -2 -19.99 false
raw 10 'Stock Adjustment' 52120212-0000-0000-0000-000000000210 2 20 true
# P10's two reversals in one statement: they also share posting_datetime (a tie).
q -c "INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date, actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, is_cancelled, docstatus, org_id) SELECT 'Stock Adjustment Reversal', '52120212-0000-0000-0000-000000000210', 'R-raw', '$(P 10)', '$WH', '2026-11-29', -2, 0, 0, 0, -20, false, 1, '$RS' FROM generate_series(1, 2)"
raw 11 'Stock Adjustment Reversal' 52120212-0000-0000-0000-000000000211 -2 -20 false
q -c 'ALTER TABLE public.stock_ledger_entries ENABLE TRIGGER trg_sle_stock_adjustment_source_line_v187'
# P12: a backdated receipt entered after a later-dated one.
inc 12 1 10 2026-11-30
inc 12 1 10 2026-11-20
# P13 / GL: rows dated by the UTC "today" default at 22:00 UTC (01:00 the next day in Riyadh).
q -c "INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date, actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference, docstatus, org_id, created_at) VALUES ('Manual Stock Movement', gen_random_uuid(), 'R-13', '$(P 13)', '$WH', '2026-11-30', 0, 0, 0, 0, 0, 1, '$RS', '2026-11-30 22:00+00')"
q -c "INSERT INTO public.gl_entries (org_id, entry_number, entry_date, entry_type, description, status, journal_origin, created_at) VALUES ('$RS', 'AP212R-GL', '2026-11-30', 'manual', 'r', 'draft', 'system', '2026-11-30 22:00+00')"

run_report() { psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT"; }
run_report | grep '52120212-0000-0000-0000-0000000000e' > "$OUT/got.txt" || true
# Ties: rows of one product inserted in one transaction share posting_datetime (P10's two reversals); only presence is
# checked, as the 212 local posting_time of the other rows depends on the run.
grep -q "^SLE_SAME_INSTANT_TIES|$RS|" "$OUT/got.txt"
grep -v '^SLE_SAME_INSTANT_TIES|' "$OUT/got.txt" | sed -E 's/52120212-0000-0000-0000-0000000001([0-9]{2})/P\1/g; s/52120212-0000-0000-0000-0000000000e([0-9])/O\1/g; s/52120212-0000-0000-0000-0000000002([0-9]{2})/V\1/g; s/52120212-0000-0000-0000-0000000000ef/W/g' \
  | sed -E 's/calendar [0-9a-f-]{36}/calendar <id>/' > "$OUT/got_norm.txt"
cat > "$OUT/want.txt" <<'EOF'
GL_DEFAULT_DATED_ROWS|O1|gl entries|{"rows": 1}
ORG_CALENDAR_TIMEZONE_MISMATCH|O4|calendar <id>|{"version_no": 1, "effective_from": "2026-01-01", "calendar_timezone": "Asia/Riyadh", "organization_timezone": "Asia/Dubai"}
ORG_NEGATIVE_OFFSET|O5|organization|{"timezone": "America/Los_Angeles", "utc_offset": "-08:00:00"}
ORG_NEGATIVE_OFFSET|O6|organization|{"timezone": "Etc/GMT+5", "utc_offset": "-05:00:00"}
ORG_TIMEZONE_HAS_DST|O5|organization|{"timezone": "America/Los_Angeles"}
ORG_TIMEZONE_INVALID|O2|organization|{"timezone": "Mars/Olympus"}
ORG_TIMEZONE_INVALID|O3|organization|{"timezone": " "}
ORG_TIMEZONE_INVALID|O7|organization|{"timezone": "UTC+3"}
ORG_TIMEZONE_INVALID|O8|organization|{"timezone": "asia/riyadh"}
SLE_BACKDATED_AFTER_LATER|O1|stock ledger|{"rows": 1}
SLE_BIN_QTY_MISMATCH|O1|product P03 warehouse W|{"side": "both", "bin_qty": 10.000010, "sle_qty": 10.000000, "difference": -0.000010}
SLE_BIN_QTY_MISMATCH|O1|product P05 warehouse W|{"side": "sle_only", "bin_qty": 0, "sle_qty": 5.000000, "difference": 5.000000}
SLE_BIN_QTY_MISMATCH|O1|product P06 warehouse W|{"side": "bin_only", "bin_qty": 3.000000, "sle_qty": 0, "difference": -3.000000}
SLE_BIN_QTY_MISMATCH|O1|product P08 warehouse W|{"side": "sle_only", "bin_qty": 0, "sle_qty": 2.000000, "difference": 2.000000}
SLE_BIN_QTY_MISMATCH|O1|product P10 warehouse W|{"side": "sle_only", "bin_qty": 0, "sle_qty": -2.000000, "difference": -2.000000}
SLE_BIN_QTY_MISMATCH|O1|product P11 warehouse W|{"side": "sle_only", "bin_qty": 0, "sle_qty": -2.000000, "difference": -2.000000}
SLE_BIN_VALUE_MISMATCH|O1|product P02 warehouse W|{"side": "both", "bin_value": 100.0100, "sle_value": 100.0000, "difference": -0.0100}
SLE_BIN_VALUE_MISMATCH|O1|product P05 warehouse W|{"side": "sle_only", "bin_value": 0, "sle_value": 50.0000, "difference": 50.0000}
SLE_BIN_VALUE_MISMATCH|O1|product P06 warehouse W|{"side": "bin_only", "bin_value": 30.0000, "sle_value": 0, "difference": -30.0000}
SLE_BIN_VALUE_MISMATCH|O1|product P08 warehouse W|{"side": "sle_only", "bin_value": 0, "sle_value": 20.0000, "difference": 20.0000}
SLE_BIN_VALUE_MISMATCH|O1|product P09 warehouse W|{"side": "sle_only", "bin_value": 0, "sle_value": 0.0100, "difference": 0.0100}
SLE_BIN_VALUE_MISMATCH|O1|product P10 warehouse W|{"side": "sle_only", "bin_value": 0, "sle_value": -20.0000, "difference": -20.0000}
SLE_BIN_VALUE_MISMATCH|O1|product P11 warehouse W|{"side": "sle_only", "bin_value": 0, "sle_value": -20.0000, "difference": -20.0000}
SLE_CANCELLED_WITHOUT_REVERSAL|O1|Stock Adjustment V08 product P08 warehouse W|{"cancelled_qty": 2.000000, "cancelled_rows": 1, "cancelled_value": 20.0000}
SLE_LATE_UTC_WINDOW|O1|month 2026-11|{"rows": 1}
SLE_REVERSAL_DUPLICATE|O1|Stock Adjustment V10 product P10 warehouse W|{"reversal_rows": 2, "cancelled_rows": 1}
SLE_REVERSAL_MISMATCH|O1|Stock Adjustment V09 product P09 warehouse W|{"qty_net": 0.000000, "value_net": 0.0100, "reversal_qty": -2.000000, "cancelled_qty": 2.000000, "reversal_value": -19.9900, "cancelled_value": 20.0000}
SLE_REVERSAL_MISMATCH|O1|Stock Adjustment V10 product P10 warehouse W|{"qty_net": -2.000000, "value_net": -20.0000, "reversal_qty": -4.000000, "cancelled_qty": 2.000000, "reversal_value": -40.0000, "cancelled_value": 20.0000}
SLE_REVERSAL_WITHOUT_ORIGINAL|O1|Stock Adjustment V11 product P11 warehouse W|{"reversal_qty": -2.000000, "reversal_rows": 1, "reversal_value": -20.0000}
EOF
diff -u "$OUT/want.txt" "$OUT/got_norm.txt"

# The legacy inventory_ledger table, when present, is reported (in a rolled-back transaction).
psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/legacy.txt" <<SQL
BEGIN;
CREATE TABLE public.inventory_ledger (id int);
\i $REPORT
ROLLBACK;
SQL
grep -q '^INVENTORY_LEGACY_LEDGER_PRESENT||public.inventory_ledger|' "$OUT/legacy.txt"
if grep -q '^INVENTORY_LEGACY_LEDGER_PRESENT' "$OUT/got.txt"; then echo "legacy ledger reported without the table"; exit 1; fi
dropdb "$DB"
echo ORG_LOCAL_DATE_212_READINESS_OK
