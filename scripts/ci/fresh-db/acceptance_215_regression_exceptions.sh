#!/usr/bin/env bash
# Migration 215: the earlier suites whose outcome 215 changes on purpose. Runs the 214 exceptions script (runbook 214 §7,
# itself the 213 one) unchanged, on a copy of the database through 215 where only three 215 triggers are disabled:
#   zz_manufacturing_orders_done_guard_215, zz_manufacturing_orders_done_commit_215
#   zz_mfg_stage_cost_calcs_209_posted_requires_215 — the 209 suite marks calculations 'posted' directly (it simulates
#     the later posting step); under 215 a calculation reaches 'posted' only with its 215 posting row
#     (MFG_POSTED_REQUIRES_POSTING_215, on purpose).
# because the 206 suite (item 2, "the order is closed"), the 206 concurrency script (order 4, the order completed while a
# record is entered) and the later suites close an order by a direct
#   UPDATE public.manufacturing_orders SET status = 'done'
# which 215 refuses on purpose (N4, MFG_DONE_REQUIRES_COMPLETION_215: done only through
# rpc_complete_manufacturing_order_215). Every other 215 object (stage_costs guards, append-only tables) stays enabled. The suites that run unchanged on 215 are listed in the workflow.
# Usage: PGDATABASE=<db through 215> bash acceptance_215_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_x215"
OUTF=$(mktemp)
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true; dropdb --if-exists "${DB}c" >/dev/null 2>&1 || true' EXIT
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_guard_215' \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_commit_215' \
  -c 'ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 DISABLE TRIGGER zz_mfg_stage_cost_calcs_209_posted_requires_215'
test "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM pg_trigger WHERE tgname ~ '_215' AND tgenabled = 'D'")" = 3
PGDATABASE="$DB" bash "$HERE/acceptance_214_regression_exceptions.sh" | tee "$OUTF" | sed 's/^/  /'
grep -q ISSUE_GL_POSTING_214_REGRESSION_EXCEPTIONS_OK "$OUTF"
rm -f "$OUTF"
# 206 concurrency on its own copy with the same three triggers disabled.
dropdb --if-exists "${DB}c" >/dev/null 2>&1
createdb -T "$DB" "${DB}c"
PGDATABASE="${DB}c" bash "$HERE/acceptance_206_concurrency.sh" > "$OUTF" 2>&1 || { tail -20 "$OUTF"; exit 1; }
tail -n 1 "$OUTF" | grep -qx 'PRODUCTION_RECORDING_206_CONCURRENCY_OK'
echo "  PASS acceptance_206_concurrency.sh (215 triggers disabled)"
dropdb --if-exists "${DB}c" >/dev/null 2>&1
rm -f "$OUTF"
echo MFG_COMPLETION_215_REGRESSION_EXCEPTIONS_OK
