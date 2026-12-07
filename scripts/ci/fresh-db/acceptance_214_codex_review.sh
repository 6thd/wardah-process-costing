#!/usr/bin/env bash
# Migration 214, Codex review of 7faf6fc1 (two P2 findings), RED on that body, GREEN after the fix.
#   K1 concurrent remaps of the same warehouse (real sessions, mode none). Session 1 remaps WA 1310 -> 1320 and holds
#      its transaction; session 2 remaps WA -> 1399 meanwhile. Session 2 read the account before the warehouse lock,
#      so on 7faf6fc1 it waited, then recorded old = 1310 although the transition replaced 1320. Now it re-reads under
#      the lock and is refused INVENTORY_REMAP_CONCURRENT_CHANGE: one event, warehouse on 1320.
#   K2 the same on WB with an EARLIER event date in session 2 (it would overwrite a later-dated remap): refused the same way.
#   K3 a partial return recorded before 214 (value x qty / quantity at six places: 0.061725 of an issue of 0.123450)
#      followed, after 214 is applied, by another return of 0.0001: on 7faf6fc1 the unrounded cumulative delta
#      (0.0617 - 0.061725 = -0.000025) was refused INVALID_STOCK_IN_VALUE. Now the return's value is rounded to 4 places:
#      0.0000; the completing return takes 0.0617; every post-214 return movement value equals its SLE svd; history
#      untouched.
# Usage: PGDATABASE=<db through 214> PG213=<db through 213> [MIG214=<214 file to apply for K3>] bash acceptance_214_codex_review.sh
#   Prints PASS/FAIL per check and CODEX214_REVIEW_OK at the end; exits 1 if any check failed (CI expects that on 7faf6fc1).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
B213=${PG213:?PG213 (a database through 213) is required}
MIG=${MIG214:-$HERE/../../../sql/migrations/214_material_issue_gl_posting.sql}
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1
U1=52140214-0000-0000-0000-000000000a01
U5=52140214-0000-0000-0000-000000000a05
WA=52140214-0000-0000-0000-0000000000f1
WB=52140214-0000-0000-0000-0000000000f2
A1320=52140214-0000-0000-0000-000000001320
A1399=52140214-0000-0000-0000-000000001399
FAILS=0
ok() { echo "PASS $1"; }
ko() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }

member() { # $1 user, $2 application_name
  printf "SET application_name = '%s'; BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true) \\\\g /dev/null\nSELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true) \\\\g /dev/null\nSET LOCAL ROLE authenticated;\n" "$2" "$1" "$1"
}
remap_sql() { # $1 app name, $2 warehouse, $3 new account, $4 date expression, $5 seconds held before COMMIT
  member "$U5" "$1"
  printf "SELECT public.rpc_remap_warehouse_inventory_account_214('%s', '%s', '%s', %s, 'codex review', gen_random_uuid()::text) \\\\g /dev/null\n" "$G" "$2" "$3" "$4"
  printf "SELECT pg_sleep(%s) \\\\g /dev/null\nCOMMIT;\n" "$5"
}
blocked_by() { # db, waiter app, holder app
  psql -X -At -d "$1" -c "SELECT EXISTS (SELECT 1 FROM pg_stat_activity w, pg_stat_activity h
    WHERE w.application_name = '$2' AND h.application_name = '$3' AND w.state = 'active' AND h.pid = ANY (pg_blocking_pids(w.pid)))"
}
race() { # $1 label, $2 warehouse, $3 account of session 1, $4 account of session 2, $5 date expression of session 2,
        # $6 account the warehouse must end on, $7 its old account
  local db="${SRC}_cx$1" a b rc waited WH=$2
  dropdb --if-exists "$db" >/dev/null 2>&1; createdb -T "$SRC" "$db"
  ( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$db" --single-transaction -f acceptance_214_fixtures.sql ) > "$OUT/$1.fx" 2>&1 \
    || { cat "$OUT/$1.fx"; echo "CODEX214_FIXTURE_FAILED"; exit 1; }
  remap_sql k1 "$WH" "$3" "(now() AT TIME ZONE 'Asia/Riyadh')::date" 4 | psql -X -q -At -v ON_ERROR_STOP=1 -d "$db" > "$OUT/$1.s1" 2>&1 &
  a=$!
  sleep 1
  remap_sql k2 "$WH" "$4" "$5" 0 | psql -X -q -At -v ON_ERROR_STOP=1 -d "$db" > "$OUT/$1.s2" 2>&1 &
  b=$!
  sleep 1.5
  waited=$(blocked_by "$db" k2 k1)
  rc=0; wait "$a" || rc=$?; [ $rc -eq 0 ] || { cat "$OUT/$1.s1"; echo "CODEX214_SESSION1_FAILED"; exit 1; }
  rc=0; wait "$b" || rc=$?
  read -r n acct olds < <(psql -X -At -F ' ' -d "$db" -c "SELECT (SELECT count(*) FROM wardah_internal.warehouse_account_events_214 WHERE warehouse_id = '$WH'),
      (SELECT a.code FROM public.warehouses w JOIN public.gl_accounts a ON a.id = w.inventory_account_id WHERE w.id = '$WH'),
      (SELECT string_agg(a.code, ',' ORDER BY e.created_at) FROM wardah_internal.warehouse_account_events_214 e
         JOIN public.gl_accounts a ON a.id = e.old_account_id WHERE e.warehouse_id = '$WH')")
  if [ "$waited" = t ] && [ $rc -ne 0 ] && grep -q INVENTORY_REMAP_CONCURRENT_CHANGE "$OUT/$1.s2" && [ "$n" = 1 ] && [ "$acct" = "$6" ] && [ "$olds" = "$7" ]; then
    ok "$1 session 2 waited for session 1, then was refused INVENTORY_REMAP_CONCURRENT_CHANGE; one event (old $7), warehouse on $6"
  else
    ko "$1 concurrent remap accepted on stale state (waited=$waited, rc=$rc, events=$n, warehouse=$acct, old accounts=$olds)"
  fi
  dropdb "$db"
}

A1310=52140214-0000-0000-0000-000000001310
race K1 "$WA" "$A1320" "$A1399" "(now() AT TIME ZONE 'Asia/Riyadh')::date" 1320 1310
# K2 on WB (no movement, so the earlier date passes the checks read before the lock): 1320 -> 1399 today, then -> 1310
# dated yesterday, which on 7faf6fc1 overwrote the later-dated remap.
race K2 "$WB" "$A1399" "$A1310" "(now() AT TIME ZONE 'Asia/Riyadh')::date - 1" 1399 1320

# K3: history before 214, then 214, then the return.
DB="${SRC}_cx3"
dropdb --if-exists "$DB" >/dev/null 2>&1; createdb -T "$B213" "$DB"
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" ) > "$OUT/k3.fx" 2>&1 <<SQL || { cat "$OUT/k3.fx"; echo CODEX214_K3_FIXTURE_FAILED; exit 1; }
\i acceptance_214_fixtures.sql
SELECT public.wardah_apply_stock_incoming('$G', '52140214-0000-0000-0000-0000000002f2', '$WB', 10, 0.123448, 'Opening Stock',
  gen_random_uuid(), 'CX3-OPEN', NULL::date, NULL::uuid);
SELECT pg_temp.issue('52140214-0000-0000-0000-00000000cc03', '[{"p":"52140214-0000-0000-0000-0000000002f2","q":1,"w":"$WB"}]');
SQL
C=$(psql -X -At -d "$DB" -c "SELECT material_consumption_id FROM wardah_internal.mfg_issue_movements_207 WHERE kind = 'manual' AND stock_quantity = 1")
ret() { # $1 quantity: prints the return's value or the error
  { member "$U1" k3; printf "SELECT (public.rpc_return_material_issue_207('%s', '%s', %s, 'back', gen_random_uuid()))->>'value';\nCOMMIT;\n" "$G" "$C" "$1"; } \
    | psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" 2>&1 | awk '/ERROR/ {print; e=1; exit} {l=$0} END {if (!e) print l}' || true
}
pre=$(ret 0.5)
psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d "$DB" -f "$MIG" > "$OUT/k3.mig" 2>&1 || { tail -5 "$OUT/k3.mig"; echo CODEX214_K3_APPLY_FAILED; exit 1; }
SEQ=$(psql -X -At -d "$DB" -c "SELECT COALESCE(max(entry_seq), 0) FROM public.stock_ledger_entries")
r1=$(ret 0.0001)
if [ "$(psql -X -At -d "$DB" -c "SELECT '$r1'::numeric = 0" 2>/dev/null)" = t ]; then
  ok "K3a after 214, a return of 0.0001 over a pre-214 partial return ($pre) is accepted: value 0.0000"
else
  ko "K3a return over a pre-214 partial return refused: $r1"
fi
r2=$(ret 0.4999)
if [ "$(psql -X -At -d "$DB" -c "SELECT '$r2'::numeric = 0.0617" 2>/dev/null)" = t ]; then
  ok "K3b the completing return takes the remainder at 4 places: 0.0617"
else
  ko "K3b completing return: $r2"
fi
if [ "$(psql -X -At -d "$DB" -c "SELECT count(*) = 2 AND bool_and(m.value = s.stock_value_difference)
      FROM wardah_internal.mfg_issue_movements_207 m JOIN public.stock_ledger_entries s
        ON s.voucher_type = 'Material Return' AND s.source_line_id = m.id
     WHERE m.kind = 'return' AND s.entry_seq > $SEQ")" = t ] \
   && [ "$(psql -X -At -d "$DB" -c "SELECT value = 0.061725 FROM wardah_internal.mfg_issue_movements_207 WHERE kind = 'return' ORDER BY created_at LIMIT 1")" = t ]; then
  ok "K3c every post-214 return movement value equals its SLE svd; the pre-214 return (0.061725) is untouched"
else
  ko "K3c post-214 return movement values vs svd, or history changed"
fi
dropdb "$DB"

[ "$FAILS" -eq 0 ] || { echo "CODEX214_REVIEW_FAIL ($FAILS checks)"; echo "(outputs in $OUT)"; exit 1; }
echo CODEX214_REVIEW_OK
