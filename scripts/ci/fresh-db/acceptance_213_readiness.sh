#!/usr/bin/env bash
# Migration 213 readiness report (docs/db/late-costing-period-213/readiness_213.sql): on the history rows of
# acceptance_213_history.sql it must report exactly the seeded findings on 212, run read-only, and after 213 add the
# 213-only findings (no explicit approver, a pending reconciliation, an open closed-order effect).
# Usage: PGDATABASE=<db through 212, without the history rows> bash acceptance_213_readiness.sh
#        (creates and drops one database from it; MIGRATION_213=<file> overrides the migration path).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPORT=${READINESS_213:-"$HERE/../../../docs/db/late-costing-period-213/readiness_213.sql"}
MIG=${MIGRATION_213:-"$HERE/../../../sql/migrations/213_late_costing_period.sql"}
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_r213"
ORG=52090209-0000-0000-0000-0000000000a1
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f acceptance_213_history.sql ) > /dev/null
report() { # finding counts of the fixture organization, read-only
  psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT" | grep -v '^SET$' \
    | awk -F'|' -v org="$ORG" '$2 == org { print $1 }' | sort | uniq -c | awk '{ print $2 "=" $1 }'
}
expect() { # $1 label, $2 want, $3 got
  local want; want=$(printf '%s\n' "$2" | sort)
  if [ "$want" != "$3" ]; then echo "readiness mismatch ($1)"; diff <(printf '%s\n' "$want") <(printf '%s\n' "$3") || true; exit 1; fi
}
WANT212='ACCOUNTING_PERIOD_MISSING=2
AFTER_CLOSE_APPROVED=1
CLOSED_LOG_WITH_SUBMITTED=1
FROZEN_PERIOD=1
LATE_LEGACY_ENTRY=2
MOVE_WITHOUT_REFERENCE=1
SUBMITTED_IN_FROZEN_PERIOD=1'
expect 'before 213' "$WANT212" "$(report)"
# The legacy late rows are the input approved after the calculation and the after_close record, named as such.
psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT" \
  | grep '^LATE_LEGACY_ENTRY|' | grep -q '"after_close": true' || { echo "after_close legacy row not named"; exit 1; }
psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT" \
  | grep '^LATE_LEGACY_ENTRY|' | grep '"kind": "input"' | grep -q '"approved_after_calculation": true' \
  || { echo "late input not named"; exit 1; }

PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d "$DB" -f "$MIG" > /dev/null
expect 'after 213, nothing done yet' "$WANT212
NO_LATE_QTY_APPROVER=1" "$(report)"
# After 213: a reconciliation recorded for the submitted November record, and an input approved on a done order.
psql -X -q -o /dev/null -v ON_ERROR_STOP=1 -d "$DB" <<SQL
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.late_quantity.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
UPDATE public.manufacturing_orders SET status = 'done' WHERE id = (SELECT id FROM public.lc213_history_ids WHERE k = 'RD');
BEGIN;
SELECT set_config('request.jwt.claim.sub', '52090209-0000-0000-0000-000000000a03', true),
       set_config('request.jwt.claims', '{"sub": "52090209-0000-0000-0000-000000000a03", "role": "authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT public.rpc_record_late_qty_reconciliation_213('$ORG', (SELECT id FROM public.lc213_history_ids WHERE k = 'RH.sub'),
  'units counted as WIP were already complete', gen_random_uuid());
COMMIT;
BEGIN;
SELECT set_config('request.jwt.claim.sub', '52090209-0000-0000-0000-000000000a04', true),
       set_config('request.jwt.claims', '{"sub": "52090209-0000-0000-0000-000000000a04", "role": "authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT public.rpc_transition_production_entry_206('$ORG', 'input', (SELECT id FROM public.lc213_history_ids WHERE k = 'RD.inp'), 'approve', NULL);
COMMIT;
SQL
expect 'after 213, reconciliation and effect' "$WANT212
CLOSED_ORDER_EFFECT_OPEN=1
NO_LATE_QTY_APPROVER=1
RECONCILIATION_PENDING=1" "$(report)"
dropdb "$DB"
echo LATE_COSTING_PERIOD_213_READINESS_OK
