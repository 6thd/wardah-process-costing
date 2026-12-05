-- Migration 213: history rows written before 213 (on a database through 212) and COMMITTED, for the unchanged snapshot
-- (213 rewrites none of them; their new columns stay NULL) and the readiness acceptance (each finding below once).
-- Organization 52090209-…-a1 (the 209 fixtures), November = P(1), December = P(0):
--   RH  November approved (1,000 started, 800 complete before the approval, 200 counted), one 209 move without a
--       reference; then a November labor input approved after the calculation (late, legacy), a November record on
--       the order after it was closed (after_close, legacy), and a submitted November record of 100.
--   RC  November's WIP log closed, with a submitted November record.
--   RD  a submitted labor input of December (the readiness acceptance approves it after 213 on the done order).
-- No accounting period is defined: November and December are reported missing (M4).
\set ON_ERROR_STOP on
BEGIN;
CREATE TABLE public.lc213_history_ids (k text PRIMARY KEY, id uuid NOT NULL);
\ir acceptance_209_fixtures.sql
CREATE FUNCTION pg_temp.srec(p_mo text, p_n integer, p_good numeric) RETURNS uuid LANGUAGE sql AS $fn$
  INSERT INTO wardah_internal.mfg_production_records_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    good_quantity, spoiled_quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, after_close, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id(p_mo), o.snapshot_id, o.operation_sequence, o.stage_id, o.work_center_id, p_good, 0,
         (pg_temp.p(p_n) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(p_n) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(p_n), pg_temp.p(p_n),
         0, false, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id(p_mo || '.sn')
  RETURNING id $fn$;
DO $history$
DECLARE v_r uuid;
BEGIN
  PERFORM pg_temp.mo('RH', 1, '[[10,1,"WC-E1"]]', '[[10,1,0]]');
  PERFORM pg_temp.wip('RH', 1, 1);
  PERFORM pg_temp.wip('RH', 1, 0);
  PERFORM pg_temp.move('RH', 'start', NULL, 1, 1, 1000);
  v_r := pg_temp.rec('RH', 1, 1, 800, 0, now() - interval '2 hours');
  PERFORM pg_temp.mv('RH', 1, 1, 'backflush', 800, 10000.00, v_r);
  PERFORM pg_temp.inp('RH', 1, 1, 'WC-M3', 'labor_hours', 540, now() - interval '2 hours');
  PERFORM pg_temp.count('RH', 1, 1, 200, 100, 50);
  PERFORM pg_temp.approve('RH Nov approve', (pg_temp.calc('RH Nov', 'RH', 1, 1)->>'id')::uuid);
  -- One transaction: the approval is placed an hour earlier so that the late rows below are late by 209's rule.
  ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 DISABLE TRIGGER USER;
  UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET approved_at = approved_at - interval '1 hour'
  WHERE mo_id = pg_temp.id('RH') AND approved_at IS NOT NULL;
  ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 ENABLE TRIGGER USER;
  PERFORM pg_temp.inp('RH', 1, 1, 'WC-M3', 'labor_hours', 60);
  PERFORM pg_temp.rec('RH', 1, 1, 10, 0, now() - interval '3 hours', true);
  PERFORM pg_temp.keep('RH.sub', pg_temp.srec('RH', 1, 100));
  INSERT INTO public.lc213_history_ids VALUES ('RH.sub', pg_temp.id('RH.sub'));

  PERFORM pg_temp.mo('RC', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('RC', 1, 1);
  PERFORM pg_temp.srec('RC', 1, 50);
  ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
  UPDATE public.stage_wip_log SET is_closed = true, closed_at = now() WHERE id = pg_temp.wip_id('RC', 1, 1);
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;

  PERFORM pg_temp.mo('RD', 1, '[[10,1,"WC-E1"]]');
  PERFORM pg_temp.wip('RD', 1, 0);
  INSERT INTO wardah_internal.mfg_production_inputs_206 (org_id, mo_id, snapshot_id, operation_sequence, stage_id, work_center_id,
    input_kind, activity, quantity, executed_from, executed_to, calendar_id, execution_local_date, execution_period_start,
    late_by_days, is_late, status, recorded_by, submitted_at, idempotency_key)
  SELECT o.org_id, pg_temp.id('RD'), o.snapshot_id, o.operation_sequence, o.stage_id, pg_temp.wc('WC-M3'), 'labor_hours', 'run', 8,
         (pg_temp.p(0) + time '00:10') AT TIME ZONE 'Asia/Riyadh', (pg_temp.p(0) + time '00:40') AT TIME ZONE 'Asia/Riyadh',
         (SELECT id FROM wardah_internal.mfg_period_calendars_206 WHERE org_id = o.org_id), pg_temp.p(0), pg_temp.p(0),
         0, false, 'submitted', pg_temp.uid('counter'), now(), gen_random_uuid()
  FROM wardah_internal.mo_bom_snapshot_operations_206 o WHERE o.snapshot_id = pg_temp.id('RD.sn')
  RETURNING id INTO v_r;
  INSERT INTO public.lc213_history_ids VALUES ('RD.inp', v_r), ('RD', pg_temp.id('RD'));
END
$history$;
COMMIT;
