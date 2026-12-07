#!/usr/bin/env bash
# Migration 214, review 2026-12-07 (owner, 03:00Z): cost of the deferred triggers 214 adds on journal entries
# (zz_inventory_gl_control_account_guard_214 on gl_entries / gl_entry_lines, zz_rounding_year_entry_shape_214, and the
# row triggers zz_rounding_year_closed_line_guard_214 and the forgery guard), measured on entries of 10, 100 and 1,000
# lines, statement time and COMMIT time separately (the deferred checks run at COMMIT), against the same entries on a
# database through 213 (no 214 triggers). Mode p2 (cutover fixture), the guard's expensive mode.
#   M  a manual entry: lines alternate 5991 debit / 3200 credit (no control account): the common case;
#   S  a system entry: lines alternate 1310 (inventory control) debit / 3200 credit, registered in
#      inventory_gl_system_entries_214 in the same transaction (what the internal posters do); 214 only.
# Each case runs R times (default 5) in fresh transactions; the median is reported. A bound fails the run only for a
# pathological cost: COMMIT of the largest size (1,000 lines) on 214 above PERF_COMMIT_MAX_MS (default 3000) or above 20x
# the 213 commit. RED on the 0519c0b7 body (guard O(N^2) in the entry's lines): 100 lines COMMIT ~1,000 ms vs ~5 ms on 213.
# Usage: PGDATABASE=<db through 214> PG213=<db through 213> bash acceptance_214_perf.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
B213=${PG213:?PG213 (a database through 213) is required}
R=${PERF_RUNS:-5}
SIZES=${PERF_SIZES:-10 100 1000}   # the bound applies to the last size (CI RED on 0519c0b7 uses "10 100")
LAST=${SIZES##* }
MAX=${PERF_COMMIT_MAX_MS:-3000}
OUT=$(mktemp -d)
G=52140214-0000-0000-0000-0000000000a1

setup() { # $1 source db, $2 target db, $3 1 = enter mode p2
  dropdb --if-exists "$2" >/dev/null 2>&1; createdb -T "$1" "$2"
  ( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$2" --single-transaction ) > "$OUT/$2.fx" 2>&1 <<SQL || { cat "$OUT/$2.fx"; exit 1; }
\i acceptance_214_fixtures.sql
CREATE FUNCTION public.t214_perf_entry(p_n int, p_control boolean) RETURNS void LANGUAGE plpgsql AS \$fn\$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '$G', 'PERF-' || substr(v::text, 1, 8), (now() AT TIME ZONE 'Asia/Riyadh')::date, 'manual', 'draft', p_n / 2, p_n / 2);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  SELECT '$G', '$G', v, i,
         CASE WHEN i % 2 = 1 THEN CASE WHEN p_control THEN '52140214-0000-0000-0000-000000001310'::uuid
                                       ELSE '52140214-0000-0000-0000-000000005991'::uuid END
              ELSE '52140214-0000-0000-0000-000000003200'::uuid END,
         CASE WHEN i % 2 = 1 THEN 1 ELSE 0 END, CASE WHEN i % 2 = 0 THEN 1 ELSE 0 END
  FROM generate_series(1, p_n) i;
  IF p_control THEN
    INSERT INTO wardah_internal.inventory_gl_system_entries_214 (entry_id, org_id, source, source_ref)
    VALUES (v, '$G', 'material_issue', 'perf-' || v::text);
  END IF;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
\$fn\$;
SQL
  if [ "$3" = 1 ]; then
    psql -X -q -v ON_ERROR_STOP=1 -d "$2" --single-transaction > "$OUT/$2.cut" 2>&1 <<SQL || { cat "$OUT/$2.cut"; exit 1; }
INSERT INTO wardah_internal.inventory_gl_openings_214 (org_id, account_id, role, opening, ledger_before) VALUES
  ('$G', '52140214-0000-0000-0000-000000001310', 'inventory', 0, 0), ('$G', '52140214-0000-0000-0000-000000001340', 'wip', 0, 0);
INSERT INTO wardah_internal.inventory_gl_cutover_214 (org_id, cutover_date, cutover_seq)
SELECT '$G', (now() AT TIME ZONE 'Asia/Riyadh')::date, max(entry_seq) FROM public.stock_ledger_entries;
SQL
  fi
}
# Prints "<statement ms> <commit ms>" medians over R runs of one entry of $3 lines in db $1 ($2 = control true/false).
measure() {
  local i st cm
  : > "$OUT/m"
  for i in $(seq 1 "$R"); do
    psql -X -q -At -v ON_ERROR_STOP=1 -d "$1" > "$OUT/t" 2>&1 <<SQL || { cat "$OUT/t"; exit 1; }
\timing on
BEGIN;
SELECT public.t214_perf_entry($3, $2);
COMMIT;
SQL
    st=$(grep -o 'Time: [0-9.]*' "$OUT/t" | sed -n 2p | awk '{print $2}')
    cm=$(grep -o 'Time: [0-9.]*' "$OUT/t" | sed -n 3p | awk '{print $2}')
    echo "$st $cm" >> "$OUT/m"
  done
  local s c
  s=$(awk '{print $1}' "$OUT/m" | sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')
  c=$(awk '{print $2}' "$OUT/m" | sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')
  echo "$s $c"
}

setup "$B213" "${SRC}_perf213" 0
setup "$SRC" "${SRC}_perf214" 1
printf '%-6s %-7s %14s %14s %14s %14s\n' lines case 'stmt 213 ms' 'commit 213 ms' 'stmt 214 ms' 'commit 214 ms'
FAIL=0
for N in $SIZES; do
  read -r s13 c13 < <(measure "${SRC}_perf213" false "$N")
  read -r s14 c14 < <(measure "${SRC}_perf214" false "$N")
  printf '%-6s %-7s %14s %14s %14s %14s\n' "$N" manual "$s13" "$c13" "$s14" "$c14"
  read -r ss cs < <(measure "${SRC}_perf214" true "$N")
  printf '%-6s %-7s %14s %14s %14s %14s\n' "$N" system - - "$ss" "$cs"
  if [ "$N" = "$LAST" ]; then
    for c in "$c14" "$cs"; do
      awk -v c="$c" -v m="$MAX" -v b="$c13" 'BEGIN { exit !(c > m || (b > 0 && c > 20 * b && c > 50)) }' && FAIL=1
    done
  fi
done
# A manual entry on a control account is still refused at COMMIT (the guard ran, it was not skipped for speed).
if psql -X -q -v ON_ERROR_STOP=1 -d "${SRC}_perf214" > "$OUT/neg" 2>&1 <<SQL
BEGIN;
DO \$d\$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '$G', 'PERF-NEG', (now() AT TIME ZONE 'Asia/Riyadh')::date, 'manual', 'draft', 1, 1);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit) VALUES
    ('$G', '$G', v, 1, '52140214-0000-0000-0000-000000001310', 1, 0), ('$G', '$G', v, 2, '52140214-0000-0000-0000-000000003200', 0, 1);
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
END
\$d\$;
COMMIT;
SQL
then echo "PERF214_NEGATIVE_CONTROL_ACCEPTED"; exit 1; fi
grep -q INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY "$OUT/neg" || { cat "$OUT/neg"; echo PERF214_NEGATIVE_WRONG_REFUSAL; exit 1; }
echo "negative control: an unregistered entry on 1310 is still refused at COMMIT (INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY)"
dropdb "${SRC}_perf213"; dropdb "${SRC}_perf214"
[ "$FAIL" = 0 ] || { echo "PERF214_COMMIT_BOUND_EXCEEDED (max ${MAX} ms or 20x the 213 commit at ${LAST} lines)"; exit 1; }
echo ISSUE_GL_POSTING_214_PERF_OK
