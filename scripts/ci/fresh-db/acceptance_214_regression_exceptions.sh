#!/usr/bin/env bash
# Migration 214: the earlier suites whose outcome 214 changes on purpose. Runs the 213 exceptions script (runbook 213
# §7) unchanged on a database through 214, except one documented 214 deviation:
#   207  section 6d compares the WIP credit of a return of 2 units with 2 x (unit cost at 6dp) = 11.42584. Under 214
#        (t3/ت3, cumulative returns at 4dp) the return carries round(issue value x 2 / issued qty, 4) = 11.4258, so
#        the expectation is round(v_val, 4). Exactly one line changes; it must exist once.
# Every other suite runs unchanged in the workflow.
# Usage: PGDATABASE=<db through 214> bash acceptance_214_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
: "${PGDATABASE:?PGDATABASE is required}"
OLD="PERFORM pg_temp.eq('6d L1 credited by the return', (SELECT cost_material FROM public.stage_wip_log WHERE id = L1), c1 - v_val);"
NEW="PERFORM pg_temp.eq('6d L1 credited by the return', (SELECT cost_material FROM public.stage_wip_log WHERE id = L1), c1 - round(v_val, 4));"
test "$(grep -cF "$OLD" "$HERE/acceptance_207_material_backflush.sql")" = 1
python3 -I - "$HERE/acceptance_207_material_backflush.sql" "$OLD" "$NEW" > "$HERE/.x214_207.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
assert s.count(sys.argv[2]) == 1
print(s.replace(sys.argv[2], sys.argv[3]), end='')
PY
python3 -I - "$HERE/acceptance_213_regression_exceptions.sh" > "$HERE/.x214_exc.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = 'run x213_207 acceptance_207_material_backflush.sql'
assert s.count(old) == 1
s = s.replace(old, 'run x213_207 .x214_207.sql')
s = s.replace('(211 bounds trigger disabled)"', '(211 bounds trigger disabled; 214: return credit at 4dp)"')
s = s.replace('echo LATE_COSTING_PERIOD_213_REGRESSION_EXCEPTIONS_OK', 'echo ISSUE_GL_POSTING_214_REGRESSION_EXCEPTIONS_OK')
print(s, end='')
PY
trap 'rm -f "$HERE/.x214_207.sql" "$HERE/.x214_exc.sh"' EXIT
bash "$HERE/.x214_exc.sh"
