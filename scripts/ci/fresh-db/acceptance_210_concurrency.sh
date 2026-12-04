#!/usr/bin/env bash
# Migration 210: concurrency proof for rpc_set_period_status (row lock FOR UPDATE on the period). Two real sessions per
# case; the first holds its transaction open (pg_sleep) after its call, the second starts while the first holds the row
# lock and must WAIT (not fail, not deadlock), then act on the first session's committed status.
#
#   P1  permanent close first, reopen second  -> the reopen waits, then refuses PERIOD_LOCKED; the period stays
#       permanently_closed; one audit row.
#   P2  reopen first, permanent close second  -> the permanent close waits, then succeeds from the committed 'open';
#       the audit trail shows closed -> open -> permanently_closed in that order.
#   P3  two closers of the same open period    -> the second waits, then returns changed=false; one audit row.
#
# Usage: PGDATABASE=<db through 210> bash acceptance_210_concurrency.sh   (the database is changed: use a disposable copy).
set -Eeuo pipefail
ORG=52100210-0000-0000-0000-0000000000a1
OUT=$(mktemp -d)
q() { psql -X -At -v ON_ERROR_STOP=1 -c "$1"; }
as_user() { # $1 user id -> SQL prefix acting as that authenticated user inside the transaction
  printf "SET lock_timeout = '20s'; SELECT set_config('request.jwt.claim.sub', '%s', true), set_config('request.jwt.claims', json_build_object('sub', '%s', 'role', 'authenticated')::text, true); SET LOCAL ROLE authenticated;" "$1" "$1"
}
U_CLOSE=52100210-0000-0000-0000-000000000a05
U_REOPEN=52100210-0000-0000-0000-000000000a06
U_PERM=52100210-0000-0000-0000-000000000a07

# ---- Fixtures (committed).
psql -X -q -v ON_ERROR_STOP=1 > "$OUT/fixture.out" <<SQL
BEGIN;
INSERT INTO public.organizations (id, name, code) VALUES ('$ORG', 'AP210 conc', 'AP210-C');
INSERT INTO auth.users (id, email) VALUES ('$U_CLOSE', 'c@ap210.example.test'), ('$U_REOPEN', 'r@ap210.example.test'),
  ('$U_PERM', 'p@ap210.example.test');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT u, '$ORG', 'user', true, false FROM unnest(ARRAY['$U_CLOSE', '$U_REOPEN', '$U_PERM']::uuid[]) u;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES
  ('52100210-0000-0000-0000-0000000000c2', '$ORG', 'close', 'إغلاق', true),
  ('52100210-0000-0000-0000-0000000000c3', '$ORG', 'reopen', 'إعادة فتح', true),
  ('52100210-0000-0000-0000-0000000000c4', '$ORG', 'permanent', 'إقفال نهائي', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r::uuid, p.id FROM (VALUES ('52100210-0000-0000-0000-0000000000c2', 'accounting.periods.close'),
  ('52100210-0000-0000-0000-0000000000c3', 'accounting.periods.reopen'),
  ('52100210-0000-0000-0000-0000000000c4', 'accounting.periods.permanent_close')) v(r, k)
JOIN public.permissions p ON p.permission_key = v.k;
INSERT INTO public.user_roles (user_id, role_id, org_id) VALUES
  ('$U_CLOSE', '52100210-0000-0000-0000-0000000000c2', '$ORG'),
  ('$U_REOPEN', '52100210-0000-0000-0000-0000000000c3', '$ORG'),
  ('$U_PERM', '52100210-0000-0000-0000-0000000000c4', '$ORG');
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
VALUES ('$ORG', 'C-P1', 'P1', 'month', DATE '2040-01-01', DATE '2040-01-31', 2040, 'closed'),
       ('$ORG', 'C-P2', 'P2', 'month', DATE '2040-02-01', DATE '2040-02-29', 2040, 'closed'),
       ('$ORG', 'C-P3', 'P3', 'month', DATE '2040-03-01', DATE '2040-03-31', 2040, 'open');
COMMIT;
SQL

call() { printf "SELECT public.rpc_set_period_status('%s', '%s', '%s');" "$1" "$2" "$ORG"; }

# pair <case> <first user> <first status> <second user> <second status> <period>
pair() {
  local c=$1
  ( psql -X -At -v ON_ERROR_STOP=1 > "$OUT/$c.first" 2>&1 <<SQL
BEGIN; $(as_user "$2") $(call "$6" "$3") SELECT pg_sleep(3); COMMIT;
SQL
  ) &
  local first=$!
  sleep 1
  local t0; t0=$(date +%s)
  psql -X -At -v ON_ERROR_STOP=0 > "$OUT/$c.second" 2>&1 <<SQL || true
BEGIN; $(as_user "$4") $(call "$6" "$5") COMMIT;
SQL
  local waited=$(( $(date +%s) - t0 ))
  wait "$first"
  if grep -Eq 'deadlock|40P01|lock timeout|canceling statement' "$OUT/$c.first" "$OUT/$c.second"; then
    echo "$c: deadlock or lock timeout"; cat "$OUT/$c.first" "$OUT/$c.second"; exit 1
  fi
  if [ "$waited" -lt 1 ]; then echo "$c: the second session did not wait ($waited s)"; exit 1; fi
  grep -q '"changed": true' "$OUT/$c.first" || { echo "$c: first call failed"; cat "$OUT/$c.first"; exit 1; }
}

pair P1 "$U_PERM" permanently_closed "$U_REOPEN" open C-P1
grep -q 'PERIOD_LOCKED' "$OUT/P1.second" || { echo "P1: reopen was not refused"; cat "$OUT/P1.second"; exit 1; }
test "$(q "SELECT status FROM public.accounting_periods WHERE org_id = '$ORG' AND period_code = 'C-P1'")" = permanently_closed
test "$(q "SELECT count(*) FROM public.audit_logs WHERE org_id = '$ORG' AND new_data->>'period_code' = 'C-P1'")" = 1
echo "P1 OK"

pair P2 "$U_REOPEN" open "$U_PERM" permanently_closed C-P2
grep -q '"previous_status": "open"' "$OUT/P2.second" || { echo "P2: permanent close did not see the reopen"; cat "$OUT/P2.second"; exit 1; }
test "$(q "SELECT string_agg(old_data->>'status' || '>' || (new_data->>'status'), ',' ORDER BY created_at, (new_data->>'status') = 'permanently_closed')
           FROM public.audit_logs WHERE org_id = '$ORG' AND new_data->>'period_code' = 'C-P2'")" = 'closed>open,open>permanently_closed'
echo "P2 OK"

pair P3 "$U_CLOSE" closed "$U_CLOSE" closed C-P3
grep -q '"changed": false' "$OUT/P3.second" || { echo "P3: second close was not a no-op"; cat "$OUT/P3.second"; exit 1; }
test "$(q "SELECT count(*) FROM public.audit_logs WHERE org_id = '$ORG' AND new_data->>'period_code' = 'C-P3'")" = 1
echo "P3 OK"

echo ACCOUNTING_PERIOD_RBAC_210_CONCURRENCY_OK
