#!/usr/bin/env bash
# Migration 211 readiness report (docs/db/material-issue-local-wip-211/readiness_211.sql): on the committed 211
# fixtures it must report exactly the organization without a calendar, the two legacy one-day logs, and the two users
# who can issue or approve production without manufacturing.stage_costs.create; and it must run read-only.
# Usage: PGDATABASE=<db through 211> bash acceptance_211_readiness.sh   (creates and drops one database from it).
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPORT="$HERE/../../../docs/db/material-issue-local-wip-211/readiness_211.sql"
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_r211"
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction -f "$HERE/acceptance_211_fixtures.sql" > /dev/null 2>&1
# The report also runs before 211 (the 206 calendar table is its only manufacturing dependency) and read-only.
# Only the fixture organizations (A and N) are compared: the source database may hold other seeded rows (the CI
# snapshot seeds an organization of its own).
GOT=$(psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT" | grep -v '^SET$' \
  | grep -E '^[A-Z_]+\|52110211-0000-0000-0000-0000000000a[13]\|' | cut -d'|' -f1-3)
WANT='LOG_NOT_CALENDAR_MONTH|52110211-0000-0000-0000-0000000000a1|52110211-0000-0000-0000-0000000006a1
LOG_NOT_CALENDAR_MONTH|52110211-0000-0000-0000-0000000000a1|52110211-0000-0000-0000-0000000006a2
ORG_WITHOUT_CALENDAR|52110211-0000-0000-0000-0000000000a3|AP211 no calendar
USER_LACKS_OPEN_PERMISSION|52110211-0000-0000-0000-0000000000a1|52110211-0000-0000-0000-000000000a05
USER_LACKS_OPEN_PERMISSION|52110211-0000-0000-0000-0000000000a1|52110211-0000-0000-0000-000000000a07'
if [ "$GOT" != "$WANT" ]; then
  echo "readiness report mismatch"; diff <(printf '%s\n' "$WANT") <(printf '%s\n' "$GOT") || true; exit 1
fi
# An overlap of two open logs is reported (inserted as owner past the 194 guard, as legacy data could be).
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -c "ALTER TABLE public.stage_wip_log DISABLE TRIGGER USER;
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
  SELECT org_id, mo_id, stage_id, period_start - 1, period_end FROM public.stage_wip_log
  WHERE id = '52110211-0000-0000-0000-0000000006a2';
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER USER;"
psql -X -At -F '|' -v ON_ERROR_STOP=1 -d "$DB" -c 'SET default_transaction_read_only = on' -f "$REPORT" \
  | grep -q '^OPEN_LOGS_OVERLAP|52110211-0000-0000-0000-0000000000a1|' || { echo "overlap not reported"; exit 1; }
dropdb "$DB"
echo MATERIAL_ISSUE_LOCAL_WIP_211_READINESS_OK
