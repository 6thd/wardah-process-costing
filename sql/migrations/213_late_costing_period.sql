-- 213: Costing period separate from the execution period; per-cause freeze; explicit late-quantity reconciliations;
-- one entry point for 209 stage moves with a mandatory operational reference.
--
-- Decision: docs/db/GROUP_E_230_DECISION_PAPER.md group E (E1-a = 3, E1-b = 2, E2 = 4, E4 = 1) and the approved M213
-- design docs/db/LATE_COSTING_PERIOD_213_DESIGN.md (owner approval 2026-12-05 on 1134342d: Q1-Q7 option (a), amendments
-- M1-M6, review 2 fixes P1 and P2, reference uniqueness per organization, reuse of a rejected move's reference).
-- Runbook: docs/db/LATE_COSTING_PERIOD_213_RUNBOOK.md. Reference model: docs/db/late-costing-period-213/reference_213.py.
--
-- Before 213 (after 212): an entry approved after its period's 209 calculation was approved, an entry on a closed order,
-- or a record whose automatic issue charged another month's WIP log is refused fail-closed by the stage-cost engine
-- (STAGE_COST_LATE_PERIOD_UNDECIDED); the automatic issue always charges the current local month's WIP log; a 209 move
-- carries no operational reference.
--
-- After 213:
--   1. 206 records and inputs carry costing_period_start / costing_period_basis / late_qty_reconciliation_id, written
--      once in the approval transaction (rpc_transition_production_entry_206) under the 206 order lock, never changed
--      (MFG_COSTING_PERIOD_IMMUTABLE). Rows approved before 213 keep NULL (no backfill, Q1).
--   2. A labor or machine input goes to the first month of its key (order, stage) not frozen by an approved or posted
--      calculation (E1-a); none up to the local current month: MFG_LATE_NO_OPEN_COSTING_PERIOD.
--   3. A record in a frozen month needs an approved reconciliation (E1-b): the units stayed in ending WIP of every
--      approved month from the source to the pinned target (M1), the pinned target and source chain are re-verified at
--      reconciliation approval and at record approval (M2), and the cumulative cap is re-checked under the order lock
--      (M3). Rejecting or withdrawing the record releases its unconsumed approved reconciliation, kept for audit (P1).
--   4. The automatic issue charges the WIP log of the record's costing period (current month: the 211 behaviour; an
--      earlier month: its open log, else MFG_LATE_QTY_WIP_ROW_CLOSED / MFG_LATE_QTY_WIP_ROW_MISSING).
--   5. 209 reads COALESCE(costing_period_start, execution_period_start); a pre-213 late row is refused
--      STAGE_COST_LATE_LEGACY_ENTRY; a backflush charged outside its record's costing period is
--      STAGE_COST_COSTING_PERIOD_INVARIANT. Expected material (C7) uses the costing period.
--   6. 209 moves: rpc_record_stage_move_213 for ordinary and late moves (moved_on = real date, period_start = costing
--      period), mandatory reference unique per organization among non-rejected moves, look-alike = warning needing a
--      documented confirmation; rpc_record_stage_move_209 is closed to clients and a trigger refuses any new move
--      without a reference. Approving a move or count in a frozen period is refused MFG_LATE_QTY_PERIOD_FROZEN.
--   7. Entries approved on a done order are listed in mfg_closed_order_late_effects_213 (open until 215 settles them).
--
-- Replaced function bodies (each pinned by md5(prosrc); textual edits keep owner, ACL, SECURITY DEFINER, search_path):
--   public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)   placement, release (P1)
--   wardah_internal.mfg_production_immutable_206()                          three costing columns join the workflow list
--   wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)                 the WIP log of the costing period
--   wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)    costing-period reads, late block
--   wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)            expected by costing period
--   public.rpc_decide_stage_move_209(uuid,uuid,text,text)                   frozen period, reference, closed order
--   public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)           frozen period
--   public.create_role_from_template(uuid,uuid,character varying,uuid)      explicit key out of wildcard expansion
-- Pinned and unchanged: rpc_record_stage_move_209 (EXECUTE revoked from clients), mfg_issue_lock_wip_207,
-- mfg_sc_gates_209.
-- Review 3 (owner, 2026-12-05; runbook §9): every quantity 213 places, reconciles, moves or approves is finite
-- (MFG_QUANTITY_NOT_FINITE), text made only of white space is no reference, confirmation or reason, and one key function
-- (mfg_move_ref_key_213) serves the unique index, the entry point's duplicate check and the approval re-check.
-- No data change: no existing row is rewritten; no grant to any role.
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regprocedure('wardah_internal.mfg_costing_frozen_213(uuid,uuid,date)') IS NOT NULL
     OR to_regclass('wardah_internal.mfg_late_qty_reconciliations_213') IS NOT NULL THEN
    RAISE EXCEPTION 'M213_ALREADY_APPLIED';
  END IF;
  IF to_regprocedure('wardah_internal.org_local_date_212(uuid,timestamp with time zone)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'M213_REQUIRES_M212';
  END IF;
  FOR v_pin IN
    SELECT * FROM (VALUES
      ('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', '7726e46924ef5244a4a2c5cafe77fc66', 'TRANSITION_206'),
      ('wardah_internal.mfg_production_immutable_206()', '1237cdf0377c09260b9d1346fa01031e', 'IMMUTABLE_206'),
      ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', 'bb2f10405b95b174c90177883bd53f24', 'BACKFLUSH_207'),
      ('wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)', 'b42cc3e8363125d86a20e4175b33e83f', 'LOCK_WIP_207'),
      ('wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)', 'ae3213750a7e44838c356fa67d3b88fc', 'GATHER_209'),
      ('wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)', 'cdc1368b06a9ccf2ac0a08839da63d81', 'ISSUE_PERIOD_209'),
      ('wardah_internal.mfg_sc_gates_209(uuid,boolean)', 'a7d8228f925cadf8c43de4ac4ef49ba0', 'GATES_209'),
      ('public.rpc_record_stage_period_count_209(uuid,uuid,uuid,date,numeric,numeric,numeric,date,uuid,text,uuid)', '1d09f142ac33f5007b2a0fe61b43d033', 'RECORD_COUNT_209'),
      ('public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)', 'da26a892be1d05a96e0636c0e05f1e7c', 'DECIDE_COUNT_209'),
      ('public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', '1f28d3908cb32f577f2ab65fd6286f74', 'RECORD_MOVE_209'),
      ('public.rpc_decide_stage_move_209(uuid,uuid,text,text)', '7adbc7209d5cfaf3394e71238041abdc', 'DECIDE_MOVE_209'),
      ('public.create_role_from_template(uuid,uuid,character varying,uuid)', '22c4a6d6a3c31618270b199c2137f3e9', 'TEMPLATE')
    ) AS t(sig, md5, tag)
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M213_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.permissions WHERE permission_key IN ('manufacturing.late_quantity.record',
                                                                      'manufacturing.late_quantity.approve')) THEN
    RAISE EXCEPTION 'M213_PERMISSION_KEY_EXISTS';
  END IF;
END
$preflight$;

-- Owner, ACL, SECURITY DEFINER and search_path of the replaced functions, compared in the postflight.
DROP TABLE IF EXISTS pg_temp.m213_preimage;
CREATE TEMP TABLE m213_preimage AS
SELECT p.oid, p.proowner, p.proacl, p.prosecdef, p.proconfig
FROM pg_proc p
WHERE p.oid IN (
  to_regprocedure('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'),
  to_regprocedure('wardah_internal.mfg_production_immutable_206()'),
  to_regprocedure('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)'),
  to_regprocedure('wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)'),
  to_regprocedure('wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)'),
  to_regprocedure('public.rpc_decide_stage_move_209(uuid,uuid,text,text)'),
  to_regprocedure('public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)'),
  to_regprocedure('public.create_role_from_template(uuid,uuid,character varying,uuid)'));

-- ---------------------------------------------------------------------------
-- 0. Value guards (review 3, 2026-12-05): finite quantities (P1) and one text normalization (P2).
-- ---------------------------------------------------------------------------
-- P1: numeric NaN compares greater than every number and Infinity is greater than any bound, so `x > 0` and `x >= 0`
-- accept NaN and Infinity. Every quantity 213 places, reconciles, moves or approves must be finite.
CREATE FUNCTION wardah_internal.mfg_qty_finite_213(p numeric)
RETURNS boolean
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path TO ''
AS $fn$
  SELECT p IS NULL OR p NOT IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
$fn$;

-- P2: btrim() strips the ASCII space only, so a tab, a line break, a no-break space or an ideographic space survives it.
-- One function trims leading and trailing white space and invisible edge characters (the Unicode White_Space set plus
-- U+180E, U+200B-U+200D, U+2060, U+FEFF) and returns NULL when nothing is left. Interior characters are kept as typed.
-- Explicit code points, not [[:space:]], so the result does not depend on the database locale (IMMUTABLE holds).
CREATE FUNCTION wardah_internal.mfg_text_norm_213(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path TO ''
AS $fn$
  SELECT NULLIF(pg_catalog.regexp_replace(p,
    '^[\u0009-\u000D \u0085  ᠎ -‍    ⁠　﻿]+|[\u0009-\u000D \u0085  ᠎ -‍    ⁠　﻿]+$',
    '', 'g'), '')
$fn$;

-- P2: the reference key. The unique index, the entry point's duplicate check and the approval re-check all call this
-- one function, so they cannot disagree on what "the same reference" is.
CREATE FUNCTION wardah_internal.mfg_move_ref_key_213(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path TO ''
AS $fn$
  SELECT pg_catalog.upper(wardah_internal.mfg_text_norm_213(p))
$fn$;

-- P1: a non-finite quantity is refused on insert and on any change of the listed columns (TG_ARGV), on every path.
CREATE FUNCTION wardah_internal.mfg_qty_finite_guard_213()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_row jsonb := pg_catalog.to_jsonb(NEW);
  v_col text;
BEGIN
  FOREACH v_col IN ARRAY TG_ARGV LOOP
    IF v_row->>v_col IN ('NaN', 'Infinity', '-Infinity') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_QUANTITY_NOT_FINITE: ' || TG_TABLE_NAME || '.' || v_col,
        DETAIL = format('%s = %s', v_col, v_row->>v_col);
    END IF;
  END LOOP;
  RETURN NEW;
END
$fn$;
CREATE TRIGGER mfg_production_records_206_finite_213
  BEFORE INSERT OR UPDATE OF good_quantity, spoiled_quantity ON wardah_internal.mfg_production_records_206
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_qty_finite_guard_213('good_quantity', 'spoiled_quantity');
CREATE TRIGGER mfg_production_inputs_206_finite_213
  BEFORE INSERT OR UPDATE OF quantity ON wardah_internal.mfg_production_inputs_206
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_qty_finite_guard_213('quantity');
CREATE TRIGGER mfg_stage_moves_209_finite_213
  BEFORE INSERT OR UPDATE OF units ON wardah_internal.mfg_stage_moves_209
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_qty_finite_guard_213('units');
CREATE TRIGGER mfg_stage_period_counts_209_finite_213
  BEFORE INSERT OR UPDATE OF units, material_pct, conversion_pct ON wardah_internal.mfg_stage_period_counts_209
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_qty_finite_guard_213('units', 'material_pct', 'conversion_pct');

-- ---------------------------------------------------------------------------
-- 1. Permission catalog (design §4.10): record = has_permission; approve = explicit grant only, outside the wildcard.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id, resource, resource_ar, action, action_ar, permission_key, description, description_ar)
SELECT m.id, v.resource, v.resource_ar, v.action, v.action_ar, v.key, v.description, v.description_ar
FROM public.modules m CROSS JOIN (VALUES
  ('late_quantity', 'الكمية المتأخرة', 'record', 'تسجيل', 'manufacturing.late_quantity.record',
   'Record a late-quantity reconciliation for a production record whose execution period is frozen by an approved calculation',
   'تسجيل تسوية كمية متأخرة لسجل إنتاج فترة تنفيذه مجمّدة بحساب معتمد'),
  ('late_quantity', 'الكمية المتأخرة', 'approve', 'اعتماد', 'manufacturing.late_quantity.approve',
   'Approve or reject a late-quantity reconciliation recorded by someone else (explicit grant only)',
   'اعتماد تسوية كمية متأخرة سجّلها غيرك أو رفضها (منح صريح فقط)')
) AS v(resource, resource_ar, action, action_ar, key, description, description_ar)
WHERE m.name = 'manufacturing';

DO $template$
DECLARE
  c_sig CONSTANT text := 'public.create_role_from_template(uuid,uuid,character varying,uuid)';
  c_list_old CONSTANT text := E'''manufacturing.period_variances.approve'',\n';
  c_list_new CONSTANT text := E'''manufacturing.period_variances.approve'',\n                 ''manufacturing.late_quantity.approve'',\n';
  c_note_old CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209 and\n    -- M210 only narrow template expansion above.';
  c_note_new CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209,\n    -- M210 and M213 only narrow template expansion above.';
  v_src text;
  v_new text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_list_old, ''))) / length(c_list_old) <> 1
     OR (length(v_src) - length(replace(v_src, c_note_old, ''))) / length(c_note_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M213_TEMPLATE_BODY_UNEXPECTED';
  END IF;
  v_new := replace(replace(v_src, c_list_old, c_list_new), c_note_old, c_note_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M213_TEMPLATE_BODY_NOT_WRITTEN';
  END IF;
END
$template$;

-- ---------------------------------------------------------------------------
-- 2. Late-quantity reconciliations (design §4.4): append-only; forward transitions only.
-- ---------------------------------------------------------------------------
CREATE TABLE wardah_internal.mfg_late_qty_reconciliations_213 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  record_id uuid NOT NULL REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  source_period_start date NOT NULL CHECK (extract(day FROM source_period_start) = 1),
  target_period_start date NOT NULL CHECK (extract(day FROM target_period_start) = 1),
  source_chain jsonb NOT NULL CHECK (jsonb_typeof(source_chain) = 'array' AND jsonb_array_length(source_chain) > 0),
  units_source text NOT NULL DEFAULT 'in_ending_wip_of_approved_periods'
    CHECK (units_source = 'in_ending_wip_of_approved_periods'),
  good_units numeric NOT NULL CHECK (good_units >= 0 AND wardah_internal.mfg_qty_finite_213(good_units)),
  spoiled_units numeric NOT NULL CHECK (spoiled_units >= 0 AND wardah_internal.mfg_qty_finite_213(spoiled_units)),
  units numeric GENERATED ALWAYS AS (good_units + spoiled_units) STORED,
  reason text NOT NULL CHECK (reason IS NOT DISTINCT FROM wardah_internal.mfg_text_norm_213(reason)),
  status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','approved','rejected','released')),
  recorded_by uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid,
  decided_at timestamptz,
  decision_reason text,
  consumed_at timestamptz,
  released_at timestamptz,
  released_reason text CHECK (released_reason IN ('record_rejected','record_withdrawn')),
  released_by uuid,
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  CHECK (target_period_start > source_period_start),
  CHECK (good_units + spoiled_units > 0),
  CHECK (status = 'recorded' OR (decided_by IS NOT NULL AND decided_at IS NOT NULL)),
  CHECK (status NOT IN ('approved','released') OR decided_by <> recorded_by),
  CHECK (consumed_at IS NULL OR status = 'approved'),
  CHECK (NOT (consumed_at IS NOT NULL AND status = 'released')),
  CHECK ((status = 'released') = (released_at IS NOT NULL AND released_by IS NOT NULL AND released_reason IS NOT NULL))
);
CREATE UNIQUE INDEX mfg_late_qty_reconciliations_213_approved
  ON wardah_internal.mfg_late_qty_reconciliations_213 (record_id, target_period_start) WHERE status = 'approved';
CREATE INDEX mfg_late_qty_reconciliations_213_key
  ON wardah_internal.mfg_late_qty_reconciliations_213 (mo_id, stage_id, status);
CREATE INDEX mfg_late_qty_reconciliations_213_record
  ON wardah_internal.mfg_late_qty_reconciliations_213 (record_id);

-- recorded -> approved | rejected (the decision columns); approved (unconsumed) -> consumed (consumed_at once);
-- approved (unconsumed) -> released only from the 206 reject/withdraw path (transaction GUC naming the record, P1).
-- Nothing else, for any role, ever (MFG_LATE_RECONCILIATION_IMMUTABLE).
CREATE FUNCTION wardah_internal.mfg_late_recon_guard_213()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  -- units is GENERATED: NULL in NEW of a BEFORE trigger, so it is never compared (its inputs are).
  c_decision CONSTANT text[] := ARRAY['status','decided_by','decided_at','decision_reason','units'];
  c_release CONSTANT text[] := ARRAY['status','released_at','released_reason','released_by','units'];
  c_consume CONSTANT text[] := ARRAY['consumed_at','units'];
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_IMMUTABLE';
  END IF;
  IF (
       (OLD.status = 'recorded' AND NEW.status IN ('approved','rejected')
        AND (to_jsonb(NEW) - c_decision) = (to_jsonb(OLD) - c_decision))
    OR (OLD.status = 'approved' AND NEW.status = 'approved' AND OLD.consumed_at IS NULL AND NEW.consumed_at IS NOT NULL
        AND (to_jsonb(NEW) - c_consume) = (to_jsonb(OLD) - c_consume))
    OR (OLD.status = 'approved' AND NEW.status = 'released' AND OLD.consumed_at IS NULL
        AND COALESCE(current_setting('wardah.mfg_late_release_213', true), '') = OLD.record_id::text
        AND (to_jsonb(NEW) - c_release) = (to_jsonb(OLD) - c_release))) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_IMMUTABLE';
END
$fn$;
CREATE TRIGGER mfg_late_qty_reconciliations_213_guard
  BEFORE UPDATE OR DELETE ON wardah_internal.mfg_late_qty_reconciliations_213
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_late_recon_guard_213();
CREATE TRIGGER mfg_late_qty_reconciliations_213_no_truncate
  BEFORE TRUNCATE ON wardah_internal.mfg_late_qty_reconciliations_213
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.mfg_late_recon_guard_213();

-- ---------------------------------------------------------------------------
-- 3. Costing period on 206 records and inputs (design §4.1).
-- ---------------------------------------------------------------------------
ALTER TABLE wardah_internal.mfg_production_records_206
  ADD COLUMN costing_period_start date,
  ADD COLUMN costing_period_basis text,
  ADD COLUMN late_qty_reconciliation_id uuid REFERENCES wardah_internal.mfg_late_qty_reconciliations_213(id) ON DELETE RESTRICT,
  ADD CONSTRAINT mfg_production_records_206_costing_213 CHECK (
    (costing_period_start IS NULL) = (costing_period_basis IS NULL)
    AND (costing_period_start IS NULL OR (extract(day FROM costing_period_start) = 1
                                          AND costing_period_start >= execution_period_start))
    AND (costing_period_basis IS NULL OR costing_period_basis IN ('execution','routed_cost','reconciled_qty'))
    AND ((costing_period_basis = 'reconciled_qty') IS NOT DISTINCT FROM (late_qty_reconciliation_id IS NOT NULL)
         OR (costing_period_basis IS NULL AND late_qty_reconciliation_id IS NULL)));
ALTER TABLE wardah_internal.mfg_production_inputs_206
  ADD COLUMN costing_period_start date,
  ADD COLUMN costing_period_basis text,
  ADD COLUMN late_qty_reconciliation_id uuid REFERENCES wardah_internal.mfg_late_qty_reconciliations_213(id) ON DELETE RESTRICT,
  ADD CONSTRAINT mfg_production_inputs_206_costing_213 CHECK (
    (costing_period_start IS NULL) = (costing_period_basis IS NULL)
    AND (costing_period_start IS NULL OR (extract(day FROM costing_period_start) = 1
                                          AND costing_period_start >= execution_period_start))
    AND (costing_period_basis IS NULL OR costing_period_basis IN ('execution','routed_cost'))
    AND late_qty_reconciliation_id IS NULL);

-- Written once, with the approval itself (submitted -> approved); never before, never changed, never on another
-- transition; and no new approval without it (rows approved before 213 keep NULL: they are never updated again).
CREATE FUNCTION wardah_internal.mfg_costing_period_once_213()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.costing_period_start IS NOT NULL OR NEW.costing_period_basis IS NOT NULL OR NEW.late_qty_reconciliation_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COSTING_PERIOD_IMMUTABLE';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.costing_period_start, NEW.costing_period_basis, NEW.late_qty_reconciliation_id)
     IS DISTINCT FROM (OLD.costing_period_start, OLD.costing_period_basis, OLD.late_qty_reconciliation_id) THEN
    IF NOT (OLD.status = 'submitted' AND NEW.status = 'approved' AND OLD.costing_period_start IS NULL
            AND OLD.costing_period_basis IS NULL AND OLD.late_qty_reconciliation_id IS NULL) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COSTING_PERIOD_IMMUTABLE';
    END IF;
  END IF;
  IF OLD.status <> 'approved' AND NEW.status = 'approved' AND NEW.costing_period_start IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COSTING_PERIOD_MISSING';
  END IF;
  RETURN NEW;
END
$fn$;
-- Named to fire before the 206 immutability trigger (BEFORE row triggers fire in name order), so a costing-period
-- change is refused with its own code.
CREATE TRIGGER mfg_production_records_206_costing_once_213
  BEFORE INSERT OR UPDATE ON wardah_internal.mfg_production_records_206
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_costing_period_once_213();
CREATE TRIGGER mfg_production_inputs_206_costing_once_213
  BEFORE INSERT OR UPDATE ON wardah_internal.mfg_production_inputs_206
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_costing_period_once_213();

-- The 206 immutability trigger accepts the three columns only together with its workflow transition; the 213 trigger
-- above (fired before it) restricts them to submitted -> approved, once.
DO $immutable$
DECLARE
  c_sig CONSTANT text := 'wardah_internal.mfg_production_immutable_206()';
  c_old CONSTANT text := E'''withdrawn_at'',''withdraw_reason''];';
  c_new CONSTANT text := E'''withdrawn_at'',''withdraw_reason'',\n                                      -- 213: written once with the approval (..._costing_once_213)\n                                      ''costing_period_start'',''costing_period_basis'',''late_qty_reconciliation_id''];';
  v_src text;
  v_def text;
  v_new text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_old, ''))) / length(c_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M213_EDIT_ANCHOR_UNEXPECTED: %', c_sig;
  END IF;
  v_new := replace(v_src, c_old, c_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M213_BODY_NOT_WRITTEN: %', c_sig;
  END IF;
END
$immutable$;

-- ---------------------------------------------------------------------------
-- 4. Unsettled effects of entries approved on a done order (design §4.11, Q2, M6).
-- ---------------------------------------------------------------------------
CREATE TABLE wardah_internal.mfg_closed_order_late_effects_213 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  entry_kind text NOT NULL CHECK (entry_kind IN ('production_record','production_input','stage_move')),
  entry_id uuid NOT NULL,
  mo_status_at_approval text NOT NULL,
  execution_period_start date NOT NULL,
  costing_period_start date NOT NULL,
  units numeric,
  hours numeric,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','settled')),
  settled_at timestamptz,
  settlement_ref text,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid,
  UNIQUE (entry_kind, entry_id),
  CHECK ((status = 'settled') = (settled_at IS NOT NULL AND wardah_internal.mfg_text_norm_213(settlement_ref) IS NOT NULL))
);
CREATE INDEX mfg_closed_order_late_effects_213_open ON wardah_internal.mfg_closed_order_late_effects_213 (org_id, status);

-- Append-only. One transition, open -> settled, reserved to the 215 completion path: its owning role together with a
-- transaction GUC naming the row (the 169/202 pattern). 213 creates neither, so every row stays open.
CREATE FUNCTION wardah_internal.mfg_closed_effect_guard_213()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE';
  END IF;
  IF OLD.status = 'open' AND NEW.status = 'settled'
     AND current_user = 'wardah_mfg_completion_215'
     AND COALESCE(current_setting('wardah.mfg_closed_effect_settle_215', true), '') = OLD.id::text
     AND (to_jsonb(NEW) - ARRAY['status','settled_at','settlement_ref']) = (to_jsonb(OLD) - ARRAY['status','settled_at','settlement_ref']) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CLOSED_ORDER_EFFECT_IMMUTABLE';
END
$fn$;
CREATE TRIGGER mfg_closed_order_late_effects_213_guard
  BEFORE UPDATE OR DELETE ON wardah_internal.mfg_closed_order_late_effects_213
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_closed_effect_guard_213();
CREATE TRIGGER mfg_closed_order_late_effects_213_no_truncate
  BEFORE TRUNCATE ON wardah_internal.mfg_closed_order_late_effects_213
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.mfg_closed_effect_guard_213();

-- ---------------------------------------------------------------------------
-- 5. 209 moves: operational reference (design §4.5, M5, P2).
-- ---------------------------------------------------------------------------
ALTER TABLE wardah_internal.mfg_stage_moves_209
  ADD COLUMN source_ref text,
  ADD COLUMN similar_confirmation text,
  ADD COLUMN similar_to_move_ids uuid[],
  ADD CONSTRAINT mfg_stage_moves_209_similar_213 CHECK (
    (similar_to_move_ids IS NULL) = (similar_confirmation IS NULL)
    AND (similar_confirmation IS NULL OR similar_confirmation IS NOT DISTINCT FROM wardah_internal.mfg_text_norm_213(similar_confirmation)));
-- One reference per organization among moves that are not rejected, on both paths; a rejected move frees its reference.
-- The key is wardah_internal.mfg_move_ref_key_213, the same function the entry point and the approval re-check call (P2).
CREATE UNIQUE INDEX mfg_stage_moves_209_source_ref_213
  ON wardah_internal.mfg_stage_moves_209 (org_id, wardah_internal.mfg_move_ref_key_213(source_ref))
  WHERE source_ref IS NOT NULL AND status <> 'rejected';

CREATE FUNCTION wardah_internal.mfg_move_source_ref_213()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
BEGIN
  -- P2: the stored reference and confirmation are the normalized text on every path; white space alone is no reference.
  NEW.source_ref := wardah_internal.mfg_text_norm_213(NEW.source_ref);
  IF NEW.source_ref IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_MOVE_SOURCE_REF_REQUIRED';
  END IF;
  IF NEW.similar_confirmation IS NOT NULL THEN
    NEW.similar_confirmation := wardah_internal.mfg_text_norm_213(NEW.similar_confirmation);
    IF NEW.similar_confirmation IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED',
        HINT = 'A confirmation made of white space only is no confirmation.';
    END IF;
  END IF;
  RETURN NEW;
END
$fn$;
CREATE TRIGGER zz_mfg_stage_moves_209_source_ref_213
  BEFORE INSERT ON wardah_internal.mfg_stage_moves_209
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_move_source_ref_213();

-- The 209 entry point stays in place with its body, closed to every client role (the trigger above refuses its rows).
REVOKE EXECUTE ON FUNCTION public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6. Helpers (internal; no client privileges).
-- ---------------------------------------------------------------------------
-- Frozen by calculation: the key's current calculation for the month is approved or posted.
CREATE FUNCTION wardah_internal.mfg_costing_frozen_213(p_mo uuid, p_stage uuid, p_period date)
RETURNS boolean
LANGUAGE sql
SET search_path TO ''
AS $fn$
  SELECT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
                 WHERE c.mo_id = p_mo AND c.stage_id = p_stage AND c.period_start = p_period
                   AND c.state IN ('approved','posted'));
$fn$;

-- Design §4.2: the freeze state of a key and month.
CREATE FUNCTION wardah_internal.mfg_costing_freeze_213(p_mo uuid, p_stage uuid, p_period date)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_end date := (p_period + interval '1 month' - interval '1 day')::date;
  v_open uuid[];
BEGIN
  v_open := ARRAY(SELECT w.id FROM public.stage_wip_log w
                  WHERE w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false) = false
                    AND w.period_start <= v_end AND w.period_end >= p_period ORDER BY w.id);
  IF cardinality(v_open) > 1 THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'AMBIGUOUS_OPEN_STAGE_WIP_LOG';
  END IF;
  RETURN jsonb_build_object(
    'calc_frozen', wardah_internal.mfg_costing_frozen_213(p_mo, p_stage, p_period),
    'wip_closed', EXISTS (SELECT 1 FROM public.stage_wip_log w
                          WHERE w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false)
                            AND w.period_start <= v_end AND w.period_end >= p_period),
    'wip_log_id', v_open[1]);
END
$fn$;

-- The first month >= p_from of the key that is not frozen by calculation, up to the organization-local current month
-- (206 calendar); none: MFG_LATE_NO_OPEN_COSTING_PERIOD.
CREATE FUNCTION wardah_internal.mfg_costing_period_for_cost_213(p_org uuid, p_mo uuid, p_stage uuid, p_exec_period date)
RETURNS date
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_today date := date_trunc('month', wardah_internal.mfg_issue_local_date_208(p_org, now()))::date;
  v_m date := p_exec_period;
BEGIN
  IF p_exec_period IS NULL OR extract(day FROM p_exec_period) <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_COSTING_PERIOD_INVALID';
  END IF;
  WHILE wardah_internal.mfg_costing_frozen_213(p_mo, p_stage, v_m) LOOP
    v_m := (v_m + interval '1 month')::date;
  END LOOP;
  IF v_m > v_today THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_NO_OPEN_COSTING_PERIOD';
  END IF;
  RETURN v_m;
END
$fn$;

-- The source chain of a reconciliation: every month source <= k < target, its current approved/posted calculation and
-- that calculation's ending-WIP count (M1).
CREATE FUNCTION wardah_internal.mfg_late_recon_chain_213(p_mo uuid, p_stage uuid, p_source date, p_target date)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_k date := p_source;
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_chain jsonb := '[]'::jsonb;
BEGIN
  WHILE v_k < p_target LOOP
    v_c := wardah_internal.mfg_sc_current_calc_209(p_mo, p_stage, v_k);
    IF v_c.id IS NULL OR v_c.state NOT IN ('approved','posted') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_SOURCE_CHANGED: ' || v_k::text;
    END IF;
    v_chain := v_chain || jsonb_build_array(jsonb_build_object('period', v_k, 'calc_id', v_c.id,
                                                               'ewip_units', (v_c.outputs->'units'->>'ewip')::numeric));
    v_k := (v_k + interval '1 month')::date;
  END LOOP;
  RETURN v_chain;
END
$fn$;

-- M1 and M3: for every month of the chain, the units must have been in ending WIP (SOURCE_DEPLETED), and the live
-- reconciliations of the key covering that month, with this one, must not exceed it (CAP_EXCEEDED). Live = approved and
-- (consumed, or its target not frozen). Called under the 206 order lock, so it reads every committed claim.
CREATE FUNCTION wardah_internal.mfg_late_recon_check_cap_213(p_self uuid, p_mo uuid, p_stage uuid, p_chain jsonb, p_units numeric)
RETURNS void
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_e jsonb;
  v_k date;
  v_claimed numeric;
BEGIN
  FOR v_e IN SELECT e FROM jsonb_array_elements(p_chain) WITH ORDINALITY t(e, o) ORDER BY o LOOP
    v_k := (v_e->>'period')::date;
    IF (v_e->>'ewip_units')::numeric < p_units THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_SOURCE_DEPLETED: ' || v_k::text,
        DETAIL = format('ending WIP %s < %s units', v_e->>'ewip_units', p_units);
    END IF;
    SELECT COALESCE(sum(x.units), 0) INTO v_claimed
    FROM wardah_internal.mfg_late_qty_reconciliations_213 x
    WHERE x.mo_id = p_mo AND x.stage_id = p_stage AND x.id IS DISTINCT FROM p_self AND x.status = 'approved'
      AND (x.consumed_at IS NOT NULL OR NOT wardah_internal.mfg_costing_frozen_213(x.mo_id, x.stage_id, x.target_period_start))
      AND x.source_period_start <= v_k AND v_k < x.target_period_start;
    IF v_claimed + p_units > (v_e->>'ewip_units')::numeric THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED: ' || v_k::text,
        DETAIL = format('claimed %s + %s > ending WIP %s', v_claimed, p_units, v_e->>'ewip_units');
    END IF;
  END LOOP;
END
$fn$;

-- M2: the pinned source chain is still the current approved calculations, and the pinned target is still the first
-- month after the source that is not frozen.
CREATE FUNCTION wardah_internal.mfg_late_recon_check_pinned_213(p_org uuid, p_r wardah_internal.mfg_late_qty_reconciliations_213)
RETURNS void
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_e jsonb;
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_first date;
BEGIN
  FOR v_e IN SELECT e FROM jsonb_array_elements(p_r.source_chain) e LOOP
    v_c := wardah_internal.mfg_sc_current_calc_209(p_r.mo_id, p_r.stage_id, (v_e->>'period')::date);
    IF v_c.id IS DISTINCT FROM (v_e->>'calc_id')::uuid OR v_c.state NOT IN ('approved','posted') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_SOURCE_CHANGED: ' || (v_e->>'period');
    END IF;
  END LOOP;
  IF jsonb_array_length(p_r.source_chain) <> ((extract(year FROM p_r.target_period_start) * 12 + extract(month FROM p_r.target_period_start))
                                              - (extract(year FROM p_r.source_period_start) * 12 + extract(month FROM p_r.source_period_start)))::integer
     OR (p_r.source_chain->0->>'period')::date IS DISTINCT FROM p_r.source_period_start THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_SOURCE_CHANGED: chain';
  END IF;
  IF wardah_internal.mfg_costing_frozen_213(p_r.mo_id, p_r.stage_id, p_r.target_period_start) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_TARGET_STALE: ' || p_r.target_period_start::text;
  END IF;
  v_first := wardah_internal.mfg_costing_period_for_cost_213(p_org, p_r.mo_id, p_r.stage_id, p_r.source_period_start);
  IF v_first IS DISTINCT FROM p_r.target_period_start THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_TARGET_STALE: ' || p_r.target_period_start::text;
  END IF;
END
$fn$;

CREATE FUNCTION wardah_internal.mfg_late_require_213(p_org uuid, p_key text)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path TO ''
AS $fn$
BEGIN
  IF auth.uid() IS NULL OR NOT COALESCE(public.has_permission(auth.uid(), p_org, p_key::character varying), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_LATE_PERMISSION_DENIED: ' || p_key;
  END IF;
END
$fn$;

-- Explicit grant only (no Org Admin or Super Admin bypass), as M207 / M209 check their explicit keys.
CREATE FUNCTION wardah_internal.mfg_late_require_explicit_213(p_org uuid, p_key text)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path TO ''
AS $fn$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles ur
    JOIN public.roles r ON r.id = ur.role_id AND r.org_id = ur.org_id AND r.is_active IS TRUE
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
    JOIN public.user_organizations uo ON uo.user_id = ur.user_id AND uo.org_id = ur.org_id AND uo.is_active IS TRUE
    WHERE ur.user_id = auth.uid() AND ur.org_id = p_org AND p.permission_key = p_key
      AND (ur.expires_at IS NULL OR ur.expires_at > clock_timestamp())
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_LATE_EXPLICIT_GRANT_REQUIRED: ' || p_key;
  END IF;
END
$fn$;

-- Design §4.6: the stage WIP log of the costing period for an automatic issue. The current local month keeps the 211
-- behaviour exactly (mfg_issue_lock_wip_207, automatic open for a continuing stage); an earlier month uses its open log,
-- never opens one (Q5). The new log and the originals' logs are locked together in id order by the 207 function.
CREATE FUNCTION wardah_internal.mfg_issue_lock_wip_period_213(p_org uuid, p_mo uuid, p_stage uuid, p_period date,
                                                             p_originals uuid[] DEFAULT '{}'::uuid[])
RETURNS uuid
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_current date := date_trunc('month', wardah_internal.mfg_issue_local_date_208(p_org, now()))::date;
  v_end date;
  v_open uuid[];
BEGIN
  IF p_period IS NULL OR extract(day FROM p_period) <> 1 OR p_period > v_current THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COSTING_PERIOD_MISSING';
  END IF;
  IF p_period = v_current THEN
    RETURN wardah_internal.mfg_issue_lock_wip_207(p_org, p_mo, p_stage, p_originals, true);
  END IF;
  v_end := (p_period + interval '1 month' - interval '1 day')::date;
  v_open := ARRAY(SELECT w.id FROM public.stage_wip_log w
                  WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false) = false
                    AND w.period_start <= v_end AND w.period_end >= p_period ORDER BY w.id);
  IF cardinality(v_open) > 1 THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'AMBIGUOUS_OPEN_STAGE_WIP_LOG';
  END IF;
  IF cardinality(v_open) = 0 THEN
    IF EXISTS (SELECT 1 FROM public.stage_wip_log w
               WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND COALESCE(w.is_closed, false)
                 AND w.period_start <= v_end AND w.period_end >= p_period) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_QTY_WIP_ROW_CLOSED: ' || p_period::text,
        HINT = 'The stage WIP log of the record''s costing period is closed; its material is frozen and nothing was moved.';
    END IF;
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_QTY_WIP_ROW_MISSING: ' || p_period::text,
      HINT = 'No stage WIP log exists for the record''s costing period; an earlier month is never opened automatically.';
  END IF;
  -- Lock the period's log with the originals in id order; the 207 function re-checks each under its lock.
  PERFORM wardah_internal.mfg_issue_lock_wip_207(p_org, p_mo, p_stage, p_originals || v_open, false);
  RETURN v_open[1];
END
$fn$;

-- Design §4.3-§4.5, §4.11: the costing period of an entry being approved, under the 206 order lock (and the order row
-- for records), before the approval's own UPDATE. Consumes the record's reconciliation and writes the closed-order effect
-- in the same transaction; any refusal undoes the whole approval.
CREATE FUNCTION wardah_internal.mfg_costing_place_213(p_org uuid, p_kind text, p_entry uuid)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_r wardah_internal.mfg_production_records_206;
  v_i wardah_internal.mfg_production_inputs_206;
  v_o wardah_internal.mfg_production_records_206;
  v_x wardah_internal.mfg_late_qty_reconciliations_213;
  v_live wardah_internal.mfg_late_qty_reconciliations_213;
  v_any wardah_internal.mfg_late_qty_reconciliations_213;
  v_orig uuid;
  v_mo uuid;
  v_stage uuid;
  v_exec date;
  v_cp date;
  v_basis text;
  v_recon uuid;
  v_mo_status text;
  v_after_close boolean;
  v_units numeric;
  v_hours numeric;
BEGIN
  IF p_kind = 'record' THEN
    SELECT * INTO v_r FROM wardah_internal.mfg_production_records_206 WHERE id = p_entry AND org_id = p_org;
    v_mo := v_r.mo_id; v_stage := v_r.stage_id; v_exec := v_r.execution_period_start; v_after_close := v_r.after_close;
    -- P1 (review 3): a row written before 213 may hold NaN or Infinity; it is never placed.
    IF NOT wardah_internal.mfg_qty_finite_213(v_r.good_quantity) OR NOT wardah_internal.mfg_qty_finite_213(v_r.spoiled_quantity) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_QUANTITY_NOT_FINITE: record',
        DETAIL = format('good %s, spoiled %s', v_r.good_quantity, v_r.spoiled_quantity);
    END IF;
    v_units := v_r.good_quantity + v_r.spoiled_quantity;
    SELECT c.original_record_id INTO v_orig FROM wardah_internal.mfg_record_corrections_207 c WHERE c.correction_record_id = p_entry;
    IF v_orig IS NOT NULL THEN
      -- 207 X2 correction: the chain stays in the original's costing period, which must not be frozen (Q6).
      SELECT * INTO v_o FROM wardah_internal.mfg_production_records_206 WHERE id = v_orig;
      v_cp := COALESCE(v_o.costing_period_start, v_o.execution_period_start);
      IF wardah_internal.mfg_costing_frozen_213(v_mo, v_stage, v_cp) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_CORRECTION_PERIOD_FROZEN: ' || v_cp::text;
      END IF;
      v_basis := COALESCE(v_o.costing_period_basis, 'execution');
      v_recon := v_o.late_qty_reconciliation_id;
      IF v_recon IS NOT NULL AND v_units > (SELECT x.units FROM wardah_internal.mfg_late_qty_reconciliations_213 x WHERE x.id = v_recon) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_CAP_EXCEEDED: correction',
          HINT = 'A correction of a reconciled record cannot exceed the reconciled units; nothing was approved.';
      END IF;
    ELSIF NOT wardah_internal.mfg_costing_frozen_213(v_mo, v_stage, v_exec) THEN
      v_cp := v_exec;
      v_basis := 'execution';
    ELSE
      -- E1-b: a frozen execution period needs an approved, unconsumed reconciliation of this record; its pinned target
      -- and chain are re-verified and the cap re-checked here, under the order lock (M2, M3).
      FOR v_x IN SELECT * FROM wardah_internal.mfg_late_qty_reconciliations_213
                 WHERE record_id = p_entry AND status = 'approved' AND consumed_at IS NULL ORDER BY id FOR UPDATE LOOP
        v_any := v_x;
        IF NOT wardah_internal.mfg_costing_frozen_213(v_x.mo_id, v_x.stage_id, v_x.target_period_start) THEN
          v_live := v_x;
        END IF;
      END LOOP;
      IF v_any.id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_QTY_RECONCILIATION_REQUIRED: ' || v_exec::text,
          HINT = 'The execution period is frozen by an approved calculation; an approved late-quantity reconciliation is required.';
      END IF;
      -- A live one if any; otherwise the dead one, so the refusal names why (TARGET_STALE).
      IF v_live.id IS NOT NULL THEN
        v_x := v_live;
      ELSE
        v_x := v_any;
      END IF;
      PERFORM wardah_internal.mfg_late_recon_check_pinned_213(p_org, v_x);
      PERFORM wardah_internal.mfg_late_recon_check_cap_213(v_x.id, v_x.mo_id, v_x.stage_id, v_x.source_chain, v_x.units);
      IF (v_x.good_units, v_x.spoiled_units) IS DISTINCT FROM (v_r.good_quantity, v_r.spoiled_quantity) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: units';
      END IF;
      UPDATE wardah_internal.mfg_late_qty_reconciliations_213 SET consumed_at = now() WHERE id = v_x.id;
      v_cp := v_x.target_period_start;
      v_basis := 'reconciled_qty';
      v_recon := v_x.id;
    END IF;
  ELSIF p_kind = 'input' THEN
    SELECT * INTO v_i FROM wardah_internal.mfg_production_inputs_206 WHERE id = p_entry AND org_id = p_org;
    v_mo := v_i.mo_id; v_stage := v_i.stage_id; v_exec := v_i.execution_period_start; v_after_close := v_i.after_close;
    IF NOT wardah_internal.mfg_qty_finite_213(v_i.quantity) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_QUANTITY_NOT_FINITE: input', DETAIL = format('quantity = %s', v_i.quantity);
    END IF;
    -- E1-a: hours go to the first month not frozen by calculation. A count input (not read by 209) follows the same
    -- routing, so it is never stuck behind a frozen month (runbook §3).
    v_cp := wardah_internal.mfg_costing_period_for_cost_213(p_org, v_mo, v_stage, v_exec);
    v_basis := CASE WHEN v_cp = v_exec THEN 'execution' ELSE 'routed_cost' END;
    IF v_i.input_kind = 'count' THEN v_units := v_i.quantity; ELSE v_hours := v_i.quantity; END IF;
  ELSE
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_KIND_INVALID';
  END IF;
  -- Q2, M6: an entry approved on a done order is listed until 215 settles its effect on finished-goods cost.
  SELECT status::text INTO v_mo_status FROM public.manufacturing_orders WHERE id = v_mo;
  IF v_mo_status = 'done' OR v_after_close THEN
    INSERT INTO wardah_internal.mfg_closed_order_late_effects_213 (org_id, mo_id, stage_id, entry_kind, entry_id,
      mo_status_at_approval, execution_period_start, costing_period_start, units, hours, created_by)
    VALUES (p_org, v_mo, v_stage, 'production_' || p_kind, p_entry, v_mo_status, v_exec, v_cp, v_units, v_hours, auth.uid());
  END IF;
  RETURN jsonb_build_object('costing_period_start', v_cp, 'costing_period_basis', v_basis,
                            'late_qty_reconciliation_id', v_recon, 'execution_period_start', v_exec);
END
$fn$;

-- P1 (design §4.4.4): a rejected or withdrawn record releases its approved unconsumed reconciliations (kept, unusable)
-- and its recorded ones become rejected; one audit row each. Runs inside the 206 transition, under its order lock.
CREATE FUNCTION wardah_internal.mfg_late_release_213(p_org uuid, p_record uuid, p_to text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
DECLARE
  v_x wardah_internal.mfg_late_qty_reconciliations_213;
  v_reason text := 'record_' || p_to;
  v_out jsonb := '[]'::jsonb;
  v_new text;
BEGIN
  IF p_to NOT IN ('rejected','withdrawn') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: release';
  END IF;
  FOR v_x IN SELECT * FROM wardah_internal.mfg_late_qty_reconciliations_213
             WHERE record_id = p_record AND org_id = p_org
               AND (status = 'recorded' OR (status = 'approved' AND consumed_at IS NULL))
             ORDER BY id FOR UPDATE LOOP
    IF v_x.status = 'approved' THEN
      PERFORM set_config('wardah.mfg_late_release_213', p_record::text, true);
      UPDATE wardah_internal.mfg_late_qty_reconciliations_213
         SET status = 'released', released_at = now(), released_by = auth.uid(), released_reason = v_reason
       WHERE id = v_x.id;
      PERFORM set_config('wardah.mfg_late_release_213', '', true);
      v_new := 'released';
    ELSE
      UPDATE wardah_internal.mfg_late_qty_reconciliations_213
         SET status = 'rejected', decided_by = auth.uid(), decided_at = now(), decision_reason = v_reason
       WHERE id = v_x.id;
      v_new := 'rejected';
    END IF;
    INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
    VALUES (p_org, auth.uid(), 'manufacturing.late_quantity.' || v_new, 'mfg_late_qty_reconciliation', v_x.id::text,
            jsonb_build_object('status', v_x.status), jsonb_build_object('status', v_new, 'reason', v_reason, 'units', v_x.units),
            jsonb_build_object('source', 'rpc_transition_production_entry_206', 'migration', 213, 'record_id', p_record));
    v_out := v_out || jsonb_build_object('id', v_x.id, 'from', v_x.status, 'to', v_new);
  END LOOP;
  RETURN v_out;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 7. Reconciliation RPCs (design §4.4).
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.rpc_record_late_qty_reconciliation_213(p_org_id uuid, p_record_id uuid, p_reason text, p_idempotency_key uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $fn$
DECLARE
  v_r wardah_internal.mfg_production_records_206;
  v_prev wardah_internal.mfg_late_qty_reconciliations_213;
  v_row wardah_internal.mfg_late_qty_reconciliations_213;
  v_target date;
  v_chain jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_late_require_213(p_org_id, 'manufacturing.late_quantity.record');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  SELECT * INTO v_r FROM wardah_internal.mfg_production_records_206 WHERE id = p_record_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_ENTRY_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id);
  PERFORM wardah_internal.mfg_production_lock_mo_206(v_r.mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.record_id IS DISTINCT FROM p_record_id OR v_prev.reason IS DISTINCT FROM wardah_internal.mfg_text_norm_213(p_reason) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF wardah_internal.mfg_text_norm_213(p_reason) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_RECONCILIATION_REASON_REQUIRED';
  END IF;
  SELECT * INTO v_r FROM wardah_internal.mfg_production_records_206 WHERE id = p_record_id;
  IF v_r.status <> 'submitted'
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_record_corrections_207 c WHERE c.correction_record_id = p_record_id)
     OR NOT wardah_internal.mfg_costing_frozen_213(v_r.mo_id, v_r.stage_id, v_r.execution_period_start) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: record',
      HINT = 'Only a submitted record (not a correction) whose execution period is frozen by an approved calculation.';
  END IF;
  -- P1 (review 3): a record whose quantities are not finite (possible only for a row written before 213) is refused.
  IF NOT wardah_internal.mfg_qty_finite_213(v_r.good_quantity) OR NOT wardah_internal.mfg_qty_finite_213(v_r.spoiled_quantity) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_QUANTITY_NOT_FINITE: record',
      DETAIL = format('good %s, spoiled %s', v_r.good_quantity, v_r.spoiled_quantity);
  END IF;
  v_target := wardah_internal.mfg_costing_period_for_cost_213(p_org_id, v_r.mo_id, v_r.stage_id, v_r.execution_period_start);
  v_chain := wardah_internal.mfg_late_recon_chain_213(v_r.mo_id, v_r.stage_id, v_r.execution_period_start, v_target);
  -- Early refusal; decisive again at approval and at the record's approval (M3).
  PERFORM wardah_internal.mfg_late_recon_check_cap_213(NULL, v_r.mo_id, v_r.stage_id, v_chain, v_r.good_quantity + v_r.spoiled_quantity);
  INSERT INTO wardah_internal.mfg_late_qty_reconciliations_213 (org_id, mo_id, stage_id, record_id, source_period_start,
    target_period_start, source_chain, good_units, spoiled_units, reason, recorded_by, idempotency_key)
  VALUES (p_org_id, v_r.mo_id, v_r.stage_id, p_record_id, v_r.execution_period_start, v_target, v_chain,
          v_r.good_quantity, v_r.spoiled_quantity, wardah_internal.mfg_text_norm_213(p_reason), auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.late_quantity.record', 'mfg_late_qty_reconciliation', v_row.id::text,
          to_jsonb(v_row) - 'idempotency_key',
          jsonb_build_object('source', 'rpc_record_late_qty_reconciliation_213', 'migration', 213));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

CREATE FUNCTION public.rpc_decide_late_qty_reconciliation_213(p_org_id uuid, p_reconciliation_id uuid, p_action text, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $fn$
DECLARE
  v_x wardah_internal.mfg_late_qty_reconciliations_213;
  v_rec wardah_internal.mfg_production_records_206;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_late_require_explicit_213(p_org_id, 'manufacturing.late_quantity.approve');
  IF p_action IS NULL OR p_action NOT IN ('approve','reject') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_ACTION_INVALID';
  END IF;
  SELECT * INTO v_x FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE id = p_reconciliation_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_RECONCILIATION_NOT_FOUND';
  END IF;
  -- §4.9: the 206 order lock first (record approval, reject/withdraw and 209 calculation approval take it), then the row.
  PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id);
  PERFORM wardah_internal.mfg_production_lock_mo_206(v_x.mo_id);
  SELECT * INTO v_x FROM wardah_internal.mfg_late_qty_reconciliations_213 WHERE id = p_reconciliation_id FOR UPDATE;
  IF v_x.status <> 'recorded' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: ' || v_x.status;
  END IF;
  IF v_x.recorded_by = auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: self-approval';
  END IF;
  IF p_action = 'reject' THEN
    IF wardah_internal.mfg_text_norm_213(p_reason) IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_LATE_RECONCILIATION_REASON_REQUIRED';
    END IF;
  ELSE
    SELECT * INTO v_rec FROM wardah_internal.mfg_production_records_206 WHERE id = v_x.record_id;
    IF v_rec.status <> 'submitted' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: record ' || v_rec.status;
    END IF;
    IF (v_rec.good_quantity, v_rec.spoiled_quantity) IS DISTINCT FROM (v_x.good_units, v_x.spoiled_units) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: units';
    END IF;
    -- One live reconciliation per record.
    IF EXISTS (SELECT 1 FROM wardah_internal.mfg_late_qty_reconciliations_213 o
               WHERE o.record_id = v_x.record_id AND o.id <> v_x.id AND o.status = 'approved' AND o.consumed_at IS NULL
                 AND NOT wardah_internal.mfg_costing_frozen_213(o.mo_id, o.stage_id, o.target_period_start)) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_RECONCILIATION_INVALID: live reconciliation exists';
    END IF;
    PERFORM wardah_internal.mfg_late_recon_check_pinned_213(p_org_id, v_x);
    PERFORM wardah_internal.mfg_late_recon_check_cap_213(v_x.id, v_x.mo_id, v_x.stage_id, v_x.source_chain, v_x.units);
  END IF;
  UPDATE wardah_internal.mfg_late_qty_reconciliations_213
     SET status = CASE p_action WHEN 'approve' THEN 'approved' ELSE 'rejected' END,
         decided_by = auth.uid(), decided_at = now(), decision_reason = wardah_internal.mfg_text_norm_213(p_reason)
   WHERE id = p_reconciliation_id RETURNING * INTO v_x;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.late_quantity.' || p_action, 'mfg_late_qty_reconciliation', v_x.id::text,
          jsonb_build_object('status', 'recorded'), jsonb_build_object('status', v_x.status),
          jsonb_build_object('source', 'rpc_decide_late_qty_reconciliation_213', 'migration', 213, 'reason', p_reason));
  RETURN to_jsonb(v_x) - 'idempotency_key';
END
$fn$;

-- ---------------------------------------------------------------------------
-- 8. One entry point for 209 moves, ordinary and late (design §4.5, Q4, M5, P2).
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.rpc_record_stage_move_213(p_org_id uuid, p_mo_id uuid, p_kind text, p_from_stage_id uuid, p_to_stage_id uuid,
  p_period_start date, p_units numeric, p_moved_on date, p_source_ref text, p_similar_confirmation text, p_note text,
  p_idempotency_key uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_stage_moves_209;
  v_row wardah_internal.mfg_stage_moves_209;
  v_first integer;
  v_to_seq integer;
  v_from_seq integer;
  v_end date;
  v_occurred date;
  v_k date;
  -- P2 (review 3): one normalization (white space and invisible edge characters); white space alone is NULL.
  v_ref text := wardah_internal.mfg_text_norm_213(p_source_ref);
  v_conf text := wardah_internal.mfg_text_norm_213(p_similar_confirmation);
  v_similar uuid[];
  v_detail text;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_moves.record');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_stage_moves_209 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_prev.mo_id, v_prev.kind, v_prev.from_stage_id, v_prev.to_stage_id, v_prev.period_start, v_prev.units, v_prev.moved_on,
        v_prev.source_ref)
       IS DISTINCT FROM (p_mo_id, p_kind, p_from_stage_id, p_to_stage_id, p_period_start, p_units, p_moved_on, v_ref) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('start','transfer') OR (p_kind = 'start') <> (p_from_stage_id IS NULL)
     OR p_to_stage_id IS NULL OR p_units IS NULL OR p_units <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_INVALID';
  END IF;
  -- P1 (review 3): NaN and Infinity pass `> 0`.
  IF NOT wardah_internal.mfg_qty_finite_213(p_units) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_QUANTITY_NOT_FINITE: units', DETAIL = format('units = %s', p_units);
  END IF;
  -- The stages of the order are those of its approved snapshots' operations (as 209).
  SELECT min(s.order_sequence) INTO v_first
  FROM wardah_internal.mo_bom_snapshot_operations_206 o
  JOIN wardah_internal.mo_bom_snapshots_206 sn ON sn.id = o.snapshot_id AND sn.mo_id = p_mo_id AND sn.status = 'approved'
  JOIN public.manufacturing_stages s ON s.id = o.stage_id;
  SELECT s.order_sequence INTO v_to_seq FROM public.manufacturing_stages s
  WHERE s.id = p_to_stage_id AND s.org_id = p_org_id
    AND EXISTS (SELECT 1 FROM wardah_internal.mo_bom_snapshot_operations_206 o
                JOIN wardah_internal.mo_bom_snapshots_206 sn ON sn.id = o.snapshot_id AND sn.mo_id = p_mo_id AND sn.status = 'approved'
                WHERE o.stage_id = s.id);
  IF v_to_seq IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_STAGE_NOT_IN_ORDER';
  END IF;
  IF p_kind = 'start' AND v_to_seq <> v_first THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_START_NOT_FIRST_STAGE';
  END IF;
  IF p_kind = 'transfer' THEN
    SELECT s.order_sequence INTO v_from_seq FROM public.manufacturing_stages s
    WHERE s.id = p_from_stage_id AND s.org_id = p_org_id
      AND EXISTS (SELECT 1 FROM wardah_internal.mo_bom_snapshot_operations_206 o
                  JOIN wardah_internal.mo_bom_snapshots_206 sn ON sn.id = o.snapshot_id AND sn.mo_id = p_mo_id AND sn.status = 'approved'
                  WHERE o.stage_id = s.id);
    IF v_from_seq IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_STAGE_NOT_IN_ORDER';
    END IF;
    IF v_from_seq >= v_to_seq THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_TRANSFER_DIRECTION_INVALID';
    END IF;
  END IF;
  PERFORM wardah_internal.mfg_sc_period_209(p_org_id, p_mo_id, p_to_stage_id, p_period_start, false);
  -- Q4: never into a frozen period.
  IF wardah_internal.mfg_costing_frozen_213(p_mo_id, p_to_stage_id, p_period_start) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_QTY_PERIOD_FROZEN: ' || p_period_start::text;
  END IF;
  v_end := (p_period_start + interval '1 month' - interval '1 day')::date;
  IF p_moved_on IS NULL OR p_moved_on > v_end THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD';
  END IF;
  IF p_moved_on < p_period_start THEN
    -- M5: a late move keeps its real date; every month from its month to the one before the costing period is frozen
    -- for the destination (and the source of a transfer), and the costing period is the destination's first open month.
    v_occurred := date_trunc('month', p_moved_on)::date;
    v_k := v_occurred;
    WHILE v_k < p_period_start LOOP
      IF NOT wardah_internal.mfg_costing_frozen_213(p_mo_id, p_to_stage_id, v_k)
         OR (p_kind = 'transfer' AND NOT wardah_internal.mfg_costing_frozen_213(p_mo_id, p_from_stage_id, v_k)) THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD';
      END IF;
      v_k := (v_k + interval '1 month')::date;
    END LOOP;
    IF wardah_internal.mfg_costing_period_for_cost_213(p_org_id, p_mo_id, p_to_stage_id, v_occurred) <> p_period_start THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD';
    END IF;
  END IF;
  -- P2: a reference is mandatory on both paths and unique per organization among moves that are not rejected.
  IF v_ref IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_MOVE_SOURCE_REF_REQUIRED';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_moves_209 m
             WHERE m.org_id = p_org_id AND m.source_ref IS NOT NULL AND m.status <> 'rejected'
               AND wardah_internal.mfg_move_ref_key_213(m.source_ref) = wardah_internal.mfg_move_ref_key_213(v_ref)) THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'MFG_MOVE_SOURCE_REF_DUPLICATE: ' || v_ref;
  END IF;
  -- A look-alike (same order, kind, stages, real date and units; not rejected) is a warning: a documented confirmation.
  v_similar := ARRAY(SELECT m.id FROM wardah_internal.mfg_stage_moves_209 m
                     WHERE m.mo_id = p_mo_id AND m.kind = p_kind AND m.from_stage_id IS NOT DISTINCT FROM p_from_stage_id
                       AND m.to_stage_id = p_to_stage_id AND m.moved_on = p_moved_on AND m.units = p_units
                       AND m.status <> 'rejected' ORDER BY m.recorded_at, m.id);
  IF cardinality(v_similar) > 0 AND v_conf IS NULL THEN
    SELECT string_agg(m.id::text || '=' || COALESCE(m.source_ref, '(none)'), ', ' ORDER BY m.recorded_at, m.id) INTO v_detail
    FROM wardah_internal.mfg_stage_moves_209 m WHERE m.id = ANY (v_similar);
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED', DETAIL = v_detail,
      HINT = 'A move with the same order, stages, date and units exists; record it again with a documented confirmation.';
  END IF;
  BEGIN
    INSERT INTO wardah_internal.mfg_stage_moves_209 (org_id, mo_id, kind, from_stage_id, to_stage_id, period_start, units, moved_on,
      note, recorded_by, idempotency_key, source_ref, similar_confirmation, similar_to_move_ids)
    VALUES (p_org_id, p_mo_id, p_kind, p_from_stage_id, p_to_stage_id, p_period_start, p_units, p_moved_on,
            wardah_internal.mfg_text_norm_213(p_note), auth.uid(), p_idempotency_key, v_ref,
            CASE WHEN cardinality(v_similar) > 0 THEN v_conf END, CASE WHEN cardinality(v_similar) > 0 THEN v_similar END)
    RETURNING * INTO v_row;
  EXCEPTION WHEN unique_violation THEN
    -- The organization-wide index: a move of another order with the same reference committed first.
    IF SQLERRM LIKE '%mfg_stage_moves_209_source_ref_213%' THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'MFG_MOVE_SOURCE_REF_DUPLICATE: ' || v_ref;
    END IF;
    RAISE;
  END;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_move.record', 'mfg_stage_move', v_row.id::text,
          to_jsonb(v_row) - 'idempotency_key',
          jsonb_build_object('source', 'rpc_record_stage_move_213', 'migration', 213, 'late', p_moved_on < p_period_start));
  IF cardinality(v_similar) > 0 THEN
    INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
    VALUES (p_org_id, auth.uid(), 'manufacturing.stage_move.similar_confirmed', 'mfg_stage_move', v_row.id::text,
            jsonb_build_object('similar_to_move_ids', to_jsonb(v_similar), 'confirmation', v_conf, 'source_ref', v_ref),
            jsonb_build_object('source', 'rpc_record_stage_move_213', 'migration', 213));
  END IF;
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 9. Closed-order effects: read RPC (design §4.11).
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.rpc_list_closed_order_late_effects_213(p_org_id uuid, p_status text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_costs.read');
  IF p_status IS NOT NULL AND p_status NOT IN ('open','settled') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_CLOSED_ORDER_EFFECT_STATUS_INVALID';
  END IF;
  RETURN COALESCE((SELECT jsonb_agg(to_jsonb(e) ORDER BY e.created_at, e.id)
                   FROM wardah_internal.mfg_closed_order_late_effects_213 e
                   WHERE e.org_id = p_org_id AND (p_status IS NULL OR e.status = p_status)), '[]'::jsonb);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 10. Replaced bodies: textual edits of each function's own definition (pg_get_functiondef keeps owner, ACL, SECURITY
--     DEFINER and search_path). Each edit is [old, new, expected occurrences]; any other count stops 213.
-- ---------------------------------------------------------------------------
DO $edits$
DECLARE
  v_sig text;
  v_src text;
  v_def text;
  v_new text;
  v_edit record;
  v_edits jsonb;
BEGIN
  FOR v_sig, v_edits IN
    SELECT * FROM (VALUES
      -- Design §4.1, §4.4.4: placement before the approval's UPDATE, written in that UPDATE; release on reject/withdraw.
      ('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', jsonb_build_array(
        jsonb_build_array(E'  v_backflush jsonb;\nBEGIN',
                          E'  v_backflush jsonb;\n  v_place jsonb;\n  v_released jsonb;\nBEGIN', 1),
        jsonb_build_array(E'    USING p_entry_id, v_to, p_reason;\n  ELSE',
                          E'    USING p_entry_id, v_to, p_reason;\n'
                          || E'    -- 213 (P1): a withdrawn record releases its unconsumed approved reconciliations.\n'
                          || E'    IF p_action = ''withdraw'' AND p_kind = ''record'' THEN\n'
                          || E'      v_released := wardah_internal.mfg_late_release_213(p_org_id, p_entry_id, ''withdrawn'');\n'
                          || E'    END IF;\n  ELSE', 1),
        jsonb_build_array(E'    v_to := CASE p_action WHEN ''approve'' THEN ''approved'' ELSE ''rejected'' END;',
                          E'    -- 213: the costing period, decided under the order lock and written with the approval itself.\n'
                          || E'    IF p_action = ''approve'' THEN\n'
                          || E'      v_place := wardah_internal.mfg_costing_place_213(p_org_id, p_kind, p_entry_id);\n'
                          || E'    END IF;\n'
                          || E'    v_to := CASE p_action WHEN ''approve'' THEN ''approved'' ELSE ''rejected'' END;', 1),
        jsonb_build_array(E'decision_reason = $4, late_approval = $5 WHERE id = $1'', v_table)\n'
                          || E'    USING p_entry_id, v_to, auth.uid(), NULLIF(btrim(COALESCE(p_reason, '''')), ''''), v_late_ok;',
                          E'decision_reason = $4, late_approval = $5, costing_period_start = $6, costing_period_basis = $7, late_qty_reconciliation_id = $8 WHERE id = $1'', v_table)\n'
                          || E'    USING p_entry_id, v_to, auth.uid(), NULLIF(btrim(COALESCE(p_reason, '''')), ''''), v_late_ok,\n'
                          || E'          (v_place->>''costing_period_start'')::date, v_place->>''costing_period_basis'',\n'
                          || E'          (v_place->>''late_qty_reconciliation_id'')::uuid;\n'
                          || E'    -- 213 (P1): a rejected record releases its unconsumed approved reconciliations.\n'
                          || E'    IF p_action = ''reject'' AND p_kind = ''record'' THEN\n'
                          || E'      v_released := wardah_internal.mfg_late_release_213(p_org_id, p_entry_id, ''rejected'');\n'
                          || E'    END IF;', 1),
        jsonb_build_array(E'''backflush'', v_backflush));',
                          E'''backflush'', v_backflush, ''costing'', v_place, ''released_reconciliations'', v_released));', 1))),
      -- Design §4.6: the WIP log of the record's costing period.
      ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', jsonb_build_array(
        jsonb_build_array('v_wip := wardah_internal.mfg_issue_lock_wip_207(p_org, v_r.mo_id, v_r.stage_id, v_orig_wips);',
                          'v_wip := wardah_internal.mfg_issue_lock_wip_period_213(p_org, v_r.mo_id, v_r.stage_id, v_r.costing_period_start, v_orig_wips);', 1))),
      -- Design §4.7 (2): expected material by costing period.
      ('wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)', jsonb_build_array(
        jsonb_build_array('c.stage_id, c.quantity, r.execution_period_start',
                          'c.stage_id, c.quantity, COALESCE(r.costing_period_start, r.execution_period_start) AS execution_period_start', 1))),
      -- Design §4.7 (1): reads by costing period; the late block becomes invariant checks.
      ('wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)', jsonb_build_array(
        jsonb_build_array(
          E'  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r\n'
          || E'             WHERE r.mo_id = p_mo AND r.stage_id = p_stage AND r.execution_period_start = p_period AND r.status = ''approved''\n'
          || E'               AND (r.after_close OR r.decided_at > v_first_approval\n'
          || E'                    OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m\n'
          || E'                               JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id\n'
          || E'                               WHERE m.record_id = r.id AND m.kind = ''backflush'' AND w.period_start <> p_period)))\n'
          || E'     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_production_inputs_206 i\n'
          || E'                WHERE i.mo_id = p_mo AND i.stage_id = p_stage AND i.execution_period_start = p_period AND i.status = ''approved''\n'
          || E'                  AND (i.after_close OR i.decided_at > v_first_approval)) THEN\n'
          || E'    RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''STAGE_COST_LATE_PERIOD_UNDECIDED'',\n'
          || E'      HINT = ''An approved entry of this period is late (closed order, issue charged to another period, or approved after this period''''s calculation was approved); its period is a group E decision.'';\n'
          || E'  END IF;',
          E'  -- 213 (design §4.7, Q1): a row approved before 213 (no costing period) that is late by the 209 definition stays\n'
          || E'  -- refused until it is handled explicitly; it is never placed automatically.\n'
          || E'  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r\n'
          || E'             WHERE r.mo_id = p_mo AND r.stage_id = p_stage AND r.costing_period_start IS NULL\n'
          || E'               AND r.execution_period_start = p_period AND r.status = ''approved''\n'
          || E'               AND (r.after_close OR r.decided_at > v_first_approval\n'
          || E'                    OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m\n'
          || E'                               JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id\n'
          || E'                               WHERE m.record_id = r.id AND m.kind = ''backflush'' AND w.period_start <> p_period)))\n'
          || E'     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_production_inputs_206 i\n'
          || E'                WHERE i.mo_id = p_mo AND i.stage_id = p_stage AND i.costing_period_start IS NULL\n'
          || E'                  AND i.execution_period_start = p_period AND i.status = ''approved''\n'
          || E'                  AND (i.after_close OR i.decided_at > v_first_approval)) THEN\n'
          || E'    RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''STAGE_COST_LATE_LEGACY_ENTRY'',\n'
          || E'      HINT = ''An entry approved before 213 is late (closed order, issue charged to another period, or approved after this period''''s calculation was approved); it is not placed automatically.'';\n'
          || E'  END IF;\n'
          || E'  -- 213 invariant (defensive): an automatic issue charges the WIP log of its record''s costing period (§4.6). An\n'
          || E'  -- entry placed after the period was frozen is impossible (placement under the order lock) and an approved\n'
          || E'  -- calculation''s inputs are re-checked by its fingerprint gate; no timestamp comparison is used for 213 rows.\n'
          || E'  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r\n'
          || E'             JOIN wardah_internal.mfg_issue_movements_207 m ON m.record_id = r.id AND m.kind = ''backflush''\n'
          || E'             JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id\n'
          || E'             WHERE r.mo_id = p_mo AND r.stage_id = p_stage AND r.costing_period_start IS NOT NULL\n'
          || E'               AND r.status = ''approved'' AND (r.costing_period_start = p_period OR w.period_start = p_period)\n'
          || E'               AND w.period_start <> r.costing_period_start) THEN\n'
          || E'    RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''STAGE_COST_COSTING_PERIOD_INVARIANT: automatic issue outside the costing period'';\n'
          || E'  END IF;', 1),
        jsonb_build_array(E'  WHERE r.stage_id = p_stage AND r.execution_period_start = p_period;',
                          E'  WHERE r.stage_id = p_stage AND COALESCE(r.costing_period_start, r.execution_period_start) = p_period;', 1),
        jsonb_build_array(E'i.stage_id = p_stage AND i.execution_period_start = p_period AND i.status = ''approved''\n',
                          E'i.stage_id = p_stage AND COALESCE(i.costing_period_start, i.execution_period_start) = p_period AND i.status = ''approved''\n', 2))),
      -- Design §4.5, §4.11: approval refused in a frozen period; reference re-checked; closed-order effect.
      ('public.rpc_decide_stage_move_209(uuid,uuid,text,text)', jsonb_build_array(
        jsonb_build_array(E'  UPDATE wardah_internal.mfg_stage_moves_209\n',
                          E'  -- 213 (Q4, P2): never approved into a frozen period; a reference never held twice (defensive).\n'
                          || E'  IF p_action = ''approve'' THEN\n'
                          || E'    IF NOT wardah_internal.mfg_qty_finite_213(v_row.units) THEN\n'
                          || E'      RAISE EXCEPTION USING ERRCODE = ''22023'', MESSAGE = ''MFG_QUANTITY_NOT_FINITE: units'';\n'
                          || E'    END IF;\n'
                          || E'    IF wardah_internal.mfg_costing_frozen_213(v_row.mo_id, v_row.to_stage_id, v_row.period_start) THEN\n'
                          || E'      RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''MFG_LATE_QTY_PERIOD_FROZEN: '' || v_row.period_start::text;\n'
                          || E'    END IF;\n'
                          || E'    IF v_row.source_ref IS NOT NULL AND EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_moves_209 m\n'
                          || E'        WHERE m.org_id = v_row.org_id AND m.id <> v_row.id AND m.source_ref IS NOT NULL AND m.status <> ''rejected''\n'
                          || E'          AND wardah_internal.mfg_move_ref_key_213(m.source_ref) = wardah_internal.mfg_move_ref_key_213(v_row.source_ref)) THEN\n'
                          || E'      RAISE EXCEPTION USING ERRCODE = ''23505'', MESSAGE = ''MFG_MOVE_SOURCE_REF_DUPLICATE: '' || v_row.source_ref;\n'
                          || E'    END IF;\n'
                          || E'  END IF;\n'
                          || E'  UPDATE wardah_internal.mfg_stage_moves_209\n', 1),
        jsonb_build_array(E'   WHERE id = p_move_id RETURNING * INTO v_row;\n',
                          E'   WHERE id = p_move_id RETURNING * INTO v_row;\n'
                          || E'  -- 213 (Q2, M6): a move approved on a done order is listed until 215 settles it.\n'
                          || E'  IF v_row.status = ''approved'' AND (SELECT status::text FROM public.manufacturing_orders WHERE id = v_row.mo_id) = ''done'' THEN\n'
                          || E'    INSERT INTO wardah_internal.mfg_closed_order_late_effects_213 (org_id, mo_id, stage_id, entry_kind, entry_id,\n'
                          || E'      mo_status_at_approval, execution_period_start, costing_period_start, units, created_by)\n'
                          || E'    VALUES (v_row.org_id, v_row.mo_id, v_row.to_stage_id, ''stage_move'', v_row.id, ''done'',\n'
                          || E'            date_trunc(''month'', v_row.moved_on)::date, v_row.period_start, v_row.units, auth.uid());\n'
                          || E'  END IF;\n', 1))),
      ('public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)', jsonb_build_array(
        jsonb_build_array(E'  IF p_action = ''approve'' THEN\n    v_cur := ',
                          E'  -- 213 (Q4): never approved into a frozen period. Review 3 (P1): never with a non-finite value.\n'
                          || E'  IF p_action = ''approve'' AND NOT (wardah_internal.mfg_qty_finite_213(v_row.units)\n'
                          || E'      AND wardah_internal.mfg_qty_finite_213(v_row.material_pct) AND wardah_internal.mfg_qty_finite_213(v_row.conversion_pct)) THEN\n'
                          || E'    RAISE EXCEPTION USING ERRCODE = ''22023'', MESSAGE = ''MFG_QUANTITY_NOT_FINITE: count'';\n'
                          || E'  END IF;\n'
                          || E'  IF p_action = ''approve'' AND wardah_internal.mfg_costing_frozen_213(v_row.mo_id, v_row.stage_id, v_row.period_start) THEN\n'
                          || E'    RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''MFG_LATE_QTY_PERIOD_FROZEN: '' || v_row.period_start::text;\n'
                          || E'  END IF;\n'
                          || E'  IF p_action = ''approve'' THEN\n    v_cur := ', 1)))
    ) AS t(sig, edits)
  LOOP
    SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(v_sig);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'M213_BODY_UNEXPECTED: %', v_sig;
    END IF;
    v_new := v_src;
    FOR v_edit IN SELECT e->>0 AS old, e->>1 AS new, (e->>2)::int AS n FROM jsonb_array_elements(v_edits) e LOOP
      IF (length(v_new) - length(replace(v_new, v_edit.old, ''))) / length(v_edit.old) <> v_edit.n THEN
        RAISE EXCEPTION 'M213_EDIT_ANCHOR_UNEXPECTED: % / %', v_sig, left(v_edit.old, 60);
      END IF;
      v_new := replace(v_new, v_edit.old, v_edit.new);
    END LOOP;
    EXECUTE replace(v_def, v_src, v_new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(v_sig)) IS DISTINCT FROM v_new THEN
      RAISE EXCEPTION 'M213_BODY_NOT_WRITTEN: %', v_sig;
    END IF;
  END LOOP;
END
$edits$;

-- ---------------------------------------------------------------------------
-- 11. Privileges: the four RPCs to authenticated only; everything else internal.
-- ---------------------------------------------------------------------------
REVOKE ALL ON wardah_internal.mfg_late_qty_reconciliations_213, wardah_internal.mfg_closed_order_late_effects_213
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION
  wardah_internal.mfg_late_recon_guard_213(),
  wardah_internal.mfg_costing_period_once_213(),
  wardah_internal.mfg_closed_effect_guard_213(),
  wardah_internal.mfg_move_source_ref_213(),
  wardah_internal.mfg_qty_finite_guard_213(),
  wardah_internal.mfg_qty_finite_213(numeric),
  wardah_internal.mfg_text_norm_213(text),
  wardah_internal.mfg_move_ref_key_213(text),
  wardah_internal.mfg_costing_frozen_213(uuid,uuid,date),
  wardah_internal.mfg_costing_freeze_213(uuid,uuid,date),
  wardah_internal.mfg_costing_period_for_cost_213(uuid,uuid,uuid,date),
  wardah_internal.mfg_late_recon_chain_213(uuid,uuid,date,date),
  wardah_internal.mfg_late_recon_check_cap_213(uuid,uuid,uuid,jsonb,numeric),
  wardah_internal.mfg_late_recon_check_pinned_213(uuid,wardah_internal.mfg_late_qty_reconciliations_213),
  wardah_internal.mfg_late_require_213(uuid,text),
  wardah_internal.mfg_late_require_explicit_213(uuid,text),
  wardah_internal.mfg_issue_lock_wip_period_213(uuid,uuid,uuid,date,uuid[]),
  wardah_internal.mfg_costing_place_213(uuid,text,uuid),
  wardah_internal.mfg_late_release_213(uuid,uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION
  public.rpc_record_late_qty_reconciliation_213(uuid,uuid,text,uuid),
  public.rpc_decide_late_qty_reconciliation_213(uuid,uuid,text,text),
  public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid),
  public.rpc_list_closed_order_late_effects_213(uuid,text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION
  public.rpc_record_late_qty_reconciliation_213(uuid,uuid,text,uuid),
  public.rpc_decide_late_qty_reconciliation_213(uuid,uuid,text,text),
  public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid),
  public.rpc_list_closed_order_late_effects_213(uuid,text)
  TO authenticated;

-- ---------------------------------------------------------------------------
-- 12. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_sig text;
  v_src text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_temp.m213_preimage i ON i.oid = p.oid
             WHERE (p.proowner, p.proacl, p.prosecdef, p.proconfig) IS DISTINCT FROM (i.proowner, i.proacl, i.prosecdef, i.proconfig))
     OR (SELECT count(*) FROM pg_temp.m213_preimage) <> 8 THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_DEFINITION_ATTRIBUTES';
  END IF;
  -- Fingerprinted and unchanged.
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure)
       <> 'b42cc3e8363125d86a20e4175b33e83f'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.mfg_sc_gates_209(uuid,boolean)'::regprocedure)
       <> 'a7d8228f925cadf8c43de4ac4ef49ba0'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)'::regprocedure)
       <> '1f28d3908cb32f577f2ab65fd6286f74' THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_UNCHANGED_BODY';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)'::regprocedure;
  IF position('STAGE_COST_LATE_PERIOD_UNDECIDED' IN v_src) > 0 OR position('STAGE_COST_LATE_LEGACY_ENTRY' IN v_src) = 0
     OR position('r.execution_period_start = p_period;' IN v_src) > 0 THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_GATHER';
  END IF;
  -- Client surface.
  IF has_function_privilege('authenticated', 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_MOVE_209_OPEN';
  END IF;
  FOREACH v_sig IN ARRAY ARRAY['public.rpc_record_late_qty_reconciliation_213(uuid,uuid,text,uuid)',
                               'public.rpc_decide_late_qty_reconciliation_213(uuid,uuid,text,text)',
                               'public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid)',
                               'public.rpc_list_closed_order_late_effects_213(uuid,text)'] LOOP
    IF NOT has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'M213_POSTFLIGHT_RPC_ACL: %', v_sig;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_213' ESCAPE '\'
               AND (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE')
                    OR has_function_privilege('service_role', p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_INTERNAL_EXPOSED';
  END IF;
  IF has_table_privilege('authenticated', 'wardah_internal.mfg_late_qty_reconciliations_213', 'SELECT')
     OR has_table_privilege('service_role', 'wardah_internal.mfg_late_qty_reconciliations_213', 'SELECT')
     OR has_table_privilege('authenticated', 'wardah_internal.mfg_closed_order_late_effects_213', 'SELECT')
     OR has_table_privilege('service_role', 'wardah_internal.mfg_closed_order_late_effects_213', 'SELECT') THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_TABLE_EXPOSED';
  END IF;
  IF (SELECT count(*) FROM public.permissions WHERE permission_key IN ('manufacturing.late_quantity.record',
                                                                      'manufacturing.late_quantity.approve')) <> 2
     OR position('''manufacturing.late_quantity.approve''' IN
                 (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_PERMISSIONS';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled = 'O' AND tgname IN (
        'mfg_production_records_206_costing_once_213', 'mfg_production_inputs_206_costing_once_213',
        'mfg_late_qty_reconciliations_213_guard', 'mfg_late_qty_reconciliations_213_no_truncate',
        'mfg_closed_order_late_effects_213_guard', 'mfg_closed_order_late_effects_213_no_truncate',
        'zz_mfg_stage_moves_209_source_ref_213', 'mfg_production_records_206_finite_213',
        'mfg_production_inputs_206_finite_213', 'mfg_stage_moves_209_finite_213', 'mfg_stage_period_counts_209_finite_213')) <> 11 THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_TRIGGERS';
  END IF;
  -- Review 3: the value guards behave as specified, and the reference index is built on the one key function.
  IF wardah_internal.mfg_qty_finite_213('NaN') OR wardah_internal.mfg_qty_finite_213('Infinity')
     OR wardah_internal.mfg_qty_finite_213('-Infinity') OR NOT wardah_internal.mfg_qty_finite_213(0)
     OR wardah_internal.mfg_text_norm_213(E'\t\n\u00A0\u3000\u200B') IS NOT NULL
     OR wardah_internal.mfg_text_norm_213(E'\u00A0 a b\t') IS DISTINCT FROM 'a b'
     OR wardah_internal.mfg_move_ref_key_213(E' ref-1\u3000') IS DISTINCT FROM 'REF-1'
     OR position('mfg_move_ref_key_213(source_ref)' IN pg_get_indexdef('wardah_internal.mfg_stage_moves_209_source_ref_213'::regclass)) = 0 THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_VALUE_GUARDS';
  END IF;
  -- No existing row was placed or numbered.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 WHERE costing_period_start IS NOT NULL)
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_production_inputs_206 WHERE costing_period_start IS NOT NULL)
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_moves_209 WHERE source_ref IS NOT NULL) THEN
    RAISE EXCEPTION 'M213_POSTFLIGHT_HISTORY_CHANGED';
  END IF;
END
$postflight$;
DROP TABLE pg_temp.m213_preimage;
