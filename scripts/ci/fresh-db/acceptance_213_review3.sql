-- Migration 213, review 3 (owner, 2026-12-05): RED/GREEN probe of the two fixes.
--   P1: NaN, Infinity and -Infinity are refused in every quantity 213 places, reconciles, moves or approves.
--   P2: a reference or confirmation made only of white space (tab, line break, no-break space, ideographic space,
--       zero-width space) is refused, and the entry point, the approval re-check and the unique index share one
--       normalization, so two references that differ only by such characters or by case are the same reference.
-- It uses only objects that exist in both versions of 213 (the RPCs, the tables and the 209 fixtures), so it runs on a
-- database built with 213 as of 252518dd (RED) and with the fixed 213 (GREEN). Every observation is compared with the
-- value the fix must give; the run ends with LC213_REVIEW3_FAILED and the list of differences, or prints
-- LATE_COSTING_PERIOD_213_REVIEW3_OK. Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null
SET LOCAL client_min_messages = warning;
\ir acceptance_209_fixtures.sql
CREATE TEMP TABLE probe (label text, got text, want text);
CREATE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO probe SELECT p_label, p_got, p_want WHERE p_got IS DISTINCT FROM p_want $fn$;
-- The outcome of a call as p_user: 'OK' or the error message up to the first colon, never raised.
CREATE FUNCTION pg_temp.try(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_got text;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', (SELECT id::text FROM sc_users WHERE k = p_user), true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', (SELECT id FROM sc_users WHERE k = p_user), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb';
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := split_part(SQLERRM, ':', 1);
  END;
  PERFORM set_config('role', 'none', true);
  RETURN v_got;
END
$fn$;
-- The outcome of a statement run as the table owner (the path no RPC guards): 'OK' or the message up to the first colon,
-- or 'unique' for a unique-index violation.
CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $fn$
BEGIN
  BEGIN
    EXECUTE p_sql;
    RETURN 'OK';
  EXCEPTION
    WHEN unique_violation THEN RETURN 'unique';
    WHEN OTHERS THEN RETURN split_part(SQLERRM, ':', 1);
  END;
END
$fn$;
-- A move through the 213 entry point: units as SQL text so that NaN and Infinity reach it as values.
CREATE FUNCTION pg_temp.mv(p_mo text, p_units text, p_ref text, p_conf text DEFAULT NULL, p_on date DEFAULT NULL) RETURNS text
LANGUAGE sql AS $fn$
  SELECT pg_temp.try('counter', format(
    'public.rpc_record_stage_move_213(%L, %L, ''start'', NULL, %L, %L, %L::numeric, %L, %L, %L, NULL, gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), pg_temp.p(0), p_units,
    COALESCE(p_on, pg_temp.p(0)), p_ref, p_conf)) $fn$;
-- A move written directly by the owner, copied from a template move with new units and reference.
CREATE FUNCTION pg_temp.mv_own(p_tpl uuid, p_units text, p_ref text) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.own(format(
    'INSERT INTO wardah_internal.mfg_stage_moves_209 (org_id, mo_id, kind, from_stage_id, to_stage_id, period_start, units,
       moved_on, recorded_by, idempotency_key, source_ref)
     SELECT org_id, mo_id, kind, from_stage_id, to_stage_id, period_start, %L::numeric, moved_on + 1, recorded_by,
            gen_random_uuid(), %L FROM wardah_internal.mfg_stage_moves_209 WHERE id = %L', p_units, p_ref, p_tpl)) $fn$;
CREATE FUNCTION pg_temp.srec(p_mo text, p_good text) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.own(format(
    'INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
       good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
       late_by_days, is_late, after_close, status, recorded_by, submitted_at, idempotency_key)
     SELECT o.org_id, %L, o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, %L::numeric, 0,
            (%L::date + time ''00:10'') AT TIME ZONE ''Asia/Riyadh'', (%L::date + time ''00:40'') AT TIME ZONE ''Asia/Riyadh'',
            (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), %L::date, %L::date,
            0, false, false, ''submitted'', %L, now(), gen_random_uuid()
     FROM wardah_internal.mo_bom_snapshot_operations_206 o JOIN wardah_internal.mo_bom_snapshots_206 sn ON sn.id = o.snapshot_id
     WHERE sn.mo_id = %L AND sn.status = ''approved'' AND o.stage_id = %L',
    pg_temp.id(p_mo), p_good, pg_temp.p(0), pg_temp.p(0), pg_temp.p(0), pg_temp.p(0), pg_temp.uid('counter'),
    pg_temp.id(p_mo), pg_temp.st(1))) $fn$;
CREATE FUNCTION pg_temp.sinp(p_mo text, p_qty text) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.own(format(
    'INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
       input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
       late_by_days, is_late, status, recorded_by, submitted_at, idempotency_key)
     SELECT o.org_id, %L, o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, ''labor_hours'', ''run'', %L::numeric,
            (%L::date + time ''00:10'') AT TIME ZONE ''Asia/Riyadh'', (%L::date + time ''00:40'') AT TIME ZONE ''Asia/Riyadh'',
            (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), %L::date, %L::date,
            0, false, ''submitted'', %L, now(), gen_random_uuid()
     FROM wardah_internal.mo_bom_snapshot_operations_206 o JOIN wardah_internal.mo_bom_snapshots_206 sn ON sn.id = o.snapshot_id
     WHERE sn.mo_id = %L AND sn.status = ''approved'' AND o.stage_id = %L',
    pg_temp.id(p_mo), p_qty, pg_temp.p(0), pg_temp.p(0), pg_temp.p(0), pg_temp.p(0), pg_temp.uid('counter'),
    pg_temp.id(p_mo), pg_temp.st(1))) $fn$;
CREATE FUNCTION pg_temp.cnt(p_mo text, p_units text, p_mat text DEFAULT '100', p_conv text DEFAULT '50') RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.try('counter', format(
    'public.rpc_record_stage_period_count_209(%L, %L, %L, %L, %L::numeric, %L::numeric, %L::numeric, %L, NULL, ''review 3'', gen_random_uuid())',
    '52090209-0000-0000-0000-0000000000a1', pg_temp.id(p_mo), pg_temp.st(1), pg_temp.p(0), p_units, p_mat, p_conv,
    LEAST(pg_temp.pend(0), (now() AT TIME ZONE 'Asia/Riyadh')::date))) $fn$;

INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52090209-0000-0000-0000-0000000000c1', 'manufacturing.late_quantity.record'),
  ('52090209-0000-0000-0000-0000000000c2', 'manufacturing.production_inputs.approve')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;

DO $probe$
DECLARE
  v_ws text;
  v_rec uuid;
  v_tpl uuid;
  v_nan uuid;
  v_n integer := 0;
BEGIN
  PERFORM pg_temp.mo('RV', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('RV', 1, 0);

  -- ---------------------------------------------------------------- P1 --
  -- Controls: finite values pass on every path probed below.
  PERFORM pg_temp.chk('P1 control move 5', pg_temp.mv('RV', '5', 'RV-CTRL-1'), 'OK');
  PERFORM pg_temp.chk('P1 control record 5', pg_temp.srec('RV', '5'), 'OK');
  PERFORM pg_temp.chk('P1 control input 2.5', pg_temp.sinp('RV', '2.5'), 'OK');
  PERFORM pg_temp.chk('P1 control count 10', pg_temp.cnt('RV', '10'), 'OK');
  v_tpl := (SELECT id FROM wardah_internal.mfg_stage_moves_209 WHERE source_ref = 'RV-CTRL-1');
  PERFORM pg_temp.chk('P1 control owner move 6', pg_temp.mv_own(v_tpl, '6', 'RV-CTRL-2'), 'OK');
  -- Refusals. (-Infinity is already refused by `> 0` / `>= 0`; it is probed so that it stays refused.)
  PERFORM pg_temp.chk('P1 move NaN', pg_temp.mv('RV', 'NaN', 'RV-NAN'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 move Infinity', pg_temp.mv('RV', 'Infinity', 'RV-INF'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 move -Infinity refused', CASE WHEN pg_temp.mv('RV', '-Infinity', 'RV-NINF') = 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  PERFORM pg_temp.chk('P1 owner move NaN', pg_temp.mv_own(v_tpl, 'NaN', 'RV-OWN-NAN'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 owner move Infinity', pg_temp.mv_own(v_tpl, 'Infinity', 'RV-OWN-INF'), 'MFG_QUANTITY_NOT_FINITE');
  -- (A recorded move's units cannot change anyway: 209 history immutability. Probed so that it stays refused.)
  PERFORM pg_temp.chk('P1 owner move update to NaN refused', CASE pg_temp.own(format(
    'UPDATE wardah_internal.mfg_stage_moves_209 SET units = ''NaN'' WHERE id = %L', v_tpl)) WHEN 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  PERFORM pg_temp.chk('P1 record good NaN', pg_temp.srec('RV', 'NaN'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 record good Infinity', pg_temp.srec('RV', 'Infinity'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 record good -Infinity refused', CASE WHEN pg_temp.srec('RV', '-Infinity') = 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  PERFORM pg_temp.chk('P1 input NaN', pg_temp.sinp('RV', 'NaN'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 input Infinity', pg_temp.sinp('RV', 'Infinity'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 count units NaN', pg_temp.cnt('RV', 'NaN'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 count units Infinity', pg_temp.cnt('RV', 'Infinity'), 'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 count material NaN refused', CASE WHEN pg_temp.cnt('RV', '10', 'NaN') = 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  -- A reconciliation row never holds a non-finite quantity, even written by the owner.
  v_rec := (SELECT id FROM wardah_internal.mfg_production_records_206 WHERE mo_id = pg_temp.id('RV') LIMIT 1);
  FOREACH v_ws IN ARRAY ARRAY['5', 'NaN', 'Infinity'] LOOP
    PERFORM pg_temp.chk('P1 owner reconciliation good ' || v_ws, CASE pg_temp.own(format(
      'INSERT INTO wardah_internal.mfg_late_qty_reconciliations_213 (org_id, mo_id, stage_id, record_id, source_period_start,
         target_period_start, source_chain, good_units, spoiled_units, reason, recorded_by, idempotency_key)
       VALUES (%L, %L, %L, %L, %L, %L, ''["x"]'', %L::numeric, 0, ''r'', %L, gen_random_uuid())',
      '52090209-0000-0000-0000-0000000000a1', pg_temp.id('RV'), pg_temp.st(1), v_rec, pg_temp.p(1), pg_temp.p(0), v_ws,
      pg_temp.uid('counter'))) WHEN 'OK' THEN 'accepted' ELSE 'refused' END, CASE v_ws WHEN '5' THEN 'accepted' ELSE 'refused' END);
  END LOOP;
  -- A row written before 213 with NaN (simulated: written with triggers off) is never approved or placed.
  SET LOCAL session_replication_role = replica;
  PERFORM pg_temp.srec('RV', 'NaN');
  PERFORM pg_temp.sinp('RV', 'Infinity');
  SET LOCAL session_replication_role = origin;
  v_nan := (SELECT id FROM wardah_internal.mfg_production_records_206 WHERE mo_id = pg_temp.id('RV') AND good_quantity = 'NaN' LIMIT 1);
  PERFORM pg_temp.chk('P1 legacy NaN record approval', pg_temp.try('checker', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''approve'', NULL)', '52090209-0000-0000-0000-0000000000a1', v_nan)),
    'MFG_QUANTITY_NOT_FINITE');
  PERFORM pg_temp.chk('P1 legacy Infinity input approval', pg_temp.try('checker', format(
    'public.rpc_transition_production_entry_206(%L, ''input'', %L, ''approve'', NULL)', '52090209-0000-0000-0000-0000000000a1',
    (SELECT id FROM wardah_internal.mfg_production_inputs_206 WHERE mo_id = pg_temp.id('RV') AND quantity = 'Infinity' LIMIT 1))),
    'MFG_QUANTITY_NOT_FINITE');

  -- ---------------------------------------------------------------- P2 --
  PERFORM pg_temp.chk('P2 control reconciliation reason', pg_temp.try('counter', format(
    'public.rpc_record_late_qty_reconciliation_213(%L, %L, %L, gen_random_uuid())', '52090209-0000-0000-0000-0000000000a1', v_rec,
    'counted twice')), 'MFG_LATE_RECONCILIATION_INVALID');
  -- White space only, one character class at a time: tab, line break, CR+LF, no-break space, ideographic space,
  -- zero-width space, byte-order mark, and a mix.
  FOREACH v_ws IN ARRAY ARRAY[E'\t', E'\n', E'\r\n', E' ', E'　', E'​', E'﻿', E' \t  　 '] LOOP
    v_n := v_n + 1;
    PERFORM pg_temp.chk('P2 reference white space #' || v_n, pg_temp.mv('RV', (100 + v_n)::text, v_ws), 'MFG_MOVE_SOURCE_REF_REQUIRED');
    PERFORM pg_temp.chk('P2 owner reference white space #' || v_n, pg_temp.mv_own(v_tpl, (200 + v_n)::text, v_ws), 'MFG_MOVE_SOURCE_REF_REQUIRED');
    PERFORM pg_temp.chk('P2 reconciliation reason white space #' || v_n, pg_temp.try('counter', format(
      'public.rpc_record_late_qty_reconciliation_213(%L, %L, %L, gen_random_uuid())', '52090209-0000-0000-0000-0000000000a1', v_rec, v_ws)),
      'MFG_LATE_RECONCILIATION_REASON_REQUIRED');
  END LOOP;
  -- A look-alike (same route, date and units as RV-CTRL-1) with a confirmation made only of white space.
  v_n := 0;
  FOREACH v_ws IN ARRAY ARRAY[E'\t', E' ', E'　​'] LOOP
    v_n := v_n + 1;
    PERFORM pg_temp.chk('P2 confirmation white space #' || v_n, pg_temp.mv('RV', '5', 'RV-LOOK-' || v_n, v_ws),
                        'MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED');
  END LOOP;
  -- The table constraint itself (review 4): a reason made only of white space is refused on a direct owner insert; a
  -- comparison with = would let it through, since the normalized value is NULL.
  v_n := 0;
  FOREACH v_ws IN ARRAY ARRAY[E'\t', E'\u00A0', E'\u3000', E' \n\u200B '] LOOP
    v_n := v_n + 1;
    PERFORM pg_temp.chk('P2 owner reconciliation reason white space #' || v_n, CASE pg_temp.own(format(
      'INSERT INTO wardah_internal.mfg_late_qty_reconciliations_213 (org_id, mo_id, stage_id, record_id, source_period_start,
         target_period_start, source_chain, good_units, spoiled_units, reason, recorded_by, idempotency_key)
       VALUES (%L, %L, %L, %L, %L, %L, ''["x"]'', 5, 0, %L, %L, gen_random_uuid())',
      '52090209-0000-0000-0000-0000000000a1', pg_temp.id('RV'), pg_temp.st(1), v_rec, pg_temp.p(1), pg_temp.p(0), v_ws,
      pg_temp.uid('counter'))) WHEN 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  END LOOP;
  PERFORM pg_temp.chk('P2 control confirmation', pg_temp.mv('RV', '5', 'RV-LOOK-OK', E' second shift, sheet 14\t'), 'OK');
  PERFORM pg_temp.chk('P2 stored confirmation is normalized',
    (SELECT similar_confirmation FROM wardah_internal.mfg_stage_moves_209 WHERE source_ref = 'RV-LOOK-OK'), 'second shift, sheet 14');
  PERFORM pg_temp.chk('P2 owner update of the confirmation to white space refused', CASE pg_temp.own(format(
    'UPDATE wardah_internal.mfg_stage_moves_209 SET similar_confirmation = %L WHERE source_ref = ''RV-LOOK-OK''', E'\u00A0'))
    WHEN 'OK' THEN 'accepted' ELSE 'refused' END, 'refused');
  -- One normalization: the entry point, the approval re-check and the index treat these as the reference RV-117.
  PERFORM pg_temp.chk('P2 control RV-117', pg_temp.mv('RV', '17', 'RV-117'), 'OK');
  PERFORM pg_temp.chk('P2 duplicate with NBSP and tab', pg_temp.mv('RV', '18', E' rv-117\t'), 'MFG_MOVE_SOURCE_REF_DUPLICATE');
  PERFORM pg_temp.chk('P2 duplicate with ideographic space', pg_temp.mv('RV', '19', E'Rv-117　'), 'MFG_MOVE_SOURCE_REF_DUPLICATE');
  PERFORM pg_temp.chk('P2 duplicate with zero-width space', pg_temp.mv('RV', '20', E'​RV-117'), 'MFG_MOVE_SOURCE_REF_DUPLICATE');
  PERFORM pg_temp.chk('P2 owner duplicate (index) with line break', pg_temp.mv_own(v_tpl, '21', E'rv-117\n'), 'unique');
  PERFORM pg_temp.chk('P2 owner duplicate (index) with NBSP', pg_temp.mv_own(v_tpl, '22', E' RV-117'), 'unique');
  -- The stored reference is the normalized text on both paths.
  PERFORM pg_temp.chk('P2 owner insert stores normalized', pg_temp.mv_own(v_tpl, '23', E'　RV-200\t'), 'OK');
  PERFORM pg_temp.chk('P2 owner stored value',
    (SELECT string_agg(source_ref, ',') FROM wardah_internal.mfg_stage_moves_209 WHERE upper(source_ref) LIKE '%RV-200%'), 'RV-200');
  PERFORM pg_temp.chk('P2 RPC stores normalized', pg_temp.mv('RV', '24', E' RV-201　'), 'OK');
  PERFORM pg_temp.chk('P2 RPC stored value',
    (SELECT string_agg(source_ref, ',') FROM wardah_internal.mfg_stage_moves_209 WHERE upper(source_ref) LIKE '%RV-201%'), 'RV-201');
  -- Interior characters are kept: RV 117 and RV-117 are different references.
  PERFORM pg_temp.chk('P2 interior space is kept', pg_temp.mv('RV', '25', 'RV 117'), 'OK');
END
$probe$;
\o
SELECT CASE WHEN count(*) = 0 THEN 'LATE_COSTING_PERIOD_213_REVIEW3_OK'
            ELSE 'LC213_REVIEW3_FAILED: ' || string_agg(label || ' [got ' || COALESCE(got, 'NULL') || ']', '; ' ORDER BY label) END
FROM probe;
ROLLBACK;
