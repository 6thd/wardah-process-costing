#!/usr/bin/env bash
# Migration 214, review 2026-12-07: real-session tests (two sessions each, both orders where the order matters).
#   W  (P3) a new warehouse INSERT racing the cutover. The warehouse guard reads the cutover state only after taking
#      the organization gate FOR SHARE, so:
#        Wa insert first: the cutover (gate FOR UPDATE) waits for the insert to commit, then sees the warehouse and
#           gives its account an opening;
#        Wb cutover first: the insert waits for the cutover to commit, then sees mode p2 and is refused
#           CUTOVER_OPENING_MISSING (its account 1398 is historical: a journal line before the cutover date).
#      In both orders: no warehouse ends linked to a historical account without an opening, and the waiting session
#      is proven blocked by the other one (pg_blocking_pids) while it waits.
#   Y10 the rounding-year close under concurrency (design §9 Y10):
#        a1 a 210 period status change first (reopen of a month, row lock held), the close waits, then is refused
#           ROUNDING_YEAR_PERIODS_OPEN;  a2 the close first, the 210 change waits, then applies to the new state;
#        b  two closes of the same year: the second waits on the gate, then is refused ROUNDING_YEAR_ALREADY_CLOSED;
#           one close event for the cycle;
#        c1 a 214 movement first (gate FOR SHARE held), the close waits, then is refused (the movement's period is
#           open); c2 the close first, the movement waits on the gate, then is refused ROUNDING_YEAR_CLOSED / PERIOD_CLOSED.
#   Y11 the registered poster across two real transactions: an event committed by one transaction cannot be posted
#      by another (PERIOD_END_EVENT_NOT_IN_TRANSACTION), nor can its entry be forged there.
# The cutover is entered by a fixture (the cutover RPC refuses CUTOVER_WRITERS_NOT_CONVERTED in 214) that does what the
# cutover will do about locks: the gate FOR UPDATE first, then the openings from the sources read under it.
# Usage: PGDATABASE=<db through 214> bash acceptance_214_sessions.sh   (creates and drops databases from it).
#        S214_CASES="Wa" or "Wb" runs only that order (CI shows the RED half of each on the 214 body of 0519c0b7).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
T="${SRC}_s214t"
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1
U1=52140214-0000-0000-0000-000000000a01   # issuer
U4=52140214-0000-0000-0000-000000000a04   # rounding close + reopen, periods close + reopen (explicit, added below)
A1398=52140214-0000-0000-0000-000000001398
CASES=${S214_CASES:-all}
fail() { echo "S214_FAIL: $*"; echo "(session outputs in $OUT)"; exit 1; }

dropdb --if-exists "$T" >/dev/null 2>&1
createdb -T "$SRC" "$T"
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$T" --single-transaction ) > "$OUT/fixture.out" 2>&1 <<SQL || { cat "$OUT/fixture.out"; fail fixture; }
\i acceptance_214_fixtures.sql
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code)
VALUES ('$G', 'ROUNDING_DIFFERENCE', '5990', '5990');
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT '52140214-0000-0000-0000-0000000000c4', p.id FROM public.permissions p
WHERE p.permission_key IN ('accounting.periods.close', 'accounting.periods.reopen');
-- The previous year's months (the history date may fall in it).
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT '$G', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d, (d + interval '1 month' - interval '1 day')::date,
       extract(year FROM d)::int, 'open'
FROM generate_series(make_date(current_setting('f.y')::int - 1, 1, 1), make_date(current_setting('f.y')::int - 1, 12, 1), interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;
-- As after ق9 (test database only; the 214 hook answers false, acceptance Y14).
CREATE OR REPLACE FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS \$fn\$ SELECT true \$fn\$;
-- 1398: an inventory account with a posted journal line three days before the cutover date (historical, ت8-و).
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance)
VALUES ('$A1398', '$G', '1398', 'Inventory C', 'ASSET', 'inventory', 'DEBIT');
DO \$je\$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '$G', 'S214-H', current_setting('f.l')::date - 3, 'manual', 'draft', 50, 50);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
    ('$G', '$G', v, 1, '$A1398', 50, 0), ('$G', '$G', v, 2, '52140214-0000-0000-0000-000000003200', 0, 50);
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
\$je\$;
SQL

as_user() { # $1 user, $2 application_name: SQL prefix of a member session
  printf "SET application_name = '%s'; BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true); SELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true); SET LOCAL ROLE authenticated; " "$2" "$1" "$1"
}
# The cutover fixture: gate FOR UPDATE first; openings read under it; then (after an optional hold) the cutover row.
cutover_sql() { # $1 seconds held between the openings and the commit
  cat <<SQL
SET application_name = 'cut214';
BEGIN;
SELECT 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = '$G' FOR UPDATE;
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before)
SELECT '$G', a.acc, 'inventory', COALESCE(sum(round(b.stock_value, 2)), 0), 0
FROM (SELECT DISTINCT inventory_account_id AS acc FROM public.warehouses WHERE org_id = '$G' AND inventory_account_id IS NOT NULL) a
LEFT JOIN public.warehouses w ON w.org_id = '$G' AND w.inventory_account_id = a.acc
LEFT JOIN public.bins b ON b.warehouse_id = w.id
GROUP BY a.acc;
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before)
SELECT '$G', '52140214-0000-0000-0000-000000001340', 'wip', COALESCE(sum(round(cost_material, 2)), 0), 0
FROM public.stage_wip_log WHERE org_id = '$G';
SELECT pg_sleep($1);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq)
SELECT '$G', (now() AT TIME ZONE 'Asia/Riyadh')::date, max(entry_seq) FROM public.stock_ledger_entries;
COMMIT;
SQL
}
# Session C: is the session named $1 (active) blocked by the session named $2?
blocked_by() {
  psql -X -At -d "$1" -c "SELECT EXISTS (SELECT 1 FROM pg_stat_activity w, pg_stat_activity h
    WHERE w.application_name = '$2' AND h.application_name = '$3' AND w.state = 'active' AND h.pid = ANY (pg_blocking_pids(w.pid)))"
}
invariant_no_missing_link() { # $1 db: no warehouse in p2 linked to a historical account without an opening
  psql -X -At -d "$1" -c "SELECT count(*) FROM public.warehouses w WHERE w.org_id = '$G' AND w.inventory_account_id IS NOT NULL
    AND EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = '$G')
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = '$G' AND o.account_id = w.inventory_account_id)
    AND wardah_internal.inventory_gl_account_historical_214('$G', w.inventory_account_id)"
}
WH_INSERT="INSERT INTO public.warehouses (org_id, code, name, inventory_account_id) VALUES ('$G', 'S214-WX', 'Raw X', '$A1398')"

# ---------------------------------------------------------------------------------------------------------------
# Wa: the warehouse insert first (held 4 s), the cutover second.
# ---------------------------------------------------------------------------------------------------------------
if [ "$CASES" = all ] || [ "$CASES" = Wa ]; then
DB="${SRC}_s214a"; dropdb --if-exists "$DB" >/dev/null 2>&1; createdb -T "$T" "$DB"
psql -X -q -At -d "$DB" -c "SET application_name = 'wh214'" -c "BEGIN; $WH_INSERT; SELECT pg_sleep(4); COMMIT;" > "$OUT/wa.wh" 2>&1 &
a=$!
sleep 1
cutover_sql 0 | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/wa.cut" 2>&1 &
b=$!
sleep 1.5
[ "$(blocked_by "$DB" cut214 wh214)" = t ] || fail "Wa the cutover was not blocked by the uncommitted warehouse insert"
rc=0; wait "$a" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/wa.wh"; fail "Wa warehouse insert failed"; }
rc=0; wait "$b" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/wa.cut"; fail "Wa cutover failed"; }
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM wardah_internal.inventory_gl_openings_214 WHERE account_id = '$A1398'")" = 1 ] \
  || fail "Wa the cutover did not see the warehouse committed before it (no opening for 1398)"
[ "$(invariant_no_missing_link "$DB")" = 0 ] || fail "Wa a warehouse is linked to a historical account without opening"
echo "PASS S214 Wa insert first: the cutover waited on the gate, then gave 1398 its opening; no historical link without opening"
dropdb "$DB"
fi
[ "$CASES" = Wa ] && { dropdb "$T"; echo ISSUE_GL_POSTING_214_SESSIONS_WA_OK; exit 0; }

# ---------------------------------------------------------------------------------------------------------------
# Wb: the cutover first (gate held 4 s after reading the openings), the warehouse insert second.
# ---------------------------------------------------------------------------------------------------------------
DB="${SRC}_s214b"; dropdb --if-exists "$DB" >/dev/null 2>&1; createdb -T "$T" "$DB"
cutover_sql 4 | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/wb.cut" 2>&1 &
b=$!
sleep 1
psql -X -q -At -d "$DB" -c "SET application_name = 'wh214'" -c "BEGIN; $WH_INSERT; COMMIT;" > "$OUT/wb.wh" 2>&1 &
a=$!
sleep 1.5
[ "$(blocked_by "$DB" wh214 cut214)" = t ] || fail "Wb the warehouse insert was not blocked by the cutover holding the gate"
rc=0; wait "$b" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/wb.cut"; fail "Wb cutover failed"; }
wait "$a" || true
grep -q 'CUTOVER_OPENING_MISSING' "$OUT/wb.wh" || { cat "$OUT/wb.wh"; fail "Wb the insert after the cutover was not refused CUTOVER_OPENING_MISSING"; }
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.warehouses WHERE code = 'S214-WX'")" = 0 ] || fail "Wb the refused warehouse exists"
[ "$(invariant_no_missing_link "$DB")" = 0 ] || fail "Wb a warehouse is linked to a historical account without opening"
echo "PASS S214 Wb cutover first: the insert waited on the gate, then saw p2 and was refused CUTOVER_OPENING_MISSING"
[ "$CASES" = Wb ] && { dropdb "$DB"; dropdb "$T"; echo ISSUE_GL_POSTING_214_SESSIONS_WB_OK; exit 0; }

# ---------------------------------------------------------------------------------------------------------------
# Y10 on the Wb database (mode p2 now). Helpers: the close and a 210 status change as U4; a manual issue as U1.
# ---------------------------------------------------------------------------------------------------------------
Y=$(psql -X -At -d "$DB" -c "SELECT extract(year FROM (now() AT TIME ZONE 'Asia/Riyadh')::date)::int")
M=$(psql -X -At -d "$DB" -c "SELECT to_char((now() AT TIME ZONE 'Asia/Riyadh')::date, 'YYYY-MM')")
CLOSE="SELECT public.rpc_close_rounding_year_214('$G', $Y, '52140214-0000-0000-0000-000000003200', 'year end')"
REOPEN="SELECT public.rpc_reopen_rounding_year_214('$G', $Y, 'correction')"
set_year() { psql -X -q -d "$DB" -c "UPDATE public.accounting_periods SET status = '$1' WHERE org_id = '$G' AND fiscal_year = $Y AND status <> 'permanently_closed'"; }
closes() { psql -X -At -d "$DB" -c "SELECT count(*) FILTER (WHERE kind = 'close') || '/' || count(*) FILTER (WHERE kind = 'reopen') FROM wardah_internal.rounding_year_events_214 WHERE org_id = '$G' AND fiscal_year = $Y"; }
ISSUE="SELECT public.rpc_consume_material_event('52140214-0000-0000-0000-0000000003a1', '52140214-0000-0000-0000-0000000000e1', gen_random_uuid(), '[{\"item_id\":\"52140214-0000-0000-0000-0000000002f1\",\"reservation_id\":\"52140214-0000-0000-0000-0000000007a1\",\"warehouse_id\":\"52140214-0000-0000-0000-0000000000f1\",\"work_order_id\":\"52140214-0000-0000-0000-0000000004a1\",\"uom_id\":\"$(psql -X -At -d "$DB" -c "SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL")\",\"quantity\":0.1,\"consumption_type\":\"MANUAL\"}]'::jsonb)"
two() { # $1 label, $2 first SQL (as user $3), $4 second SQL (as user $5), $6 expected pattern for the second
  { printf '%s' "$(as_user "$3" first214)$2; SELECT pg_sleep(4); COMMIT;"; } | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/$1.1" 2>&1 &
  local p1=$!
  sleep 1
  { printf '%s' "$(as_user "$5" second214)$4; COMMIT;"; } | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/$1.2" 2>&1 &
  local p2=$!
  sleep 1.5
  [ "$(blocked_by "$DB" second214 first214)" = t ] || { cat "$OUT/$1.1" "$OUT/$1.2"; fail "$1 the second session was not waiting on the first"; }
  local rc=0; wait "$p1" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/$1.1"; fail "$1 first session failed"; }
  wait "$p2" || true
  grep -Eq "$6" "$OUT/$1.2" || { cat "$OUT/$1.2"; fail "$1 second session: expected /$6/"; }
}

# a1: 210 reopens the current month first (row lock held), the close waits on that period row, then sees it open.
set_year closed
two Y10a1 "SELECT public.rpc_set_period_status('$M', 'open', '$G')" "$U4" "$CLOSE" "$U4" 'ROUNDING_YEAR_PERIODS_OPEN'
[ "$(closes)" = 0/0 ] || fail "Y10a1 a close event was written"
echo "PASS S214 Y10a1 210 reopen first: the close waited, then was refused ROUNDING_YEAR_PERIODS_OPEN; no event"
# a2: the close first (gate and period rows held), the 210 change waits, then applies to the closed-year state.
set_year closed
two Y10a2 "$CLOSE" "$U4" "SELECT public.rpc_set_period_status('$M', 'open', '$G')" "$U4" '"changed" *: *true|"changed": true|changed.*true'
[ "$(closes)" = 1/0 ] || fail "Y10a2 expected one close event"
echo "PASS S214 Y10a2 close first: the 210 reopen waited, then applied to the new state (one close event)"
# b: two closes of the same year (after a reopen of the year): the second waits on the gate, then ALREADY_CLOSED.
set_year closed
printf '%s' "$(as_user "$U4" y)$REOPEN; COMMIT;" | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/y10b.reopen" 2>&1 || { cat "$OUT/y10b.reopen"; fail "Y10b reopen"; }
two Y10b "$CLOSE" "$U4" "$CLOSE" "$U4" 'ROUNDING_YEAR_ALREADY_CLOSED'
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM wardah_internal.rounding_year_events_214 WHERE org_id = '$G' AND fiscal_year = $Y AND kind = 'close' AND cycle_no = 2")" = 1 ] \
  || fail "Y10b expected exactly one close event for cycle 2"
echo "PASS S214 Y10b two concurrent closes: the second waited, then ROUNDING_YEAR_ALREADY_CLOSED; one close for the cycle"
# c1: a 214 movement first (gate FOR SHARE held; its month open), the close waits on the gate, then is refused.
printf '%s' "$(as_user "$U4" y)$REOPEN; COMMIT;" | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/y10c.reopen" 2>&1 || { cat "$OUT/y10c.reopen"; fail "Y10c reopen"; }
set_year closed
psql -X -q -d "$DB" -c "UPDATE public.accounting_periods SET status = 'open' WHERE org_id = '$G' AND period_code = '$M'"
N0=$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$G' AND gl_amount IS NOT NULL")
two Y10c1 "$ISSUE" "$U1" "$CLOSE" "$U4" 'ROUNDING_YEAR_PERIODS_OPEN'
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$G' AND gl_amount IS NOT NULL")" = $((N0 + 1)) ] \
  || fail "Y10c1 the movement did not commit with its gl_amount"
[ "$(closes)" = 2/2 ] || fail "Y10c1 a close event was written ($(closes))"
echo "PASS S214 Y10c1 movement first: the close waited on the gate, then was refused (its period open); the movement posted"
# c2: the close first (every period closed), the movement waits on the gate, then is refused.
set_year closed
N0=$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$G'")
two Y10c2 "$CLOSE" "$U4" "$ISSUE" "$U1" 'ROUNDING_YEAR_CLOSED|PERIOD_CLOSED'
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '$G'")" = "$N0" ] || fail "Y10c2 the refused movement left a row"
[ "$(closes)" = 3/2 ] || fail "Y10c2 expected one more close event ($(closes))"
echo "PASS S214 Y10c2 close first: the movement waited on the gate, then was refused; one close event"

# ---------------------------------------------------------------------------------------------------------------
# Y11 across two real transactions: the cycle-3 close event (with an entry, if the year has a balance) committed
# above; a later transaction can neither post an entry for it through the registered poster nor forge one.
# ---------------------------------------------------------------------------------------------------------------
EV=$(psql -X -At -d "$DB" -c "SELECT id FROM wardah_internal.rounding_year_events_214 WHERE org_id = '$G' ORDER BY event_seq DESC LIMIT 1")
test -n "$EV"
if psql -X -q -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/y11a.out" 2>&1 <<SQL
BEGIN;
SELECT wardah_internal.post_registered_period_end_entry('wardah_internal.rounding_year_events_214'::regclass, '$EV');
COMMIT;
SQL
then fail "Y11a a committed event was posted by a later transaction"; fi
grep -q 'PERIOD_END_EVENT_NOT_IN_TRANSACTION' "$OUT/y11a.out" || { cat "$OUT/y11a.out"; fail "Y11a wrong refusal"; }
echo "PASS S214 Y11a registered poster, event of an earlier transaction: PERIOD_END_EVENT_NOT_IN_TRANSACTION"
if psql -X -q -v ON_ERROR_STOP=1 -d "$DB" > "$OUT/y11b.out" 2>&1 <<SQL
BEGIN;
INSERT INTO public.gl_entries (org_id, entry_number, entry_date, entry_type, status, reference_type, reference_id, idempotency_key)
VALUES ('$G', 'S214-FORGED', make_date($Y, 12, 31), 'adjustment', 'draft', 'ROUNDING_YEAR_CLOSE', '$EV', 'rounding-year:$EV-forged');
COMMIT;
SQL
then fail "Y11b a forged rounding-year entry was accepted in a later transaction"; fi
grep -Eq 'ROUNDING_YEAR|PERIOD' "$OUT/y11b.out" || { cat "$OUT/y11b.out"; fail "Y11b wrong refusal"; }
echo "PASS S214 Y11b a later transaction cannot forge a ROUNDING_YEAR_CLOSE entry for the committed event"
[ "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM wardah_internal.inventory_gl_txn_markers_214")" = 0 ] || fail "markers left behind"
echo "PASS S214 no transaction marker left behind after the committed sessions"

dropdb "$DB"
dropdb "$T"
echo ISSUE_GL_POSTING_214_SESSIONS_OK
