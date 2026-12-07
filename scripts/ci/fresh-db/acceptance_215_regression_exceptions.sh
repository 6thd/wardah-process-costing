#!/usr/bin/env bash
# Migration 215: the earlier suites whose outcome 215 changes on purpose. Runs the 214 exceptions script (runbook 214 §7,
# itself the 213 one) unchanged, on a copy of the database through 215 where only the two 215 done-path triggers are
# disabled:
#   zz_manufacturing_orders_done_guard_215, zz_manufacturing_orders_done_commit_215
# because the 206 suite (item 2, "the order is closed") and the later suites close an order by a direct
#   UPDATE public.manufacturing_orders SET status = 'done'
# which 215 refuses on purpose (N4, MFG_DONE_REQUIRES_COMPLETION_215: done only through
# rpc_complete_manufacturing_order_215). Every other 215 object (posting guard on 209 calculations, stage_costs guards,
# append-only tables) stays enabled. The suites that run unchanged on 215 are listed in the workflow.
# Usage: PGDATABASE=<db through 215> bash acceptance_215_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_x215"
OUTF=$(mktemp)
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true' EXIT
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_guard_215' \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_commit_215'
test "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM pg_trigger WHERE tgname ~ '_215' AND tgenabled = 'D'")" = 2
PGDATABASE="$DB" bash "$HERE/acceptance_214_regression_exceptions.sh" | tee "$OUTF" | sed 's/^/  /'
grep -q ISSUE_GL_POSTING_214_REGRESSION_EXCEPTIONS_OK "$OUTF"
rm -f "$OUTF"
echo MFG_COMPLETION_215_REGRESSION_EXCEPTIONS_OK
