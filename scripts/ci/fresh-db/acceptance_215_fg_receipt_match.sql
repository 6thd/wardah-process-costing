-- Acceptance for Migration 215: the FG receipt triple match (design §4.3.1, §9 sections T and U, SQL tests §9.1).
--
-- Two orders, one per FG receipt policy, with the same figures (reference calculator sections T and U):
--   P (FG-P, on_period_costing): ROLL 100 units -> 1,100.00; FORM completes 80 in month P(2) (960.00, 20 in WIP) and
--     the 20 in P(1) (240.00) -> two receipts of 80 and 20 at their postings.
--   C (FG-C, on_completion): the same; one receipt of 100 = 1,200.00 at the completion, from both calculations.
-- Every fault is injected by replacing a 215 function (or dropping the partial unique index) INSIDE a probe that is always
-- rolled back (the RED probe pattern of 213); the probe returns the outcome, and the state fingerprint, the function
-- bodies and the index are compared before and after. RED probes run the rejected bodies (approved units from the
-- document; consuming every pending row) and show the wrong result the design refuses.
--   SQL-T1 GREEN identities           SQL-T2 SLE quantity -1 / +1      SQL-T3 no SLE
--   SQL-T4 org / product / warehouse / voucher type / voucher id      SQL-T5 SLE of another document; voucher of another
--   SQL-U1 document units from the writer (79 / 99) + RED              SQL-U2 two SLE rows (index; check)
--   SQL-U2b check and index off -> INVENTORY_GL_POSTING_MISSING + RED  SQL-U3 no pending row left after each receipt
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_215_fg_receipt_match.sql
\set ON_ERROR_STOP on
BEGIN;
DO $chk$
BEGIN
  IF to_regclass('wardah_internal.mfg_fg_receipts_215') IS NULL THEN
    RAISE EXCEPTION 'MC215_NOT_APPLIED';
  END IF;
END
$chk$;
SET TimeZone = 'UTC';
\ir acceptance_215_fixtures.sql
SELECT pg_temp.cutover();

-- Replaces one exact fragment of a function's definition (it must occur once).
CREATE FUNCTION pg_temp.patch(p_fn regprocedure, p_old text, p_new text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_def text := pg_get_functiondef(p_fn);
BEGIN
  IF (length(v_def) - length(replace(v_def, p_old, ''))) / length(p_old) <> 1 THEN
    RAISE EXCEPTION 'MC215_PATCH_ANCHOR [%]: %', p_fn, p_old;
  END IF;
  EXECUTE replace(v_def, p_old, p_new);
END
$fn$;
-- Fingerprint of the bodies a probe may replace, and of the partial unique index.
CREATE FUNCTION pg_temp.bodies() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(string_agg(p.oid::regprocedure::text || md5(p.prosrc) || p.prosecdef::text || COALESCE(p.proacl::text, ''), ';'
                        ORDER BY p.oid::regprocedure::text))
         || '/' || COALESCE(to_regclass('public.stock_ledger_entries_fg_receipt_215')::text, 'NO_INDEX')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'wardah_internal' AND p.proname ~ '^mfg_fg_' $fn$;
-- Runs p_inject (as the owner), then p_calls as p_user, then p_after (as the owner), inside a subtransaction that is
-- always rolled back. Returns 'OK:<p_after>' or the first SQLSTATE:message.
CREATE FUNCTION pg_temp.probe(p_inject text[], p_user text, p_calls text[], p_after text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_s text; v_detail text;
BEGIN
  BEGIN
    FOREACH v_s IN ARRAY COALESCE(p_inject, '{}') LOOP
      EXECUTE v_s;
    END LOOP;
    SELECT COALESCE((SELECT id::text FROM mc_users WHERE k = p_user), '') INTO v_uid;
    v_got := 'OK';
    BEGIN
      PERFORM set_config('request.jwt.claim.sub', v_uid, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
      PERFORM set_config('role', 'authenticated', true);
      FOREACH v_s IN ARRAY p_calls LOOP
        EXECUTE 'SELECT (' || v_s || ')::text';
      END LOOP;
      PERFORM set_config('role', 'none', true);
    EXCEPTION WHEN OTHERS THEN
      v_got := SQLSTATE || ':' || SQLERRM;
    END;
    PERFORM set_config('role', 'none', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    IF v_got = 'OK' AND p_after IS NOT NULL THEN
      BEGIN
        EXECUTE p_after INTO v_s;
        v_got := 'OK:' || COALESCE(v_s, '');
      EXCEPTION WHEN OTHERS THEN
        v_got := SQLSTATE || ':' || SQLERRM;
      END;
    END IF;
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'MC215_PROBE_RESULT', DETAIL = v_got;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    IF SQLERRM = 'MC215_PROBE_RESULT' THEN
      v_got := v_detail;
    ELSE
      v_got := 'PROBE_ERROR:' || SQLSTATE || ':' || SQLERRM;
    END IF;
  END;
  RETURN v_got;
END
$fn$;
-- A refusal probe: the outcome contains p_expected, and nothing changed (state, bodies, index).
CREATE FUNCTION pg_temp.refused(p_label text, p_inject text[], p_calls text[], p_expected text, p_after text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_s text := pg_temp.state(); v_b text := pg_temp.bodies(); v_got text;
BEGIN
  v_got := pg_temp.probe(p_inject, 'poster', p_calls, p_after);
  IF position(p_expected IN v_got) = 0 OR v_got LIKE 'PROBE_ERROR%' AND p_expected NOT LIKE 'PROBE_ERROR%' THEN
    RAISE EXCEPTION 'MC215_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  INSERT INTO mc_checks (label) VALUES (p_label);
  PERFORM pg_temp.eq(p_label || ': full rollback', pg_temp.state(), v_s);
  PERFORM pg_temp.eq(p_label || ': bodies and index restored', pg_temp.bodies(), v_b);
END
$fn$;
-- A RED probe: the rejected body SUCCEEDS with the wrong result p_want (then everything is rolled back).
CREATE FUNCTION pg_temp.red(p_label text, p_inject text[], p_calls text[], p_after text, p_want text)
RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_s text := pg_temp.state(); v_b text := pg_temp.bodies();
BEGIN
  PERFORM pg_temp.eq(p_label, pg_temp.probe(p_inject, 'poster', p_calls, p_after), 'OK:' || p_want);
  PERFORM pg_temp.eq(p_label || ': full rollback', pg_temp.state(), v_s);
  PERFORM pg_temp.eq(p_label || ': bodies and index restored', pg_temp.bodies(), v_b);
END
$fn$;
-- Fires every deferred check now (the in-test stand-in for COMMIT), then defers them again.
CREATE FUNCTION pg_temp.commit_checks() RETURNS text LANGUAGE plpgsql AS $fn$
BEGIN
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  RETURN 'committed';
END
$fn$;
CREATE FUNCTION pg_temp.pending_here() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM wardah_internal.inventory_gl_pending_214 WHERE xact = pg_current_xact_id() $fn$;
CREATE FUNCTION pg_temp.post_call(p_calc text, p_key text) RETURNS text LANGUAGE sql AS $fn$
  SELECT format('public.rpc_post_stage_cost_215(%L, %L, %L, NULL)', current_setting('mc.org'), pg_temp.id(p_calc), p_key) $fn$;
CREATE FUNCTION pg_temp.complete_call(p_mo text, p_key text) RETURNS text LANGUAGE sql AS $fn$
  SELECT format('public.rpc_complete_manufacturing_order_215(%L, %L, %L)', current_setting('mc.org'), pg_temp.id(p_mo), p_key) $fn$;
-- SQL-T1: every receipt of the order: document units = Σ completed units of its source calculations = its one SLE row,
-- and the row's organization, product, warehouse and voucher are the document's.
CREATE FUNCTION pg_temp.t1(p_mo text) RETURNS text LANGUAGE sql AS $fn$
  SELECT string_agg(concat_ws('/', trim_scale(r.units),
           (SELECT trim_scale(sum((c.outputs->'units'->>'completed')::numeric)) FROM wardah_internal.mfg_stage_cost_calcs_209 c
            WHERE c.id = ANY (r.source_calc_ids)),
           trim_scale(s.actual_qty), r.amount_cents,
           (s.org_id = r.org_id AND s.product_id = r.product_id AND s.warehouse_id = r.warehouse_id
            AND s.voucher_type = 'Manufacturing FG Receipt 215' AND s.voucher_id = r.id AND s.gl_amount * 100 = r.amount_cents),
           (SELECT count(*) FROM public.stock_ledger_entries x WHERE x.voucher_type = 'Manufacturing FG Receipt 215' AND x.voucher_id = r.id)),
         ';' ORDER BY r.created_at, r.units DESC)
  FROM wardah_internal.mfg_fg_receipts_215 r JOIN public.stock_ledger_entries s ON s.id = r.sle_id
  WHERE r.mo_id = pg_temp.id(p_mo) $fn$;

-- The writer fragments the probes replace.
\o /dev/null
SELECT set_config('mc.w', 'wardah_internal.mfg_fg_receipt_write_sle_215(uuid,uuid,uuid,uuid,numeric,numeric,date,text)', false);
SELECT set_config('mc.u', 'wardah_internal.mfg_fg_receipt_doc_units_215(uuid[])', false);
SELECT set_config('mc.k', 'wardah_internal.mfg_fg_receipt_check_215(uuid,uuid,uuid,uuid,uuid,numeric,uuid[],uuid)', false);
SELECT set_config('mc.r', 'wardah_internal.mfg_fg_receive_215(uuid,uuid,text,uuid[],bigint,text,uuid)', false);
SELECT set_config('mc.w_call', E'p_warehouse, p_units, p_value,', false);
SELECT set_config('mc.w_ret', E'  RETURN v_id;', false);
SELECT set_config('mc.w_begin', E'  v_res := public.wardah_apply_stock_incoming_value_214(', false);
SELECT set_config('mc.extra', E'  PERFORM public.wardah_apply_stock_incoming_value_214(p_org, p_product, p_warehouse, 1, 0, '
  || E'''Manufacturing FG Receipt 215'', p_doc, p_number, p_date, NULL::uuid);\n  v_res := public.wardah_apply_stock_incoming_value_214(', false);
SELECT set_config('mc.one', E'  IF v_n <> 1 THEN', false);
SELECT set_config('mc.drop', 'DROP INDEX public.stock_ledger_entries_fg_receipt_215', false);
SELECT set_config('mc.units', 'SELECT COALESCE(sum(c.units_completed), 0)', false);
SELECT set_config('mc.approved', E'SELECT COALESCE(sum((c.outputs->''units''->>''completed'')::numeric), 0) INTO v_approved\n'
  || E'  FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.id = ANY (p_calc_ids);', false);
SELECT set_config('mc.consume', E'AND kind = ''sle'' AND sle_id = v_sle;', false);
\o

-- The injections of sections T and U, by name.
CREATE FUNCTION pg_temp.inj(p text) RETURNS text[] LANGUAGE sql AS $fn$
  SELECT CASE p
    WHEN 'qty-1' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_call'),
                                   'p_warehouse, p_units - 1, p_value,')]
    WHEN 'qty+1' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_call'),
                                   'p_warehouse, p_units + 1, p_value,')]
    WHEN 'no-row' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_begin'),
                                    E'  RETURN NULL;\n  v_res := public.wardah_apply_stock_incoming_value_214(')]
    WHEN 'lost-id' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_ret'),
                                     '  RETURN gen_random_uuid();')]
    WHEN 'two-rows' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_begin'),
                                      current_setting('mc.extra'))]
    WHEN 'two-rows-no-index' THEN ARRAY[current_setting('mc.drop'),
                                        format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_begin'),
                                               current_setting('mc.extra'))]
    WHEN 'two-rows-no-check' THEN ARRAY[current_setting('mc.drop'),
                                        format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_begin'),
                                               current_setting('mc.extra')),
                                        format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.k'), current_setting('mc.one'),
                                               '  IF false THEN')]
    WHEN 'two-rows-clear-all' THEN ARRAY[current_setting('mc.drop'),
                                         format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_begin'),
                                                current_setting('mc.extra')),
                                         format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.k'), current_setting('mc.one'),
                                                '  IF false THEN'),
                                         format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.r'), current_setting('mc.consume'),
                                                'AND kind = ''sle'';')]
    WHEN 'doc-1' THEN ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.u'), current_setting('mc.units'),
                                   current_setting('mc.units') || ' - 1')]
    WHEN 'doc-79-21-from-document' THEN ARRAY[
      format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.u'), current_setting('mc.units'),
             'SELECT CASE COALESCE(sum(c.units_completed), 0) WHEN 80 THEN 79 WHEN 20 THEN 21 ELSE COALESCE(sum(c.units_completed), 0) END'),
      format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.k'), current_setting('mc.approved'), 'v_approved := p_units;')]
  END $fn$;
-- T4: the row is written, then one of its fields is moved off the document.
CREATE FUNCTION pg_temp.inj_field(p_set text) RETURNS text[] LANGUAGE sql AS $fn$
  SELECT ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.w'), current_setting('mc.w_ret'),
                      format(E'  UPDATE public.stock_ledger_entries SET %s WHERE id = v_id;\n  RETURN v_id;', p_set))] $fn$;
-- T4 / T5 on the document voucher: the index is dropped as well, so the 215 check itself (not the index) refuses it.
CREATE FUNCTION pg_temp.inj_field_no_index(p_set text) RETURNS text[] LANGUAGE sql AS $fn$
  SELECT ARRAY[current_setting('mc.drop')] || pg_temp.inj_field(p_set) $fn$;

-- The complete T/U suite on one receipt call (both policies).
CREATE FUNCTION pg_temp.suite(p_tag text, p_calls text[], p_approved text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE
  v_other uuid := (SELECT id FROM wardah_internal.mfg_fg_receipts_215 ORDER BY created_at LIMIT 1);
  v_other_sle uuid := (SELECT sle_id FROM wardah_internal.mfg_fg_receipts_215 ORDER BY created_at LIMIT 1);
BEGIN
  -- SQL-T2: the owner's case (one unit less at the full value), then one more.
  PERFORM pg_temp.refused(p_tag || ' T2 SLE one unit less', pg_temp.inj('qty-1'), p_calls,
                          format('MFG_FG_RECEIPT_QTY_MISMATCH: document %s stock %s', p_approved, (p_approved::numeric - 1)::text));
  PERFORM pg_temp.refused(p_tag || ' T2 SLE one unit more', pg_temp.inj('qty+1'), p_calls,
                          format('MFG_FG_RECEIPT_QTY_MISMATCH: document %s stock %s', p_approved, (p_approved::numeric + 1)::text));
  -- SQL-T3.
  PERFORM pg_temp.refused(p_tag || ' T3 no SLE row', pg_temp.inj('no-row'), p_calls, 'MFG_FG_RECEIPT_SLE_MISSING');
  PERFORM pg_temp.refused(p_tag || ' T3 SLE id that does not exist', pg_temp.inj('lost-id'), p_calls, 'MFG_FG_RECEIPT_SLE_MISSING');
  -- SQL-T4, named by field.
  PERFORM pg_temp.refused(p_tag || ' T4 other warehouse', pg_temp.inj_field('warehouse_id = ''52150215-0000-0000-0000-0000000000f3'''),
                          p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: warehouse_id');
  PERFORM pg_temp.refused(p_tag || ' T4 other product', pg_temp.inj_field('product_id = ''52150215-0000-0000-0000-0000000002f1'''),
                          p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: product_id');
  PERFORM pg_temp.refused(p_tag || ' T4 other organization', pg_temp.inj_field('org_id = ''52150215-0000-0000-0000-0000000000b1'''),
                          p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: org_id');
  PERFORM pg_temp.refused(p_tag || ' T4 other voucher type', pg_temp.inj_field('voucher_type = ''Manufacturing FG Receipt X'''),
                          p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: voucher_type');
  PERFORM pg_temp.refused(p_tag || ' T4 other voucher', pg_temp.inj_field('voucher_id = gen_random_uuid()'),
                          p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: voucher_id');
  -- SQL-T5 (needs an earlier receipt).
  IF v_other IS NOT NULL THEN
    PERFORM pg_temp.refused(p_tag || ' T5 SLE of another receipt', ARRAY[format('SELECT pg_temp.patch(%L, %L, %L)',
                              current_setting('mc.w'), current_setting('mc.w_ret'), format('  RETURN %L::uuid;', v_other_sle))],
                            p_calls, 'MFG_FG_RECEIPT_SLE_REUSED');
    PERFORM pg_temp.refused(p_tag || ' T5 voucher of another receipt (index)', pg_temp.inj_field(format('voucher_id = %L', v_other)),
                            p_calls, '23505:');
    PERFORM pg_temp.refused(p_tag || ' T5 voucher of another receipt (check)', pg_temp.inj_field_no_index(format('voucher_id = %L', v_other)),
                            p_calls, 'MFG_FG_RECEIPT_SLE_MISMATCH: voucher_id');
  END IF;
  -- SQL-U1: the document's units from the writer, one less than the source calculations.
  PERFORM pg_temp.refused(p_tag || ' U1 document units from the writer', pg_temp.inj('doc-1'), p_calls,
                          format('MFG_FG_RECEIPT_QTY_MISMATCH: approved %s document %s', p_approved, (p_approved::numeric - 1)::text));
  -- SQL-U2: two rows carry the document: the partial unique index, then (index dropped) the 215 check.
  PERFORM pg_temp.refused(p_tag || ' U2 two SLE rows (index)', pg_temp.inj('two-rows'), p_calls, '23505:');
  PERFORM pg_temp.refused(p_tag || ' U2 two SLE rows (check)', pg_temp.inj('two-rows-no-index'), p_calls,
                          'MFG_FG_RECEIPT_SLE_NOT_UNIQUE: 2 rows');
  -- SQL-U2b: check and index off: the call passes, the extra row's pending row stays and the commit refuses it.
  PERFORM pg_temp.refused(p_tag || ' U2b leftover pending refuses the commit', pg_temp.inj('two-rows-no-check'), p_calls,
                          'INVENTORY_GL_POSTING_MISSING: sle', 'SELECT pg_temp.commit_checks()');
END
$fn$;

-- ---------------------------------------------------------------------
-- Orders P and C: ROLL 100 -> 1,100.00 (P(2)); FORM 80 + 20 in WIP (P(2)); FORM the 20 (P(1)).
-- ---------------------------------------------------------------------
DO $build$
DECLARE
  v_r uuid;
  k text;
BEGIN
  FOREACH k IN ARRAY ARRAY['P', 'C'] LOOP
    PERFORM pg_temp.mo(k, k, true, true, 100);
    PERFORM pg_temp.wip(k, 1, 2);
    PERFORM pg_temp.wip(k, 2, 2);
    PERFORM pg_temp.wip(k, 2, 1);
    PERFORM pg_temp.move(k, 'start', NULL, 1, 2, 100);
    v_r := pg_temp.rec(k, 1, 2, 100, 0);
    PERFORM pg_temp.mat(k, 1, 2, 1000, v_r, 100);
    PERFORM pg_temp.inp(k, 1, 2, 'labor_hours', 10);
    PERFORM pg_temp.count(k, 1, 2, 0, 0, 0);
    PERFORM pg_temp.costed(k || '.r', k, 1, 2);
    PERFORM pg_temp.move(k, 'transfer', 1, 2, 2, 100);
    v_r := pg_temp.rec(k, 2, 2, 80, 0);
    PERFORM pg_temp.mat(k, 2, 2, 0, v_r, 80);
    PERFORM pg_temp.inp(k, 2, 2, 'labor_hours', 9);
    PERFORM pg_temp.count(k, 2, 2, 20, 100, 50);
    PERFORM pg_temp.costed(k || '.f', k, 2, 2);
    v_r := pg_temp.rec(k, 2, 1, 20, 0);
    PERFORM pg_temp.mat(k, 2, 1, 0, v_r, 20);
    PERFORM pg_temp.inp(k, 2, 1, 'labor_hours', 1);
    PERFORM pg_temp.count(k, 2, 1, 0, 0, 0);
    PERFORM pg_temp.costed(k || '.f1', k, 2, 1);
    PERFORM pg_temp.post(k || ' rolling', pg_temp.id(k || '.r'), lower(k) || '-r');
  END LOOP;
  PERFORM pg_temp.eq('P pinned on_period_costing, C on_completion',
    (SELECT string_agg(option, ',' ORDER BY option DESC) FROM wardah_internal.mo_fg_receipt_pins_215
     WHERE mo_id IN (pg_temp.id('P'), pg_temp.id('C'))), 'on_period_costing,on_completion');
  PERFORM pg_temp.eq('no pending row in this transaction', pg_temp.pending_here(), 0::bigint);
END
$build$;

-- ---------------------------------------------------------------------
-- P (on_period_costing): the suite on the first receipt (80 units at the FORM posting of P(2)), RED, then GREEN.
-- ---------------------------------------------------------------------
DO $p1$
DECLARE
  v_calls text[] := ARRAY[pg_temp.post_call('P.f', 'p-f')];
  v_l bigint;
  v jsonb;
BEGIN
  PERFORM pg_temp.suite('P receipt 1', v_calls, '80');
  -- RED U1: approved units taken from the document: the writer's 79 then 21 pass, the order ends 100 = 100 = 100, and
  -- the P(2) receipt carries 79 units at the cost of 80 (960.00).
  PERFORM pg_temp.red('P RED U1 approved from the document: 79 then 21 accepted', pg_temp.inj('doc-79-21-from-document'),
    v_calls || pg_temp.post_call('P.f1', 'p-f1') || pg_temp.complete_call('P', 'p-done'),
    $q$SELECT (SELECT string_agg(trim_scale(units) || '@' || amount_cents, ',' ORDER BY created_at, units DESC)
               FROM wardah_internal.mfg_fg_receipts_215 WHERE mo_id = pg_temp.id('P'))
              || '|' || (SELECT status || '/' || trim_scale(completed_quantity) FROM public.manufacturing_orders WHERE id = pg_temp.id('P'))
              || '|' || trim_scale(pg_temp.fgqty())$q$,
    '79@96000,21@24000|done/100|100');
  -- RED U2: every pending row consumed (pending.clear()): the commit passes and the bin holds 81 units for 80 produced.
  PERFORM pg_temp.red('P RED U2 all pending consumed: 81 units in the bin for 80', pg_temp.inj('two-rows-clear-all'), v_calls,
    $q$SELECT pg_temp.commit_checks() || '|' || trim_scale(pg_temp.fgqty()) || '|' || trim_scale(pg_temp.fgbin())$q$,
    'committed|81|960');
  -- SQL-T1 GREEN.
  v_l := pg_temp.sles();
  v := pg_temp.post('P forming P(2) GREEN', pg_temp.id('P.f'), 'p-f');
  PERFORM pg_temp.ok(v->>'receipt_id' IS NOT NULL, 'P receipt at the posting (on_period_costing)');
  PERFORM pg_temp.eq('P T1 document = Σ source calculations = SLE; fields match; one row', pg_temp.t1('P'), '80/80/80/96000/t/1');
  PERFORM pg_temp.eq('P one SLE row', pg_temp.sles() - v_l, 1::bigint);
  PERFORM pg_temp.eq('P U3 no pending row left', pg_temp.pending_here(), 0::bigint);
  PERFORM pg_temp.eq('P deferred checks pass', pg_temp.commit_checks(), 'committed');
END
$p1$;

-- P second receipt (20 units, P(1)): the suite again, now with T5 against the first receipt; GREEN; completion.
DO $p2$
DECLARE
  v_calls text[] := ARRAY[pg_temp.post_call('P.f1', 'p-f1')];
BEGIN
  PERFORM pg_temp.suite('P receipt 2', v_calls, '20');
  PERFORM pg_temp.post('P forming P(1) GREEN', pg_temp.id('P.f1'), 'p-f1');
  PERFORM pg_temp.eq('P T1 both receipts', pg_temp.t1('P'), '80/80/80/96000/t/1;20/20/20/24000/t/1');
  PERFORM pg_temp.eq('P U3 no pending row left', pg_temp.pending_here(), 0::bigint);
  PERFORM pg_temp.complete('P completion', 'P', 'p-done');
  PERFORM pg_temp.eq('P done 100 = documents 100 = SLE 100; bin 1,200.00',
    (SELECT concat_ws('/', status, trim_scale(completed_quantity)) FROM public.manufacturing_orders WHERE id = pg_temp.id('P'))
    || '|' || trim_scale(pg_temp.fgqty()) || '|' || trim_scale(pg_temp.fgbin()), 'done/100|100|1200');
  PERFORM pg_temp.eq('P deferred checks pass', pg_temp.commit_checks(), 'committed');
END
$p2$;

-- ---------------------------------------------------------------------
-- C (on_completion): FORM postings hold the output; the suite on the completion's one receipt (100 units from both
-- calculations), T5 against P's receipts; RED; GREEN.
-- ---------------------------------------------------------------------
DO $c$
DECLARE
  v_calls text[] := ARRAY[pg_temp.complete_call('C', 'c-done')];
  v_l bigint;
BEGIN
  PERFORM pg_temp.post('C forming P(2)', pg_temp.id('C.f'), 'c-f');
  PERFORM pg_temp.post('C forming P(1)', pg_temp.id('C.f1'), 'c-f1');
  PERFORM pg_temp.eq('C no receipt before the completion', (SELECT count(*) FROM wardah_internal.mfg_fg_receipts_215
                                                           WHERE mo_id = pg_temp.id('C')), 0::bigint);
  PERFORM pg_temp.suite('C completion', v_calls, '100');
  -- RED U1 on on_completion: with approved taken from the document, the writer's 99 passes the receipt check; only the
  -- completion's general FG unit identity (a later, separate control) still stops it.
  PERFORM pg_temp.refused('C RED U1 approved from the document: 99 passes the receipt check',
    pg_temp.inj('doc-1') || format('SELECT pg_temp.patch(%L, %L, %L)', current_setting('mc.k'), current_setting('mc.approved'),
                                   'v_approved := p_units;'),
    v_calls, 'MFG_COMPLETE_FG_UNITS_MISMATCH');
  v_l := pg_temp.sles();
  PERFORM pg_temp.complete('C completion GREEN', 'C', 'c-done');
  PERFORM pg_temp.eq('C T1 one receipt of both calculations', pg_temp.t1('C'), '100/100/100/120000/t/1');
  PERFORM pg_temp.eq('C one SLE row', pg_temp.sles() - v_l, 1::bigint);
  PERFORM pg_temp.eq('C U3 no pending row left', pg_temp.pending_here(), 0::bigint);
  PERFORM pg_temp.eq('C bin 100 units 1,200.00', trim_scale(pg_temp.fgqty('52150215-0000-0000-0000-0000000001a2')) || '/'
                     || trim_scale(pg_temp.fgbin('52150215-0000-0000-0000-0000000001a2')), '100/1200');
  PERFORM pg_temp.eq('C deferred checks pass', pg_temp.commit_checks(), 'committed');
  PERFORM pg_temp.ok(pg_temp.recon_zero(), 'reconciliation zero after both policies');
END
$c$;

SELECT 'MC215 FG RECEIPT MATCH: ALL PASS (' || count(*) || ' checks)' FROM mc_checks;
ROLLBACK;
