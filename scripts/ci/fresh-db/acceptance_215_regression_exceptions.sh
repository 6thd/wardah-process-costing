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
# rpc_complete_manufacturing_order_215).
# Review 5 (P2): the suites written before 215 approve cost policy versions without FG receipt rules, which 215 now refuses
# on purpose for every version created after it (MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED at the version insert, trigger
# zz_mfg_cost_policy_versions_fg_rules_215), and whose orders the 215 pin event then refuses
# (MFG_FG_POLICY_VERSION_WITHOUT_RULES, trigger zz_mo_cost_policy_pins_fg_pin_215: such a version is not historical).
# They run unchanged on copies where these two trigger functions are given back their 397befc behavior (a version
# without rules: no rules copied, no FG pin at the pin event) by replacing the one refusal line of each (p2_patch below;
# a body change, not a disabled trigger, because the 213 suite re-enables every user trigger of these tables):
#   the 205, 213 (suite, review 3) and 214 (material issue, new accounts, postable accounts, cutover report, rounding
#   close review, backflush GL) suites, the 211 and 214 concurrency scripts and the 214 sessions script.
# Every other 215 object (stage_costs guards, append-only tables) stays enabled. The suites that run unchanged on 215 are listed in the workflow.
# Usage: PGDATABASE=<db through 215> bash acceptance_215_regression_exceptions.sh
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_x215"
OUTF=$(mktemp)
# Review 5 (P2) exception: the version-rules and pin-event trigger functions without their new refusal (397befc behavior).
p2_patch() {
  psql -X -q -v ON_ERROR_STOP=1 -d "$1" <<'SQL'
DO $p$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('wardah_internal.mfg_fg_rules_on_version_215()'::regprocedure);
  n := regexp_replace(d, E'RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED'',\\s*DETAIL = [^;]*;', 'RETURN NULL;');
  IF n = d THEN RAISE EXCEPTION 'P2_PATCH_ANCHOR_VERSION'; END IF;
  EXECUTE n;
  d := pg_get_functiondef('wardah_internal.mfg_fg_pin_on_cost_pin_215()'::regprocedure);
  n := replace(d, E'RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''MFG_FG_POLICY_VERSION_WITHOUT_RULES'';', 'RETURN NULL;');
  IF n = d THEN RAISE EXCEPTION 'P2_PATCH_ANCHOR_PIN'; END IF;
  EXECUTE n;
END
$p$;
SQL
}
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true; dropdb --if-exists "${DB}c" >/dev/null 2>&1 || true' EXIT
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_guard_215' \
  -c 'ALTER TABLE public.manufacturing_orders DISABLE TRIGGER zz_manufacturing_orders_done_commit_215' \
  -c 'ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 DISABLE TRIGGER zz_mfg_stage_cost_calcs_209_posted_requires_215'
test "$(psql -X -At -d "$DB" -c "SELECT count(*) FROM pg_trigger WHERE tgname ~ '_215' AND tgenabled = 'D'")" = 3
p2_patch "$DB"
PGDATABASE="$DB" bash "$HERE/acceptance_214_regression_exceptions.sh" | tee "$OUTF" | sed 's/^/  /'
grep -q ISSUE_GL_POSTING_214_REGRESSION_EXCEPTIONS_OK "$OUTF"
rm -f "$OUTF"
# 206 concurrency on its own copy with the same three triggers disabled (and the P2 patch).
dropdb --if-exists "${DB}c" >/dev/null 2>&1
createdb -T "$DB" "${DB}c"
PGDATABASE="${DB}c" bash "$HERE/acceptance_206_concurrency.sh" > "$OUTF" 2>&1 || { tail -20 "$OUTF"; exit 1; }
tail -n 1 "$OUTF" | grep -qx 'PRODUCTION_RECORDING_206_CONCURRENCY_OK'
echo "  PASS acceptance_206_concurrency.sh (215 triggers disabled)"
dropdb --if-exists "${DB}c" >/dev/null 2>&1
rm -f "$OUTF"
# Review 5 (P2): only the two trigger functions patched; everything else of 215 as applied.
P2="${SRC}_p2x"
dropdb --if-exists "$P2" >/dev/null 2>&1
createdb -T "$SRC" "$P2"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true; dropdb --if-exists "${DB}c" >/dev/null 2>&1 || true; dropdb --if-exists "$P2" >/dev/null 2>&1 || true; dropdb --if-exists "${P2}r" >/dev/null 2>&1 || true' EXIT
p2_patch "$P2"
test "$(psql -X -At -d "$P2" -c "SELECT count(*) FROM pg_trigger WHERE tgname ~ '_215' AND tgenabled = 'D'")" = 0
for f in acceptance_205_manufacturing_cost_policy_approval.sql acceptance_213_late_costing_period.sql acceptance_213_review3.sql \
         acceptance_214_material_issue_gl_posting.sql acceptance_214_new_accounts.sql acceptance_214_postable_accounts.sql \
         acceptance_214_cutover_report.sql acceptance_214_rounding_close_review.sql acceptance_214_backflush_gl.sql; do
  createdb -T "$P2" "${P2}r"
  ( cd "$HERE" && psql -X -v ON_ERROR_STOP=1 -q -d "${P2}r" -f "$f" ) > "$OUTF" 2>&1 || { echo "REGRESSION (P2 exception): $f"; tail -5 "$OUTF"; exit 1; }
  echo "  PASS $f (P2 patch)"
  dropdb "${P2}r"
done
createdb -T "$P2" "${P2}r"
PGDATABASE="${P2}r" bash "$HERE/acceptance_211_concurrency.sh" > "$OUTF" 2>&1 || { tail -20 "$OUTF"; exit 1; }
tail -n 1 "$OUTF" | grep -qx 'MATERIAL_ISSUE_LOCAL_WIP_211_CONCURRENCY_OK'
echo "  PASS acceptance_211_concurrency.sh (P2 patch)"
dropdb "${P2}r"
PGDATABASE="$P2" bash "$HERE/acceptance_214_concurrency.sh" > "$OUTF" 2>&1 || { tail -20 "$OUTF"; exit 1; }
tail -n 1 "$OUTF" | grep -qx 'ISSUE_GL_POSTING_214_CONCURRENCY_OK'
echo "  PASS acceptance_214_concurrency.sh (P2 patch)"
PGDATABASE="$P2" bash "$HERE/acceptance_214_sessions.sh" > "$OUTF" 2>&1 || { tail -20 "$OUTF"; exit 1; }
tail -n 1 "$OUTF" | grep -qx 'ISSUE_GL_POSTING_214_SESSIONS_OK'
echo "  PASS acceptance_214_sessions.sh (P2 patch)"
rm -f "$OUTF"
echo MFG_COMPLETION_215_REGRESSION_EXCEPTIONS_OK
