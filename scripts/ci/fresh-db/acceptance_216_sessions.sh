#!/usr/bin/env bash
# Migration 216: real sessions and real COMMIT around the cutover gate (design §4.4; owner decision b6: lock wait 5 s
# default, 1..30000 ms, safe refusal with no trace, idempotent retry; 214 runbook §8.4 acceptance conditions).
#   S1  a goods receipt holds the gate (FOR SHARE, mode none); the cutover with a 1000 ms lock wait is refused
#       CUTOVER_GATE_BUSY; nothing of the cutover is written; the caller's lock_timeout is as before the call.
#   S2  a goods receipt holds; the cutover (10 s wait) waits on the gate, then sees the committed receipt: its draft event
#       journal on the control account blocks (CUTOVER_DRAFT_CONTROL_ENTRIES) — no stale snapshot.
#   S3  the cutover holds (after the drafts were posted); a goods receipt waits on the gate, then runs in p2: one posted
#       entry, registered. Inside the cutover transaction lock_timeout is the caller's value again after the gate (7s).
#   S3r the same cutover key retried after the commit replays the stored result (idempotent), nothing written.
#   S4a ten sessions at once (goods receipts and deliveries, p2) after the organization deactivated its journal (the
#       cutover itself requires one): entry numbers come from the MAX+1 fallback (pre-216) and may collide; every
#       collision fails closed, nothing partial.
#   S4b the same with an active journal (sequence numbering): all ten commit, one entry and one register row each, no
#       pending row left, the reconciliation is zero, and every bin equals the sum of its recorded values.
# Usage: PGDATABASE=<db through 216> bash acceptance_216_sessions.sh   (creates and drops one database from it)
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${PGDATABASE:?PGDATABASE is required}
DB="${SRC}_s216"
OUT=$(mktemp -d)
ORG=52140214-0000-0000-0000-0000000000a1
WA=52140214-0000-0000-0000-0000000000f1
P3=52160216-0000-0000-0000-0000000002f3
P5=52160216-0000-0000-0000-0000000002f5
BUYER=52140214-0000-0000-0000-000000000a01
CUTTER=52140214-0000-0000-0000-000000000a05
FAILS=0
dropdb --if-exists "$DB" >/dev/null 2>&1
createdb -T "$SRC" "$DB"
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true' EXIT

# Fixtures and the history committed (pre-214 receipt and delivery of P3, receipt of P5; drafts posted, earlier periods
# closed). The cutover date and the opening-stock classification are kept in public.t216_s.
( cd "$HERE" && psql -X -q -v ON_ERROR_STOP=1 -d "$DB" --single-transaction ) > "$OUT/fixture.out" 2>&1 <<SQL || { cat "$OUT/fixture.out"; exit 1; }
\i acceptance_216_fixtures.sql
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn('$WA', '[{"product_id":"$P3","qty_entered":2,"unit_cost_entered":995.00995}]');
SELECT pg_temp.dn('$WA', '[{"p":"$P3","q":1}]');
SELECT pg_temp.grn('$WA', '[{"product_id":"$P5","qty_entered":30,"unit_cost_entered":3.33}]');
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
CREATE TABLE public.t216_s (k text PRIMARY KEY, v text);
INSERT INTO public.t216_s VALUES ('d', current_setting('f.d')), ('cls', jsonb_build_array(pg_temp.opening_cls())::text);
SQL
q() { psql -X -At -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
D=$(q "SELECT v FROM public.t216_s WHERE k = 'd'")
CLS=$(q "SELECT v FROM public.t216_s WHERE k = 'cls'")
as_user() { # $1 uid, $2 application_name
  printf "SET application_name = '%s'; SET lock_timeout = '7s'; BEGIN; SELECT set_config('request.jwt.claim.sub', '%s', true); SELECT set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', true); SET LOCAL ROLE authenticated; " "$2" "$1" "$1"
}
grn_sql() { # $1 product, $2 qty, $3 cost, $4 key
  printf "SELECT public.rpc_post_goods_receipt('{\"tenant_id\":\"%s\",\"vendor_id\":\"52160216-0000-0000-0000-0000000000b1\",\"warehouse_id\":\"%s\",\"idempotency_key\":\"%s\",\"lines\":[{\"product_id\":\"%s\",\"qty_entered\":%s,\"unit_cost_entered\":%s}]}'::jsonb)" \
    "$ORG" "$WA" "$4" "$1" "$2" "$3"
}
dn_sql() { # $1 product, $2 qty, $3 key
  printf "SELECT public.rpc_post_delivery_note(jsonb_build_object('tenant_id','%s','sales_invoice_id','52160216-0000-0000-0000-0000000005a1','warehouse_id','%s','idempotency_key','%s','lines',jsonb_build_array(jsonb_build_object('sales_invoice_line_id',(SELECT id FROM public.sales_invoice_lines WHERE invoice_id='52160216-0000-0000-0000-0000000005a1' AND product_id='%s'),'qty_entered',%s))))" \
    "$ORG" "$WA" "$3" "$1" "$2"
}
cut_sql() { # $1 key, $2 lock wait ms
  printf "SELECT public.rpc_execute_inventory_gl_cutover_214('%s', '%s'::date, '%s'::jsonb, '[]'::jsonb, '%s', %s)" "$ORG" "$D" "$CLS" "$1" "$2"
}
check() { if [ "$2" = 0 ]; then echo "PASS $1"; else echo "FAIL $1: $3"; FAILS=$((FAILS + 1)); fi; }
ok_out() { ! grep -q 'ERROR' "$1"; }
# A runs $2 then holds 4 s; B runs $3 one second later. $4/$5 the users; $6 extra SQL B runs before COMMIT.
race() {
  { printf '%s' "$(as_user "$4" a216)$2; SELECT pg_sleep(4); COMMIT;"; } | psql -X -q -At -d "$DB" > "$OUT/$1.a" 2>&1 &
  local a=$!
  sleep 1
  { printf '%s' "$(as_user "$5" b216)$3; ${6:-} COMMIT; SHOW lock_timeout;"; } | psql -X -q -At -d "$DB" > "$OUT/$1.b" 2>&1 &
  local b=$!
  sleep 0.6
  local w
  w=$(q "SELECT COALESCE(max(wait_event_type), 'none') FROM pg_stat_activity WHERE application_name = 'b216' AND state = 'active'")
  wait "$a" || true
  wait "$b" || true
  echo "$w" > "$OUT/$1.wait"
}
cut_trace() { q "SELECT concat_ws('/', (SELECT count(*) FROM wardah_internal.inventory_gl_cutover_214),
                 (SELECT count(*) FROM wardah_internal.inventory_cutover_runs_216),
                 (SELECT count(*) FROM wardah_internal.inventory_cutover_rounding_components_216),
                 (SELECT count(*) FROM public.stock_ledger_entries WHERE voucher_type = 'Inventory Cutover Alignment'))"; }

# S1: the receipt holds the gate; the cutover with 1000 ms is refused CUTOVER_GATE_BUSY, nothing written.
race S1 "$(grn_sql "$P5" 1 3.33 s1-grn)" "$(cut_sql s1-cut 1000)" "$BUYER" "$CUTTER"
check "S1 receipt commits" "$(ok_out "$OUT/S1.a" && echo 0 || echo 1)" "$(cat "$OUT/S1.a")"
check "S1 cutover refused CUTOVER_GATE_BUSY" "$(grep -q 'CUTOVER_GATE_BUSY' "$OUT/S1.b" && echo 0 || echo 1)" "$(cat "$OUT/S1.b")"
check "S1 the caller's lock_timeout is unchanged (7s)" "$(tail -1 "$OUT/S1.b" | grep -qx '7s' && echo 0 || echo 1)" "$(tail -1 "$OUT/S1.b")"
check "S1 no trace of the cutover" "$([ "$(cut_trace)" = 0/0/0/0 ] && echo 0 || echo 1)" "$(cut_trace)"

# S2: the cutover waits, then sees the committed receipt's draft journal on the control account.
race S2 "$(grn_sql "$P5" 1 3.33 s2-grn)" "$(cut_sql s2-cut 10000)" "$BUYER" "$CUTTER"
check "S2 the cutover waited on the gate" "$([ "$(cat "$OUT/S2.wait")" = Lock ] && echo 0 || echo 1)" "$(cat "$OUT/S2.wait")"
check "S2 then refused CUTOVER_DRAFT_CONTROL_ENTRIES (it saw the committed receipt)" \
  "$(grep -q 'CUTOVER_DRAFT_CONTROL_ENTRIES' "$OUT/S2.b" && echo 0 || echo 1)" "$(cat "$OUT/S2.b")"
check "S2 no trace of the cutover" "$([ "$(cut_trace)" = 0/0/0/0 ] && echo 0 || echo 1)" "$(cut_trace)"

# The owner posts the drafts (history), committed. The S1/S2 receipts are history too: like the fixture history they are
# re-dated before the cutover date (review of 20:04Z, P1-2: no movement on or after the cutover date may precede it;
# replica role skips the posted-entry guard of that one fixture statement).
q "UPDATE public.gl_entries SET status = 'posted' WHERE org_id = '$ORG' AND status = 'draft'" > /dev/null
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" > /dev/null <<SQL
BEGIN;
UPDATE public.stock_ledger_entries SET posting_date = '$D'::date - 1 WHERE org_id = '$ORG' AND posting_date >= '$D'::date;
SET LOCAL session_replication_role = replica;
UPDATE public.gl_entries SET entry_date = '$D'::date - 1 WHERE org_id = '$ORG' AND entry_date >= '$D'::date;
COMMIT;
SQL

# S3: the cutover holds; the receipt waits on the gate, then runs in p2.
race S3 "$(cut_sql s3-cut 5000); SHOW lock_timeout" "$(grn_sql "$P3" 3 1.00333 s3-grn)" "$CUTTER" "$BUYER"
check "S3 the cutover commits" "$(ok_out "$OUT/S3.a" && grep -q '"success": true' "$OUT/S3.a" && echo 0 || echo 1)" "$(cat "$OUT/S3.a")"
check "S3 inside the cutover transaction lock_timeout is the caller's again (7s)" "$(grep -qx '7s' "$OUT/S3.a" && echo 0 || echo 1)" "$(cat "$OUT/S3.a")"
check "S3 the receipt waited on the gate" "$([ "$(cat "$OUT/S3.wait")" = Lock ] && echo 0 || echo 1)" "$(cat "$OUT/S3.wait")"
check "S3 then posted in p2" "$(ok_out "$OUT/S3.b" && grep -q '"side": "p2"' "$OUT/S3.b" && grep -q '"posted": true' "$OUT/S3.b" && echo 0 || echo 1)" "$(cat "$OUT/S3.b")"
got=$(q "SELECT count(*) FROM wardah_internal.inventory_doc_postings_216 WHERE source = 'goods_receipt' AND entry_id IS NOT NULL")
check "S3 one register row with its entry" "$([ "$got" = 1 ] && echo 0 || echo 1)" "$got"
before=$(cut_trace)
{ printf '%s' "$(as_user "$CUTTER" r216)$(cut_sql s3-cut 5000); COMMIT;"; } | psql -X -q -At -d "$DB" > "$OUT/S3r" 2>&1
check "S3r the same key replays the stored result, nothing written" \
  "$(ok_out "$OUT/S3r" && grep -q '"idempotent_replay": true' "$OUT/S3r" && [ "$(cut_trace)" = "$before" ] && echo 0 || echo 1)" "$(cat "$OUT/S3r")"

# S4: ten sessions at once in p2 ($1 = label, $2 = key prefix).
load() {
  local pids=() i sql
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if [ $((i % 2)) = 0 ]; then sql=$(dn_sql "$P5" 0.7 "$2-$i"); else sql=$(grn_sql "$P3" 1 1.00333 "$2-$i"); fi
    { printf '%s' "$(as_user "$BUYER" "$2-$i")$sql; COMMIT;"; } | psql -X -q -At -d "$DB" > "$OUT/$1.$i" 2>&1 &
    pids+=($!)
  done
  for i in "${pids[@]}"; do wait "$i" || true; done
}
consistent() { q "SELECT concat_ws('/', (SELECT count(*) FROM wardah_internal.inventory_gl_pending_214),
          (wardah_internal.inventory_gl_recon_p2_214('$ORG', (SELECT max(posting_date) FROM public.stock_ledger_entries))->>'all_zero'),
          (SELECT count(*) FROM public.bins b WHERE b.org_id = '$ORG' AND b.stock_value <>
             (SELECT COALESCE(sum(s.stock_value_difference), 0) FROM public.stock_ledger_entries s
              WHERE s.product_id = b.product_id AND s.warehouse_id = b.warehouse_id)),
          (SELECT count(*) FROM wardah_internal.inventory_doc_postings_216 r WHERE r.entry_id IS NOT NULL
             AND NOT EXISTS (SELECT 1 FROM public.gl_entries e WHERE e.id = r.entry_id AND e.status = 'posted')),
          (SELECT count(*) FROM public.stock_ledger_entries s WHERE s.voucher_type IN ('Goods Receipt', 'Delivery Note')
             AND s.entry_seq > (SELECT cutover_seq FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = '$ORG')
             AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_doc_postings_216 r WHERE s.id = ANY (r.sle_ids))))"; }
docs() { q "SELECT count(*) FROM wardah_internal.inventory_doc_postings_216 WHERE entry_id IS NOT NULL"; }

# S4a: the cutover requires a valid active journal (owner decision 2, 20:04Z); if the organization deactivates it
# afterwards, rpc_create_journal_entry numbers its entries by the MAX+1 fallback of generate_entry_number(org, date)
# (pre-216, unchanged): concurrent documents can collide on gl_entries_org_number_unique. Proven here: whatever
# collides fails closed (the whole document rolls back) and leaves no trace; what commits is complete.
q "UPDATE public.journals SET is_active = false WHERE org_id = '$ORG'" > /dev/null
d0=$(docs)
load S4a s4a
ok=0; bad=0; for i in 1 2 3 4 5 6 7 8 9 10; do
  if ok_out "$OUT/S4a.$i"; then ok=$((ok + 1)); elif grep -q 'gl_entries_org_number_unique' "$OUT/S4a.$i"; then :; else bad=$((bad + 1)); fi
done
check "S4a without a journal: every session commits or fails closed on the entry number (no other error)" "$([ "$bad" = 0 ] && echo 0 || echo 1)" "$(cat "$OUT"/S4a.* | grep ERROR || true)"
check "S4a one register row per committed document ($ok)" "$([ "$(( $(docs) - d0 ))" = "$ok" ] && echo 0 || echo 1)" "$(( $(docs) - d0 )) vs $ok"
check "S4a no pending row, reconciliation zero, bins = sum of svd, entries posted, no unregistered p2 row" \
  "$([ "$(consistent)" = 0/true/0/0/0 ] && echo 0 || echo 1)" "$(consistent)"

# S4b: with the active journal again (as onboarding creates it), numbering is by sequence: all ten commit.
q "UPDATE public.journals SET is_active = true WHERE org_id = '$ORG'" > /dev/null
d0=$(docs)
load S4b s4b
bad=0; for i in 1 2 3 4 5 6 7 8 9 10; do ok_out "$OUT/S4b.$i" || bad=$((bad + 1)); done
check "S4b with a journal: ten sessions commit" "$([ "$bad" = 0 ] && echo 0 || echo 1)" "$(cat "$OUT"/S4b.* | grep ERROR || true)"
check "S4b ten new register rows, ten distinct entries" \
  "$([ "$(( $(docs) - d0 ))" = 10 ] && [ "$(q "SELECT count(DISTINCT entry_id) FROM wardah_internal.inventory_doc_postings_216 WHERE entry_id IS NOT NULL")" = "$(docs)" ] && echo 0 || echo 1)" "$(( $(docs) - d0 ))"
check "S4b no pending row, reconciliation zero, bins = sum of svd, entries posted, no unregistered p2 row" \
  "$([ "$(consistent)" = 0/true/0/0/0 ] && echo 0 || echo 1)" "$(consistent)"

if [ "$FAILS" -gt 0 ]; then
  echo "INVENTORY_WRITERS_216_SESSIONS_FAIL ($FAILS checks)"
  exit 1
fi
echo "INVENTORY_WRITERS_216_SESSIONS_OK"
